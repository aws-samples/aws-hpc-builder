#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.

# OBSGRID (objective analysis of observations onto WPS met_em files) has no release tags,
# so the module version is the upstream commit.
OBSGRID_VERSION=${2:-d31e8291e98e1a4ae7e2049af14e6942000121f2}
OBSGRID_SRC="OBSGRID-${OBSGRID_VERSION}.tar.gz"
DISABLE_COMPILER_ENV=false
# shared helpers for WRF, WRFDA, WPS and OBSGRID (modules are sourced from the build directory)
source ../scripts/wrf_common.sh

install_sys_dependency_for_obsgrid()
{
    case ${S_VERSION_ID} in
	7|8)
	    if command -v dnf > /dev/null 2>&1
	    then
		sudo dnf -y install tcsh perl
	    else
		sudo yum -y install tcsh perl
	    fi
	    ;;
	18|20)
	    sudo apt-get -y update
	    sudo apt-get -y install tcsh perl
	    ;;
	*)
	    exit 1
	    ;;
    esac
}

download_obsgrid()
{
    echo "zzz *** $(date) *** Downloading source code ${OBSGRID_SRC}"
    if [ -f ${OBSGRID_SRC} ]
    then
	return
    fi
    curl --retry 3 -fL -o "${OBSGRID_SRC}" "https://github.com/wrf-model/OBSGRID/archive/${OBSGRID_VERSION}.tar.gz"
}

install_obsgrid()
{
    echo "zzz *** $(date) *** Build OBSGRID-${OBSGRID_VERSION}"
    verify_sources "${OBSGRID_SRC}" || exit 1
    sudo rm -rf "${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/OBSGRID-${OBSGRID_VERSION}"
    extract_wrf_source "${OBSGRID_SRC}" "OBSGRID-${OBSGRID_VERSION}" || exit 1
    cd "OBSGRID-${OBSGRID_VERSION}"

    export NETCDF=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
    # Upstream has no aarch64 stanza; its gfortran settings are architecture neutral.
    if [ "${SARCH}" == "aarch64" ]
    then
	sed -i -E '/^#ARCH.*PC Linux.*x86_64, gfortran compiler/ s/x86_64/x86_64 aarch64/' arch/configure.defaults
    fi

    OBSGRID_CONFIG=$(obsgrid_gnu_menu_choice)
    if [ -z "${OBSGRID_CONFIG}" ]
    then
	echo "ERROR: no gfortran option in the OBSGRID configure menu" 1>&2
	exit 1
    fi
    echo -e "${OBSGRID_CONFIG}\n" | ./configure || exit 2

    # Shared NetCDF-Fortran: link the Fortran library before NetCDF-C. gfortran 10+ needs
    # -fallow-argument-mismatch for the legacy sources. Use the stack compiler's cpp.
    sed -i -E "s|^NETCDF_LIBS[[:space:]]*=.*|NETCDF_LIBS     =       -L${NETCDF}/lib -L${NETCDF}/lib64 -lnetcdff -lnetcdf|" configure.oa
    sed -i -E '/^(FFLAGS|F77FLAGS)[[:space:]]*=/ s|$| -fallow-argument-mismatch|' configure.oa
    sed -i -E "s|^CPP[[:space:]]*=.*|CPP             =       $(dirname $(command -v gfortran))/cpp -P -nostdinc -traditional-cpp|" configure.oa

    # The upstream Makefile has no parallel dependency edges
    unset MAKEFLAGS
    ./compile >> "${HPC_BUILD_LOG}" 2>&1 || exit 1
    if [ ! -x obsgrid.exe ] && [ ! -x src/obsgrid.exe ]
    then
	echo "ERROR: OBSGRID build did not produce obsgrid.exe" 1>&2
	exit 1
    fi
    cd ..
    sudo mv "OBSGRID-${OBSGRID_VERSION}" "${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/"
}

update_obsgrid_version()
{
    MODULE_VERSION=${OBSGRID_VERSION}
}
