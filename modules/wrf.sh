#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2022 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.

#WRF_VERSION=git
WRF_VERSION=${2:-${HPC_WRF_VERSION:-4.6.0}}
DISABLE_COMPILER_ENV=false
# shared helpers for WRF, WRFDA, WPS and OBSGRID (modules are sourced from the build directory)
source ../scripts/wrf_common.sh

# 读取命令行新的版本信息后再计算WRF的主要版本等信息
WRF_MAJOR_VERSION=${WRF_VERSION%%.*}
#　与官方开始支持ARM　版本有关（4.2 以后版本加入了 ARM )
WRF_FORMATED_VERSION=$(echo ${WRF_VERSION} | awk -F'.' '{print $1$2}')

WRF_SRC="WRF-${WRF_VERSION}.tar.gz"

install_sys_dependency_for_wrf()
{
    # packages for build wrf
    case ${S_VERSION_ID} in
	7)
	    sudo yum -y update
	    sudo yum -y install time dmidecode tcsh libtirpc-devel
	    case  "${S_NAME}" in
		"Alibaba Cloud Linux (Aliyun Linux)"|"Oracle Linux Server"|"Red Hat Enterprise Linux Server"|"CentOS Linux")
		    return
		    ;;
		"Amazon Linux")
		    return
		    ;;
	    esac
	    ;;
	8)
	    sudo $(dnf check-release-update 2>&1 | grep "dnf update --releasever" | tail -n1) -y 2> /dev/null
	    sudo dnf -y update
	    sudo dnf -y install time dmidecode tcsh libtirpc-devel
	    case  "${S_NAME}" in
		"Alibaba Cloud Linux"|"Oracle Linux Server"|"Red Hat Enterprise Linux Server"|"CentOS Linux")
		    return
		    ;;
		"Amazon Linux")
		    return
		    ;;
	    esac
	    ;;
	18|20)
	    sudo apt-get -y update
	    sudo apt-get -y install time dmidecode tcsh libtirpc-dev
	    ;;
	*)
	    exit 1
	    ;;
    esac
}

download_wrf() {
    echo "zzz *** $(date) *** Downloading source code ${WRF_SRC}"
    if [ "${WRF_VERSION}" == "git" ]
    then
	unpinned_allowed git || { echo "ERROR: WRF_VERSION=git clones an unpinned tree; add git to HPC_UNPINNED_SOURCES"; return 1; }
	git clone https://github.com/wrf-model/WRF.git
	return $?
    else
        if  [ -f ${WRF_SRC} ]
       	then
            return
	elif [ ${WRF_FORMATED_VERSION} -ge 44 ]
	then
	    # Since 4.4 Noah-MP is a git submodule. Only the release asset ships it; the tag
	    # archive has an empty phys/noahmp.
	    curl --retry 3 -fL -o "${WRF_SRC}" "https://github.com/wrf-model/WRF/releases/download/v${WRF_VERSION}/v${WRF_VERSION}.tar.gz"
	    return $?
	else
            if [ ${WRF_MAJOR_VERSION} -gt 3 ]
	    then
	        curl --retry 3 -JLOk "https://github.com/wrf-model/WRF/archive/refs/tags/v${WRF_VERSION}.tar.gz"
		return $?
	    else 
	        curl --retry 3 -JLOk "https://github.com/wrf-model/WRF/archive/refs/tags/V${WRF_VERSION}.tar.gz"
		return $?
	    fi
       	fi
    fi
}

check_wrf_config()
{
    if [ "${SARCH}" == "aarch64" ]
    then
	# GNU stanza (the one patched for aarch64); armgcc/gcc follow HPC_OPT_PROFILE (ieee: dmpar,
	# fast: dm+sm), other compilers keep dm+sm. 3 = dmpar, 4 = dm+sm on every WRF 4.x seen so far.
	if [ "${HPC_COMPILER}" == "armgcc" ] || [ "${HPC_COMPILER}" == "gcc" ]
	then
	    WRF_MODE=$(wrf_opt_mode)
	else
	    WRF_MODE=dm+sm
	fi
	[ "${WRF_MODE}" == "dmpar" ] && WRF_MODE_FALLBACK=3 || WRF_MODE_FALLBACK=4
	export WRF_CONFIG=$(wrf_gnu_menu_choice "" "${WRF_MODE}" || echo ${WRF_MODE_FALLBACK})
    elif [ "${HPC_COMPILER}" == "icc" ]
    then
    	export WRF_CONFIG=16
    else
	export WRF_CONFIG=35
    fi
}

