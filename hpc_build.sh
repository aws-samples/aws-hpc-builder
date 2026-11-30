#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2022 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.

check_os_version()
{
    eval  "$(cat /etc/os-release | grep "^NAME=\|VERSION_ID=")"
    VERSION_ID=$(echo ${VERSION_ID} | cut -f1 -d.)
    S_NAME="${NAME}"
    if [ "${NAME}" == "Amazon Linux" ] && [ "${VERSION_ID}" == "2" ]
    then
	echo "WARNING: Amazon Linux 2 reached end of life on 2026-06-30 and is no longer tested; use Amazon Linux 2023" | tee -a ${HPC_BUILD_LOG:-/dev/null}
    fi

    case ${NAME} in
	"Amazon Linux"|"Oracle Linux Server"|"Red Hat Enterprise Linux Server"|"CentOS Linux"|"Alibaba Cloud Linux"|"Alibaba Cloud Linux (Aliyun Linux)")
	    HPC_PACKAGE_TYPE=rpm
	    case ${VERSION_ID} in
		2|7)
		    S_VERSION_ID=7
		    ;;
		3|8|2022|2023)
		    S_VERSION_ID=8
		    ;;
		*)
		    echo "Unsupported Linux system: ${NAME} ${VERSION_ID}"
		    exit 1
		    ;;
	    esac
	    ;; 
	"Ubuntu"|"Debian GNU/Linux")
	    HPC_PACKAGE_TYPE=deb
	    case ${VERSION_ID} in
		10|18)
		    S_VERSION_ID=18
		    ;;
		11|20)
		    S_VERSION_ID=20
		    ;;
		*)
		    echo "Unsupported Linux system: ${NAME} ${VERSION_ID}"
		    exit 1
		    ;;
	    esac
	    ;;
	*)
	    echo "Unsupported Linux system: ${NAME} ${VERSION_ID}"
	    exit 1
	    ;;
    esac
}

# Full OS updates and release upgrades are not needed to build any module, and on
# ParallelCluster AMIs they can move the kernel away from the installed Lustre client and
# EFA driver. Modules call this instead of "dnf/yum update"; opt in with HPC_SYSTEM_UPDATE=1.
hpc_system_update()
{
    if [ "${HPC_SYSTEM_UPDATE}" != "1" ]
    then
	return 0
    fi
    if command -v dnf > /dev/null 2>&1
    then
	# Take only the release version from the dnf hint; its text never becomes a command line.
	local releasever
	releasever=$(dnf check-release-update 2>&1 | grep -oE 'dnf update --releasever=[0-9][0-9.]*' | tail -n1 | cut -d= -f2)
	if [ -n "${releasever}" ]
	then
	    sudo dnf -y update --releasever="${releasever}" 2> /dev/null
	fi
	sudo dnf -y update
    else
	sudo yum -y update
    fi
}