check_wps_config()
{
    export WPS_CONFIG=3
}

set_wrf_build_env()
{
    echo "zzz *** $(date) *** Setup build env"
    export NETCDF=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
    export NETCDFF=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
    export PNETCDF=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
    export HDF5=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
    export PHDF5=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
    export JASPERLIB=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib
    export JASPERINC=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/include/jasper
    export WRFIO_NCD_LARGE_FILE_SUPPORT=1
    export NETCDF_classic=1
}

build_wrf_dependency()
{
    echo "zzz *** $(date) *** Build WRF dependency"
    if [ "${BUILD_ALL}" == "all" ]
    then
	#sleep 1
	install_vendor_compiler
    fi
    echo "Setup WRF build env"
    set_wrf_build_env
    set_compiler_env
    fix_lib_missing
   

    if [ "${BUILD_ALL}" == "all" ]
    then
	build_openmpi
	# hdf5 和 pnetcdf 使用mpicc/mpif90/mpif70 等编译，需要取消掉 CC/FC/F77等环境变量
        unset_compiler_env
	build_hdf5
	build_pnetcdf
        set_compiler_env
	build_netcdf_c
	build_netcdf_fortran
	#sleep 1
    fi
}

patch_wrf()
{
    # 精度问题, patch GIT 版本(加上SARCH 只需给特定平台(如aarch64) 提供patch, clang 通过 ${HPC_COMPILER} 差异提供或不提供补丁
    if [ "$WRF_VERSION" == "git" ] 
    then
	if [ -f "../../patch/wrf/WRF-${WRF_VERSION}-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch" ]
	then
	    patch -Np1 < "../../patch/wrf/WRF-${WRF_VERSION}-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch"
	fi
	if [ -f "../../patch/wrf/WRF-4.z-double-precision-${SARCH}-${HPC_MPI}.patch" ]
	then
	    patch -Np1 < "../../patch/wrf/WRF-4.z-double-precision-${SARCH}-${HPC_MPI}.patch"
	fi
	return
    fi
    # 精度问题, patch 其他版本
    if [ -f "../../patch/wrf/WRF-${WRF_MAJOR_VERSION}.x-double-precision-${SARCH}-${HPC_MPI}.patch" ]
    then
	patch -Np1 < "../../patch/wrf/WRF-${WRF_MAJOR_VERSION}.x-double-precision-${SARCH}-${HPC_MPI}.patch"
    fi
    
    # Amazon Linux 2023/RHEL8/Centos8/Oracle Linux 8's tirpc issue
    if [ ${WRF_FORMATED_VERSION} -lt 42 ] && [ ${S_VERSION_ID} -eq 8 ]
    then
	patch -Np1 < "../../patch/wrf/WRF-tirpc.patch"
    fi

    # 编译器支持, aarch64
    if [ "${SARCH}" == "aarch64" ]
    then
	#PROCESSOR_TYPE=$(sudo dmidecode -t processor | grep -i Version | awk '{print $NF}')
	
	# support WRF 3.7.x on aarch64
	if [ ${WRF_FORMATED_VERSION} -lt 39 ]
	then
	    if [ -f "../../patch/wrf/WRF-3.w-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch" ]
	    then
		patch -Np1 < "../../patch/wrf/WRF-3.w-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch"
	    fi
        elif [ ${WRF_FORMATED_VERSION} -lt 40 ] 
        then
	    if [ -f "../../patch/wrf/WRF-3.x-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch" ]
	    then
		patch -Np1 < "../../patch/wrf/WRF-3.x-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch"
                #patch -Np1 < "../../patch/wrf/WRF-3.x-${SARCH}-${PROCESSOR_TYPE}.patch"
	    fi
        elif [ ${WRF_FORMATED_VERSION} -lt 42 ]
        then 
	    if [ -f "../../patch/wrf/WRF-4.x-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch" ]
	    then 
		#patch -Np1 < "../../patch/wrf/WRF-4.x-${SARCH}-${PROCESSOR_TYPE}.patch"
		patch -Np1 < "../../patch/wrf/WRF-4.x-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch"
	    fi
	elif [ ${WRF_FORMATED_VERSION} -ge 42 ]
	then
	    if [ -f "../../patch/wrf/WRF-4.z-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch" ]
	    then
		patch -Np1 < "../../patch/wrf/WRF-4.z-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch"
	    fi
	    # WRF 4.4+ for armclang need a new patch 
	    if [ ${WRF_FORMATED_VERSION} -ge 43 ] &&  [ "${HPC_COMPILER}" == "armclang" ]
            then
                patch -Np1 < "../../patch/wrf/WRF-4.z+-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch"
            fi
        fi
    # 编译器支持, intel and amd
    # Intel 和 AMD, 如果使用clang 和 gcc 可以使用同样的 patch, 所以这里补丁变量使用 $(arch)
    elif [ "${SARCH}" == "x86_64" ] || [ "${SARCH}" == "amd64" ]
    then 
	# support building WRF 3.7.x with intel compiler and mpi
	if [ ${WRF_FORMATED_VERSION} -lt 39 ]
	then
	    if [ -f "../../patch/wrf/WRF-3.w-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch" ]
	    then
		patch -Np1 < "../../patch/wrf/WRF-3.w-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch"
	    fi
        elif [ ${WRF_FORMATED_VERSION} -lt 40 ] 
        then
	    if [ -f "../../patch/wrf/WRF-3.x-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch" ]
	    then
		patch -Np1 < "../../patch/wrf/WRF-3.x-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch"
	    fi
        elif [ ${WRF_FORMATED_VERSION} -lt 41 ]
        then
            # 对于icc, 事实上 4.0的最后一个版本 4.0.3 已经修正 "-openmpi" 成 "-gopenmpi", 所以只有4.1 之前非 4.0.3 版本需要此 icc 补丁
	    if [ "${HPC_COMPILER}" == "icc" ]
	    then
		if [ "${WRF_VERSION}" == "4.0.3" ]
		then
		    if [ -f "../../patch/wrf/WRF-4.z-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch" ]
		    then
			patch -Np1 < "../../patch/wrf/WRF-4.z-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch"
		    fi
		else
		    if [ -f "../../patch/wrf/WRF-4.x-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch" ]
		    then
			patch -Np1 < "../../patch/wrf/WRF-4.x-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.patch"
		    fi
		fi
	    else 
		# 对于gcc，或者clang 等编译器, 4.0.x 版本都使用相同的补丁
		if [ -f "../../patch/wrf/WRF-4.x-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch" ]
		then
		    patch -Np1 < "../../patch/wrf/WRF-4.x-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch"
		fi
	    fi
	else
	    # 使用开源编译器，可以使用相同的patch，所以这里用 $(arch)
	    if [ "${HPC_COMPILER}" == "icc" ]
	    then
		patch -Np1 < "../../patch/wrf/WRF-4.z-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch"
	    elif [ "${HPC_COMPILER}" == "amdclang" ] && [ ${WRF_FORMATED_VERSION} -gt 42 ]
	    then
		patch -Np1 < "../../patch/wrf/WRF-4.z-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch"
	    else
		patch -Np1 < "../../patch/wrf/WRF-4.x-$(arch)-${HPC_COMPILER}-${HPC_MPI}.patch"
	    fi
        fi
    fi
}