# Everything under /fsx is meant to be shared from FSx for Lustre: compilers, libraries and
# applications record absolute paths (RPATH, MPI wrappers, .la files) at build time, so a
# stack built on a local /fsx directory cannot be copied to FSx later. Refuse that case.
check_prefix_filesystem()
{
    case "${PREFIX}" in
	/fsx|/fsx/*)
	    if ! findmnt -n -t lustre /fsx > /dev/null 2>&1
	    then
		if [ "${HPC_ALLOW_LOCAL_PREFIX}" == "1" ]
		then
		    echo "WARNING: /fsx is not a Lustre mount; building on local storage because HPC_ALLOW_LOCAL_PREFIX=1"
		else
		    echo "ERROR: PREFIX=${PREFIX} is under /fsx but /fsx is not mounted as FSx for Lustre."
		    echo "       Mount FSx first: sudo mount -t lustre -o noatime,flock <fsx-dns>@tcp:/<mountname> /fsx"
		    echo "       or set HPC_ALLOW_LOCAL_PREFIX=1 to build on local storage anyway."
		    exit 1
		fi
	    fi
	    ;;
    esac
}

# Source cache for hosts with slow access to upstream sites (for example AWS China regions).
#   HPC_SRC_CACHE  directory holding source archives under their usual file names
#   HPC_SRC_S3     s3:// prefix holding the archives listed in modules/sources.lock; each one is
#                  copied into HPC_SRC_CACHE first. Only s3:GetObject on the prefix is needed (no
#                  s3:ListBucket), which is what ParallelCluster S3Access grants to cluster nodes.
# The pinned archives found in the cache are copied into the build directory, so the download_*
# functions of their modules find them; nothing else is taken from the cache.
# The cache's files are built and installed as root: it must be a real directory (not a
# symlink) that belongs to root or the build user and that nobody else can write. Checked
# before anything is written into it or read from it.
check_src_cache()
{
    local owner mode
    if [ -L "${HPC_SRC_CACHE}" ] || [ ! -d "${HPC_SRC_CACHE}" ]
    then
	echo "ERROR: HPC_SRC_CACHE=${HPC_SRC_CACHE} must be a directory, not a symlink" | tee -a ${HPC_BUILD_LOG}
	return 1
    fi
    read -r owner mode < <(stat -c '%u %a' "${HPC_SRC_CACHE}")
    if { [ "${owner}" != 0 ] && [ "${owner}" != "$(id -u)" ]; } || (( 8#${mode} & 8#022 ))
    then
	echo "ERROR: HPC_SRC_CACHE=${HPC_SRC_CACHE} must belong to root or $(id -un) and not be group/world writable" | tee -a ${HPC_BUILD_LOG}
	return 1
    fi
    # and nobody else may be able to rename it or a directory above it: every parent belongs to
    # root or the build user and is not group/world writable, unless it has the sticky bit
    local d
    d=$(dirname "$(readlink -f "${HPC_SRC_CACHE}")")
    while :
    do
	read -r owner mode < <(stat -c '%u %A' "${d}" 2>/dev/null) || { echo "ERROR: cannot check ${d}" | tee -a ${HPC_BUILD_LOG}; return 1; }
	if { [ "${owner}" != 0 ] && [ "${owner}" != "$(id -u)" ]; } || \
	   { [ "${mode:9:1}" != t ] && { [ "${mode:5:1}" == w ] || [ "${mode:8:1}" == w ]; }; }
	then
	    echo "ERROR: ${d} (above HPC_SRC_CACHE) can be changed by other users; use a cache under a directory of root or $(id -un)" | tee -a ${HPC_BUILD_LOG}
	    return 1
	fi
	[ "${d}" == / ] && break
	d=$(dirname "${d}")
    done
}

seed_source_cache()
{
    if [ -n "${HPC_SRC_S3}" ]
    then
	HPC_SRC_CACHE=${HPC_SRC_CACHE:-${PREFIX}/src-cache}
	if [ ! -e "${HPC_SRC_CACHE}" ] && [ ! -L "${HPC_SRC_CACHE}" ]
	then
	    sudo install -d -o root -g root -m 0755 "${HPC_SRC_CACHE}"
	fi
	check_src_cache || exit 1
	echo "zzz *** $(date) *** Fetch source cache ${HPC_SRC_S3} -> ${HPC_SRC_CACHE}" | tee -a ${HPC_BUILD_LOG}
	local sha name url
	while read -r sha name url
	do
	    case "${sha}" in ""|\#*) continue ;; esac
	    [ -s "${HPC_SRC_CACHE}/${name}" ] && continue
	    if sudo --preserve-env=AWS_PROFILE,AWS_REGION,AWS_DEFAULT_REGION env aws s3 cp --only-show-errors \
		    "${HPC_SRC_S3%/}/${name}" "${HPC_SRC_CACHE}/${name}.part" >> ${HPC_BUILD_LOG} 2>&1
	    then
		sudo mv "${HPC_SRC_CACHE}/${name}.part" "${HPC_SRC_CACHE}/${name}"
	    else
		sudo rm -f "${HPC_SRC_CACHE}/${name}.part"
		echo "WARNING: could not copy ${name} from ${HPC_SRC_S3}; it will be downloaded from upstream" | tee -a ${HPC_BUILD_LOG}
	    fi
	done < ../modules/sources.lock
    fi
    if [ -z "${HPC_SRC_CACHE}" ] || [ ! -d "${HPC_SRC_CACHE}" ]
    then
	return
    fi
    check_src_cache || exit 1
    # Only archives pinned in modules/sources.lock are taken from the cache. Each is copied into
    # the build directory and the copy is checked, so the bytes checked are the bytes extracted;
    # other files there are ignored. A cached archive that does not match stops the build
    # before anything is compiled (the cache file is left for the operator to replace).
    # Each module checks its archive again before extracting it.
    local sha name url
    while read -r sha name url
    do
	case "${sha}" in ""|\#*) continue ;; esac
	[ -f "${HPC_SRC_CACHE}/${name}" ] || continue
	if [ ! -e "${name}" ]
	then
	    cp "${HPC_SRC_CACHE}/${name}" "${name}.part" && mv "${name}.part" "${name}" || { rm -f "${name}.part"; exit 1; }
	fi
	if ! verify_sources "${name}"
	then
	    echo "ERROR: ${HPC_SRC_CACHE}/${name} does not match modules/sources.lock; replace or delete it and rerun" | tee -a ${HPC_BUILD_LOG}
	    exit 1
	fi
    done < ../modules/sources.lock
}

sha256_of()
{
    sha256sum "$1" | awk '{print $1}'
}

# HPC_UNPINNED_SOURCES: space-separated names that may be built without a pin, each one chosen
# explicitly: an archive file name (e.g. WRF-4.6.1.tar.gz), noahmp-<WRF version>, or git (for
# WRF/WPS/WRFDA version "git"). Everything else must match modules/sources.lock.
unpinned_allowed()
{
    local item items
    # split on blanks without pathname expansion: "*" must not match the archives in the build dir
    read -r -a items <<< "${HPC_UNPINNED_SOURCES}"
    for item in "${items[@]}"
    do
	if [[ "${item}" == *[\*\?\[]* ]]
	then
	    echo "ERROR: HPC_UNPINNED_SOURCES takes exact names, not patterns: ${item}" | tee -a ${HPC_BUILD_LOG} 1>&2
	    return 1
	fi
	[ "${item}" == "$1" ] && return 0
    done
    return 1
}

# Check archives against modules/sources.lock ("<sha256> <file> <url>" per line) by content:
# a file with the pinned sha256 is the pinned archive wherever it came from. Modules call this
# with the exact archive they are about to extract. A file that is missing or not listed stops
# the build unless its name is in HPC_UNPINNED_SOURCES. A mismatch removes the file and stops
# the build.
verify_sources()
{
    local name expected actual
    if [ $# -eq 0 ]
    then
	echo "ERROR: verify_sources: no archive given" | tee -a ${HPC_BUILD_LOG}
	return 1
    fi
    for name in "$@"
    do
	if [ ! -f "${name}" ]
	then
	    echo "ERROR: source archive ${name} not found in $(pwd)" | tee -a ${HPC_BUILD_LOG}
	    return 1
	fi
	expected=$(awk -v n="${name}" '$1 !~ /^#/ && $2 == n {print $1}' ../modules/sources.lock 2>/dev/null)
	if [ -z "${expected}" ]
	then
	    if unpinned_allowed "${name}"
	    then
		echo "WARNING: ${name} is not pinned in modules/sources.lock; using it unchecked (listed in HPC_UNPINNED_SOURCES)" | tee -a ${HPC_BUILD_LOG}
		continue
	    fi
	    echo "ERROR: no sha256 pinned for ${name} in modules/sources.lock. Add \"<sha256> ${name} <url>\" there, or add ${name} to HPC_UNPINNED_SOURCES to build it unchecked." | tee -a ${HPC_BUILD_LOG}
	    return 1
	fi
	actual=$(sha256_of "${name}")
	if [ "${actual}" != "${expected}" ]
	then
	    echo "ERROR: checksum mismatch for ${name}: got ${actual}, expected ${expected} (modules/sources.lock)" | tee -a ${HPC_BUILD_LOG}
	    rm -f "${name}"
	    return 1
	fi
	echo "zzz *** $(date) *** sha256 ok ${name}" >> ${HPC_BUILD_LOG}
    done
}

# Every module of a stack must be built with the stack compiler. With a vendor compiler that
# lives under ${HPC_PREFIX}/opt, a broken module environment would otherwise fall back to the
# system gcc without any error.
check_stack_compiler()
{
    case "${HPC_COMPILER}" in
	"armgcc"|"armclang"|"gcc"|"clang")
	    local cc_path
	    cc_path=$(readlink -f "$(command -v ${CC:-gcc})" 2>/dev/null)
	    if [[ "${cc_path}" != ${HPC_PREFIX}/opt/* ]]
	    then
		echo "ERROR: ${HPC_COMPILER} stack, but the C compiler is ${cc_path:-not found} (expected under ${HPC_PREFIX}/opt)." | tee -a ${HPC_BUILD_LOG}
		echo "       Check the module environment: module avail; module list" | tee -a ${HPC_BUILD_LOG}
		exit 1
	    fi
	    echo "zzz *** $(date) *** Stack compiler: ${cc_path} ($(${CC:-gcc} -dumpversion))" | tee -a ${HPC_BUILD_LOG}
	    ;;
    esac
}

change_workdir()
{
    mkdir -p ${WORKDIR}
    cd ${WORKDIR}
}

get_compiler()
{
    if [ "${HPC_USE_VENDOR_COMPILER}" == "false" ]
    then
        return
    fi

    if [ "${SARCH}" == "x86_64" ]
    then
        export HPC_COMPILER=icc
    elif [ "${SARCH}" == "amd64" ]
    then
        export HPC_COMPILER=amdclang
    elif [ "${SARCH}" == "aarch64" ]
    then
         export HPC_COMPILER=armgcc
    fi
}

update_world()
{
    echo "${1}" | sudo tee -a ${HPC_PREFIX}/.world > /dev/null 2>&1
}

# One line per installed module: the CPU it was built for, so scripts/wrf_verify.sh can refuse
# to run binaries on an older Graviton generation than they were compiled for.
record_build_info()
{
    echo "${1} cpu_target=${HPC_CPU_TARGET:-native} build_cpu_part=$(awk '/^CPU part/{print $NF; exit}' /proc/cpuinfo) opt_profile=${HPC_OPT_PROFILE:-ieee} built=$(date -u +%Y-%m-%dT%H:%M:%SZ)" | \
	sudo tee -a ${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/.build-info > /dev/null 2>&1
}

search_world()
{
    if [ x"${1}" == "x" ]
    then
	return -1
    fi
    grep -q "^${1}" ${HPC_PREFIX}/.world > /dev/null 2>&1
    return $?
}

# build_hpc_module <module name> <module version>
build_hpc_module()
{
    for module in $(awk -F',' '{ for( i=1; i<=NF; i++ ) print $i }' <<< ${1})
    do
	# multiple modules, only the match one(last one) use this MODULE_VERSION(original value saved in TARGET_MODULE_VERSION) from command line
	if [ "${module}" == "${HPC_MODULE}" ]
	then
            MODULE_VERSION=${TARGET_MODULE_VERSION}
	    source ../modules/${module}.sh updateversion ${MODULE_VERSION}
	else
            source ../modules/${module}.sh DEFAULTVERSION
	fi
	update_$(echo ${module} | tr '-' '_')_version

	# 目标模块完全匹配才不安装，非目标模快，模块名匹配就跳过
	if [ "${module}" != "${HPC_MODULE}" ]
	then
	    if (search_world ${HPC_COMPILER}-${HPC_MPI}-${module})
	    then
                continue 
	    fi
        else
	    if (search_world ${HPC_COMPILER}-${HPC_MPI}-${module}-${MODULE_VERSION})
	    then
                return
	    fi
	fi
        
	if [ "${module}" == "compiler" ]
	then
            echo "zzz *** $(date) *** Install system dependency for ${HPC_COMPILER}-${HPC_MPI}-${module}-${MODULE_VERSION}" | tee -a ${HPC_BUILD_LOG}
	else
            echo "zzz *** $(date) *** Install system dependency for ${HPC_MPI}-${module}-${MODULE_VERSION}" | tee -a ${HPC_BUILD_LOG}
	fi
	install_sys_dependency_for_$(echo ${module} | tr '-' '_') >> ${HPC_BUILD_LOG} 2>&1
	if [ "${module}" == "compiler" ]
	then
	    echo "zzz *** $(date) *** Install ${HPC_COMPILER}-${HPC_MPI}-${module}-${MODULE_VERSION}" | tee -a ${HPC_BUILD_LOG}
	else
	    echo "zzz *** $(date) *** Build ${HPC_MPI}-${module}-${MODULE_VERSION} with ${HPC_COMPILER}" | tee -a ${HPC_BUILD_LOG}
	fi
	if [ "${DISABLE_COMPILER_ENV}" == "true" ]
	then
	    unset_compiler_env
	fi
	download_$(echo ${module} | tr '-' '_') >> ${HPC_BUILD_LOG} 2>&1 && \
	    install_$(echo ${module} | tr '-' '_') >> ${HPC_BUILD_LOG} 2>&1 
	if [ $? -eq 0 ] 
	then
	    # Intel MPI only avaiable on X86_64(Intel) and AMD64 platforms
	    if [ "${SARCH}" == "aarch64" ]
	    then
		available_mpis="openmpi mpich mvapich nvidiampi"
	    else
		available_mpis="openmpi mpich intelmpi mvapich nvidiampi"
	    fi

	    if [ ${module} == "compiler" ]
	    then
		for every_mpi in ${available_mpis}
		do
		    case "${HPC_COMPILER}" in
			"armgcc"|"armclang")
			    # armgcc and armclang are shipped by one package, mark both installed
			    update_world armclang-${every_mpi}-${module}-${MODULE_VERSION}
			    update_world armgcc-${every_mpi}-${module}-${MODULE_VERSION}
			    ;;
			"icc"|"icx")
			    # icc and icx are shipped by one package, mark both installed
			    update_world icc-${every_mpi}-${module}-${MODULE_VERSION}
			    update_world icx-${every_mpi}-${module}-${MODULE_VERSION}
			    ;;
			*)
			    update_world ${HPC_COMPILER}-${every_mpi}-${module}-${MODULE_VERSION}
			    ;;
		    esac
		done
	    else
		update_world ${HPC_COMPILER}-${HPC_MPI}-${module}-${MODULE_VERSION}
		record_build_info ${module}-${MODULE_VERSION}
	    fi
	
	    if [ -f ../scripts/submit_${module}_template.sbatch ] || [ -f ../scripts/submit_${module}_${SARCH}_template.sbatch ]
	    then 
		install_module_script sbatch
	    elif [ -f ../scripts/submit_${module}_template.sh ] || [ -f ../scripts/submit_${module}_${SARCH}_template.sh ]
	    then
		install_module_script sh
	    fi

	    if [ -f ../scripts/${module}_env.sh ]
	    then
		sudo install -m 755 -D -t ${PREFIX}/scripts ../scripts/${module}_env.sh
	    fi
	fi

	if [ "${DISABLE_COMPILER_ENV}" == "true" ]
	then
	    set_compiler_env
	fi
    done
}

install_sys_scripts()
{
    # job log and spool directories, owned by the user who builds the stack (root when
    # hpc_build.sh itself runs as root); not writable by other users inside the shared prefix
    sudo install -d -o "$(id -un)" -m 0755 ${PREFIX}/log ${PREFIX}/spooler
    sudo mkdir -p ${PREFIX}/scripts
    install_rendered_script ../scripts/env_template.sh ${PREFIX}/scripts/env.sh || exit 1
    sudo install -m 755 -D -t ${PREFIX}/scripts ../scripts/compiler.sh
    sudo install -m 755 -D -t ${PREFIX}/scripts ../scripts/mpi_settings.sh
    sudo install -m 755 -D -t ${PREFIX}/scripts ../scripts/wrf_verify.sh
    #sudo install -m 755 -D -t ${PREFIX}/scripts ../scripts/test.sh
    #sudo install -m 755 -D -t ${PREFIX}/scripts ../scripts/submit_wrf.sbatch
    #sudo install -m 755 -D -t ${PREFIX}/scripts ../scripts/submit_vasp.sh
}


# Render a template with PREFIX and install it root-owned. The rendered copy goes to a file
# that mktemp creates exclusively, so nothing another user put under a fixed /tmp name is
# ever installed by root.
install_rendered_script()
{
    local tmp rc=0
    tmp=$(mktemp) || return 1
    sed s"%XXPREFIXXX%${PREFIX}%g" "$1" > "${tmp}" && \
	sudo install -m 755 -o root -g root -D "${tmp}" "$2" || rc=1
    rm -f "${tmp}"
    [ ${rc} -eq 0 ] || echo "ERROR: could not install $2" 1>&2
    return ${rc}
}

install_module_script()
{
    if [ -f ../scripts/submit_${module}_${SARCH}_template.${1} ]
    then
	install_rendered_script ../scripts/submit_${module}_${SARCH}_template.${1} ${PREFIX}/scripts/submit_${module}_${SARCH}.${1} || exit 1
    fi

    if [ -f ../scripts/submit_${module}_template.${1} ]
    then
	install_rendered_script ../scripts/submit_${module}_template.${1} ${PREFIX}/scripts/submit_${module}.${1} || exit 1
    fi
}
check_and_uninstall_gcc10()
{
    if [ ${GCC10_INSTALLED} -eq 1 ] && ([ "${HPC_COMPILER}" == "clang" ] ||  [ "${HPC_COMPILER}" == "armclang" ] || [ "${HPC_COMPILER}" == "amdclang" ])
    then
	sudo rpm -e --nodeps gcc10
    fi
}

check_and_install_gcc10()
{
    if [ ${GCC10_INSTALLED} -eq 1 ] && ([ "${HPC_COMPILER}" == "clang" ] ||  [ "${HPC_COMPILER}" == "armclang" ] || [ "${HPC_COMPILER}" == "amdclang" ])
    then
	sudo yum install -y gcc10
    fi
}

main()
{
    if [ ${LIST_MODULE} -eq 1 ]
    then
	ls modules/*.sh | xargs -n1 basename | sed "s/\.sh$//"
	exit 0
    fi

    SARCH=$(arch)
    #if [ "${SARCH}" == "x86_64" ] && (sudo dmidecode -t processor | grep AMD > /dev/null)
    if [ "${SARCH}" == "x86_64" ] && (grep AMD /proc/cpuinfo > /dev/null)
    then
	SARCH=amd64
    fi

    HPC_PREFIX="${PREFIX}/${SARCH}"
    check_prefix_filesystem
    sudo mkdir -p ${HPC_PREFIX}

    get_compiler
    sudo mkdir -p ${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
    list_installed_module

    check_os_version

    WORKDIR=hpc_build
    GCC10_INSTALLED=0
    rpm -q gcc10 > /dev/null 2>&1 && GCC10_INSTALLED=1
    HPC_BUILD_LOG="$(pwd)/${WORKDIR}/.hpc_build-${SARCH}-${HPC_COMPILER}-${HPC_MPI}.log"

    change_workdir

    seed_source_cache

    install_sys_scripts
 
    check_and_uninstall_gcc10

    # to build the packages in the same host, the first part of the TARGET much compatible(identical)
    HPC_TARGET=$(arch)-bing-linux
    #HPC_HOST=$(gcc -dumpmachine)
    #HPC_BUILD=${HPC_HOST}
    #HPC_TARGET=$(gcc -### 2>&1 | grep "^Target:" | awk '{print $2}')
    # **************************************

    TARGET_MODULE_VERSION=${MODULE_VERSION}
    if [ "${HPC_MODULE}" == "compiler" ] 
    then
	build_hpc_module compiler ${MODULE_VERSION}
    else
	MODULES=$(grep "^${HPC_COMPILER}-${HPC_MPI}:.*${HPC_MODULE}$" ../modules/modules.dep | head -n1 | awk -F':' '{print $NF}')
	# the HPC_HOST_TARGET is not set yet, set if for install/building compilers
	if [ ! -f /usr/bin/gcc ]
	then
            echo "zzz *** $(date) *** Install system gcc to identify target machine"  | tee -a ${HPC_BUILD_LOG}
	    sudo yum install -y gcc >> ${HPC_BUILD_LOG} 2>&1 || sudo dnf -y install gcc >> ${HPC_BUILD_LOG} 2>&1 || sudo apt-get install -y gcc >> ${HPC_BUILD_LOG} 2>&1
	fi
	export HPC_HOST_TARGET=$(/usr/bin/gcc -dumpmachine)
	build_hpc_module compiler

	# Redhat|Centos|Oracle|Amazon|Alibaba Clould Linux's cmake is too old, install a new version
	if [ ! -f ${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/bin/cmake ]
	then
            echo "zzz *** $(date) *** Upgrade cmake ..."
	    build_cmake >> ${HPC_BUILD_LOG} 2>&1
	fi

	source ../scripts/compiler.sh
	set_compiler_env
	check_stack_compiler
	fix_lib_missing

	export PATH=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/${HPC_TARGET}/bin:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/bin:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/bin:${PATH}
	export LD_LIBRARY_PATH=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib64:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/lib64:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/lib:${LD_LIBRARY_PATH}
	export LIBRARY_PATH=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib64:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/lib:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/lib64:${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/usr/local/lib:${LIBRARY_PATH}
	# To support EFA, use libfabric provided by Amazon
	if [ -d /opt/amazon/efa ]
	then
	    export LD_LIBRARY_PATH=/opt/amazon/efa/lib64:${LD_LIBRARY_PATH}
	fi
	# only absolute entries (an empty one would mean the current directory)
	export LD_LIBRARY_PATH=$(printf '%s' "${LD_LIBRARY_PATH}" | tr ':' '\n' | grep '^/' | paste -sd: -)

	build_hpc_module ${MODULES} ${TARGET_MODULE_VERSION}
    fi

    check_and_install_gcc10
}

list_installed_module()
{
    if [ ${LIST_INSTALLED} -eq 1 ]
    then
	cat ${HPC_PREFIX}/.world
	exit 0
    fi
}

hpc_builder_help()
{
    echo "Usage: hpc_build.sh [-p PREFIX] [-c COMPILER] [-m MODULE] [-i MPI] [-M MOD_VERSION] [-l] [-L]"
    echo "Description:"
    echo "  -p PREFIX"
    echo "     specify installation prefix(default ${PREFIX})"
    echo "  -c COMPILER"
    echo "     specify HPC compilers(icc|icx|amdclang|armgcc|armclang|gcc|clang|nvc, default vendor's)"
    echo "  -i MPI"
    echo "     specify mpi(supported MPIs: openmpi|intelmpi|mpich|mvapich|nvidiampi, default=openmpi)"
    echo "  -m MODULE"
    echo "     specify module(default compiler)"
    echo "  -M MODULE_VERSION"
    echo "     specify module version"
    echo "  -l"
    echo "     list all available modules"
    echo "  -L"
    echo "     List installed modules"
    echo "  -h"
    echo "     display this page"
    echo "Environment:"
    echo "  HPC_CPU_TARGET=native|neoverse-v1|neoverse-v2   aarch64 -mcpu target (default native)"
    echo "  HPC_OPT_PROFILE=ieee|fast  WRF/WRFDA flags on aarch64 GNU: -O3 -mcpu (default) or -Ofast + ArmPL (needs ulimit -s unlimited)"
    echo "  HPC_SRC_CACHE=<dir>        source archives to use instead of downloading"
    echo "  HPC_SRC_S3=s3://bucket/p   copy the archives in modules/sources.lock from this prefix into HPC_SRC_CACHE first"
    echo "  HPC_UNPINNED_SOURCES=\"<name> ...\"  archives (or noahmp-<ver>, git) allowed without a sha256 pin"
    echo "  HPC_SYSTEM_UPDATE=1        run dnf/yum update before installing packages (off by default)"
    echo "  HPC_ALLOW_LOCAL_PREFIX=1   allow a PREFIX under /fsx when /fsx is not FSx for Lustre"
    exit -1
}

# default settings
PREFIX=/fsx
HPC_MPI=openmpi
LIST_MODULE=0
LIST_INSTALLED=0
HPC_MODULE=compiler
HPC_USE_VENDOR_COMPILER=true
# -mcpu value for aarch64 builds. "native" tunes for the build host; set the oldest Graviton
# generation the binaries must run on when compute nodes differ from the build host
# (neoverse-v1: Graviton3/3E, neoverse-v2: Graviton4).
export HPC_CPU_TARGET=${HPC_CPU_TARGET:-native}
# Full system updates (dnf/yum update) before installing packages: off by default, see hpc_system_update
export HPC_SYSTEM_UPDATE=${HPC_SYSTEM_UPDATE:-0}
# WRF/WRFDA optimisation profile on aarch64 GNU compilers, see scripts/wrf_common.sh:
# ieee (default, -O3 -mcpu, IEEE floating point) or fast (-Ofast + ArmPL, needs ulimit -s unlimited)
export HPC_OPT_PROFILE=${HPC_OPT_PROFILE:-ieee}
case "${HPC_OPT_PROFILE}" in
    ieee|fast) ;;
    *) echo "HPC_OPT_PROFILE must be ieee or fast, got ${HPC_OPT_PROFILE}"; exit 1 ;;
esac

# enable parallel compiling
MEM_IN_GB=$(($(cat /proc/meminfo | grep "^MemTotal:" | awk '{print $2}') / 1024 / 1024))
MEMPERCORE=$((${MEM_IN_GB} / $(nproc)))
if [ ${MEMPERCORE} -gt 2 ]
then
    export MAKEFLAGS="-j $(nproc)"
elif [ ${MEMPERCORE} -gt 1 ]
then
    export MAKEFLAGS="-j $(($(nproc) / 2))"
else
    export MAKEFLAGS="-j $((${MEM_IN_GB} / 4))"
fi

while getopts 'p:c:m:M:i:lLh' OPT; do
    case $OPT in
        p) PREFIX="$OPTARG";;
	c) HPC_USE_VENDOR_COMPILER=false; HPC_COMPILER="$OPTARG";;
        i) HPC_MPI="$OPTARG";;
        m) HPC_MODULE="$OPTARG"
	   # the module name becomes file names and is sourced: only names of shipped modules
	   if [[ ! "${HPC_MODULE}" =~ ^[A-Za-z0-9][A-Za-z0-9_.+-]*$ ]] || [ ! -f "$(dirname "$0")/modules/${HPC_MODULE}.sh" ]
	   then
	       echo "Unknown module: ${HPC_MODULE} (see ./hpc_build.sh -l)"
	       exit 1
	   fi
	   ;;
        M) MODULE_VERSION="$OPTARG";;
	l) LIST_MODULE=1;;
	L) LIST_INSTALLED=1;;
        h) hpc_builder_help;;
        ?) hpc_builder_help;;
    esac
done

if [ "${HPC_MPI}" != "openmpi" ] && [ "${HPC_MPI}" != "mpich" ] && [ "${HPC_MPI}" != "intelmpi" ] && [ "${HPC_MPI}" != "mvapich" ] && [ "${HPC_MPI}" != "nvidiampi" ]
then
    HPC_MPI=openmpi
fi

export HPC_MPI
export HPC_COMPILER

main
 
# Changelog
# * Version 1.0 * support Amazon Linux 2 for building any WRF version on aarch64
# * Version 2.0 * add support on Intel and AMD compiler on both aarch64 and x86_64(intel)
# * Version 2.1 * fix Intel compiler dependencies
# * Version 2.2 * add WRF double precision patch
# * Version 2.3 * remove duplicated build_openmpi
# * Version 3.0 * support Amazon Linux 2022 by solving tirpc path issue
# * Version 3.1 * add command line build option 
# * Version 3.2 * support build all or just the WRF
# * Version 3.3 * add install_ncl.txt and backport tirpc support to 3.x
# * Version 3.5 * patch with FCOPTIM for fortran optimization
# * Version 3.6 * provide patches for ALL WRF versions
# * Version 3.7 * disable nproc for make avoiding build error
# * Version 3.9 * add -j WRF build info
# * Version 5.0 * remove unset_compiler_env from WRF version greater than 4.2
# * Version 5.1 * add vendor's compiler LIBRARY_PATH to LD_LIBRARY_PATH avoiding missing library from the compiler
# * Version 5.2 * add Intel icc/ifort support for all versions
# * Version 5.3 * enable Amazon EFA libfabric(OFI) support
# * Version 5.5 * automatically detect and enable Amazon EFA libfabric(OFI)
# * Version 6.0 * add Clang/ARMClang support, also add the ability to build the latest version GNU/GCC
# * Version 6.1 * remove build/host/target from packages to support all compilers, like clang/armclang
# * Version 6.2 * add armclang/clang openmpi support
# * Version 6.3 * remove flags "-march=native" for armclang/clang
# * Version 6.5 * upgrade ARM compiler to v22.1
# * Version 6.6 * fix $(which <command>), because ARM's gcc machine name is aarch64-linux-gnu, but the prefix of nm, as and ranlib is aarch64-linux-gnu-gcc
# * Version 6.7 * disable threads for the first stage of gcc compiling
# * Version 6.8 * add --with-sysroot to avoid No such file or directory of crti.o -lt  
#/${PREFIX}x86_64/tmp/${HPC_COMPILER}/x86_64-bing-linux/bin/ld: cannot find crti.o: No such file or directory
#/${PREFIX}x86_64/tmp/${HPC_COMPILER}/x86_64-bing-linux/bin/ld: cannot find -lc: No such file or directory
#/${PREFIX}x86_64/tmp/${HPC_COMPILER}/x86_64-bing-linux/bin/ld: cannot find crtn.o: No such file or directory
# * Version 6.9 * change netcdf-fortran compiler from mpicc/mpif90/mipf77 to no wrappered, Add F77 as it is required for nf_test
# * Version 7.0 * add multiple compilers support on one platform, all new program are installed into ${HPC_PREFIX}/${HPC_COMPILER}
# * Version 7.1 * add command line options parsing with getopts
# * Version 7.2 * pre-set HPC_COMPILER before set_hpc_build_env and set_compiler_env
# * Version 7.3 * acquires version # after the command line parsing
# * Version 7.5 * update history changelog
# * Version 7.6 * support parallel compiling and logging with different compilers
# * Version 7.7 * change "mpicc -cc=$(SCC)" to "mpicc" for fixing openmpi build issue
# * Version 7.8 * install env.sh and test.sh to ${PREFIX}/scripts, update test.sh to support command line option with compiler vendor
# * Version 7.9 * Amazon Linux 2 system with gcc10 installed will causing clang missing -lstdc++ and -lquadmath
# * Version 8.0 * add support for building WPS
# * Version 8.1 * add large file support set WRFIO_NCD_LARGE_FILE_SUPPORT=1
# wrf.exe: ../../libsrc/posixio.c:294: px_pgout: Assertion `*posp == OFF_NONE || *posp == lseek(nciop->fd, 0, SEEK_CUR)' failed.
#Program received signal SIGABRT: Process abort signal.
#Backtrace for this error:
#0  0x400039b4785b in ???
# ...
#14  0x400039b7c01b in nf_put_vara_real_
#        at ../../fortran/nf_varaio.F90:372
# * Version 8.2 * increase OMP_STACKSIZE to 128M to avoid segment fault for binary compiled by icc/ifort
# https://mailman.ucar.edu/pipermail/wrf-users/2016/004429.html
# https://stackoverflow.com/questions/13264274/why-segmentation-fault-is-happening-in-this-openmp-code
# * Version 8.3 * Add Intel compilers support on AMD platform
# * Version 9.0 * Rename project from WRF Builder to HPC builder, standardizes and modularizes the build procedure, add osu support
# * Version 9.1 * Support build VASP on Aarch64(with new module scalapack) and update Intel compiler to 2022.4, AMD compiler to 4.0.0
# * Version 10.0 * Refactor the application to support various MPI implementations, all new program are installed into ${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI} now
# * Version 11.0 * Amazon Linux 2023 + FSx for Lustre: no system update by default, refuse a local /fsx prefix, source cache (HPC_SRC_CACHE/HPC_SRC_S3) with sha256 checks, HPC_CPU_TARGET, WRF/WPS/WRFDA 4.6.0, new OBSGRID module