install_wrf()
{
    build_wrf_dependency  >> "${HPC_BUILD_LOG}" 2>&1
    # 如果设置了 WPS 版本，并且指定的 WRF 已经编译好, 只编译WPS
    if [ "${WPS_VERSION+set}" == "set" ] && [ -f ${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/WRF-${WRF_VERSION}/main/wrf.exe ]
    then
	return
    fi
    

    echo "zzz *** $(date) *** Build WRF-${WRF_VERSION}"
    if [ "${WRF_VERSION}" == "git" ]
    then
       	sudo rm -rf "${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/WRF-${WRF_VERSION}"
        cd WRF
    else
	verify_sources "${WRF_SRC}" || exit 1
       	sudo rm -rf "${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/${WRF_SRC%.tar.gz}"
	extract_wrf_source "${WRF_SRC}" "${WRF_SRC%.tar.gz}" || exit 1
       	cd "${WRF_SRC%.tar.gz}"
	# since 4.4, the NoahMP code has been moved to an external repository
	# https://github.com/wrf-model/WRF/releases/tag/v4.4
	if [ ${WRF_FORMATED_VERSION} -ge 44 ]
	then
	    ensure_noahmp ${WRF_VERSION} || exit 1
	fi
    fi

    patch_wrf

    check_wrf_config

    # disable MAKEFLAGS
    unset MAKEFLAGS

    if [ "${WRF_CONFIG+set}" == "set" ]
    then
        echo -e "${WRF_CONFIG}\n1\n" | ./configure || exit 2
    else 
	echo "unsupported platform"
	exit 1
    fi

    # Patches hard-code -mcpu=native; honour HPC_CPU_TARGET when the compute nodes differ
    # from the build host.
    if [ "${SARCH}" == "aarch64" ] && ([ "${HPC_COMPILER}" == "armgcc" ] || [ "${HPC_COMPILER}" == "gcc" ])
    then
	apply_wrf_opt_profile configure.wrf || exit 1
    elif [ "${HPC_CPU_TARGET:-native}" != "native" ]
    then
	sed -i "s/-mcpu=native/-mcpu=${HPC_CPU_TARGET}/g" configure.wrf
    fi

    # WRF 4.4+ compiles reliably in parallel; older releases keep the default (-j 2)
    if [ ${WRF_FORMATED_VERSION} -ge 44 ]
    then
	WRF_COMPILE_JOBS=${WRF_COMPILE_JOBS:-$(( $(nproc) < 20 ? $(nproc) : 20 ))}
	./compile -j ${WRF_COMPILE_JOBS} em_real >> "${HPC_BUILD_LOG}" 2>&1
	# A parallel make can stop before tools/registry has written frame/md_calls.m4 ("No rule
	# to make target 'md_calls.m4'", seen for WRFDA with -j 20). Later passes only compile
	# what is still missing: one more parallel pass, then a serial one.
	for jobs in ${WRF_COMPILE_JOBS} 1
	do
	    [ -x main/wrf.exe ] && break
	    echo "zzz *** $(date) *** WRF compile incomplete, resuming with -j ${jobs}" | tee -a "${HPC_BUILD_LOG}"
	    ./compile -j ${jobs} em_real >> "${HPC_BUILD_LOG}" 2>&1
	done
    else
	./compile em_real >> "${HPC_BUILD_LOG}" 2>&1 || exit 1
    fi
    # ./compile does not always return non-zero on failure
    if [ ! -x main/wrf.exe ] || [ ! -x main/real.exe ]
    then
	echo "ERROR: WRF ${WRF_VERSION} build did not produce main/wrf.exe and main/real.exe" 1>&2
	exit 1
    fi
    cd ..

    if [ "${WRF_VERSION}" == "git" ]
    then
	sudo mv WRF "${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/WRF-${WRF_VERSION}"
    else 
	sudo mv "${WRF_SRC%.tar.gz}" "${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/"
    fi
    #if [ ${WRF_MAJOR_VERSION} -lt 4 ]
    #then
    #    ./compile -j 1 em_real >> "${HPC_BUILD_LOG}" 2>&1
    #else 
    #    ./compile -j $(nproc) em_real >> "${HPC_BUILD_LOG}" 2>&1
    #fi
}

update_wrf_version()
{
    MODULE_VERSION=${WRF_VERSION}
}
