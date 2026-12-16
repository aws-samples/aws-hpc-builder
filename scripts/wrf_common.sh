#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.
#
# Helpers shared by the WRF, WRFDA, WPS and OBSGRID modules.

# Extract a WRF archive into ./WRF-<version> whatever its top directory is called
# (release assets unpack to WRFV<version>, tag archives to WRF-<version>).
# The archive must unpack into one plain directory: its name is passed to "sudo rm -rf" and mv.
extract_wrf_source()
{
    local archive=$1 target=$2 topdir
    topdir=$(tar tf "${archive}" | sed 's|^\./||' | cut -d/ -f1 | sort -u)
    if [[ ! "${topdir}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [[ ! "${target}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]
    then
	echo "ERROR: ${archive} must unpack into one top directory with a plain name, found: $(echo ${topdir} | cut -c1-200)"
	return 1
    fi
    sudo rm -rf "./${topdir}" "./${target}"
    tar --no-same-owner -xf "${archive}" || return 1
    if [ "${topdir}" != "${target}" ]
    then
	mv "./${topdir}" "./${target}"
    fi
}

# Noah-MP commit that each WRF release pins as its phys/noahmp submodule (wrf-model/WRF at the
# release tag). Release assets already contain Noah-MP; tag archives and other versions do not.
noahmp_commit_for()
{
    case "$1" in
	4.4|4.4.1)   echo ed567e487ece60b87c33c76037f49802b92e7012 ;;
	4.4.2)       echo 8a8073e673299babe9c68c1756d885ac06544d00 ;;
	4.5)         echo 3be0b2860dab167006a0b3c4822e234ca253c3df ;;
	4.5.1|4.5.2) echo 981d4f859ce6c64213d38a783654c05b47b3485e ;;
	4.6.0|4.6.1) echo 848f54ad3d28c4303151fe5ad83724e232694422 ;;
	4.7.0|4.7.1) echo e5c0859874407859936739e8be8741f9aed369ee ;;
    esac
}

# Fetch Noah-MP only when the source tree does not already contain it, at the commit the WRF
# release pins. A version without a pinned commit stops the build unless noahmp-<version> is in
# HPC_UNPINNED_SOURCES, which takes the tip of the release branch instead.
ensure_noahmp()
{
    local version=$1 commit url=https://github.com/NCAR/noahmp.git
    if [ -n "$(find phys/noahmp -name '*.F*' -print -quit 2>/dev/null)" ]
    then
	return 0
    fi
    rm -rf phys/noahmp
    commit=$(noahmp_commit_for "${version}")
    if [ -z "${commit}" ]
    then
	if ! unpinned_allowed "noahmp-${version}"
	then
	    echo "ERROR: no Noah-MP commit pinned for WRF ${version}; add it to noahmp_commit_for in scripts/wrf_common.sh, or add noahmp-${version} to HPC_UNPINNED_SOURCES to use the release branch tip"
	    return 1
	fi
	echo "WARNING: WRF ${version}: Noah-MP from the tip of its release branch, not pinned (noahmp-${version} in HPC_UNPINNED_SOURCES)"
	git clone --branch release-v$(echo ${version} | awk -F. '{print $1"."$2}')-WRF "${url}" phys/noahmp
	return
    fi
    git clone --no-checkout "${url}" phys/noahmp || return 1
    git -C phys/noahmp cat-file -e "${commit}^{commit}" 2>/dev/null || git -C phys/noahmp fetch origin "${commit}" || return 1
    git -C phys/noahmp checkout -q --detach "${commit}" || return 1
    if [ "$(git -C phys/noahmp rev-parse HEAD)" != "${commit}" ]
    then
	echo "ERROR: Noah-MP checkout is not at the pinned commit ${commit}"
	return 1
    fi
}

# Choose the configure option by its label rather than a fixed number; the numbering changes
# between WRF releases. Prints the option number of <mode> on the first "GNU (gfortran/gcc)"
# row, which is the stanza patched by patch/wrf/WRF-4.z-aarch64-*.patch.
# usage: wrf_gnu_menu_choice <configure arguments> <serial|smpar|dmpar|dm+sm>
wrf_gnu_menu_choice()
{
    local row
    row=$(printf '1\n1\n' | ./configure $1 2>/dev/null | grep -E '^[[:space:]]*1\.[[:space:]]+\(serial\).*GNU \(gfortran/gcc\)' | head -n1)
    [ -n "${row}" ] || return 1
    grep -oE "[0-9]+\.[[:space:]]+\($(echo $2 | sed 's/+/\\+/')\)" <<< "${row}" | grep -oE '^[0-9]+'
}

# Prints the WPS configure option number for <mode> on the aarch64 gfortran row.
# usage: wps_gnu_menu_choice <serial|serial_NO_GRIB2|dmpar|dmpar_NO_GRIB2>
wps_gnu_menu_choice()
{
    printf '1\n' | ./configure 2>/dev/null | grep -E "aarch64.*gfortran.*\($1\)" | head -n1 | sed -E 's/^[[:space:]]*([0-9]+)\..*/\1/' | grep -E '^[0-9]+$'
}

# OBSGRID's configure lists one row per compiler stanza; pick the gfortran one.
obsgrid_gnu_menu_choice()
{
    printf '1\n' | ./configure 2>/dev/null | grep -E '^[[:space:]]*[0-9]+\..*gfortran' | head -n1 | sed -E 's/^[[:space:]]*([0-9]+)\..*/\1/' | grep -E '^[0-9]+$'
}

# Optimisation profile for WRF and WRFDA with the aarch64 GNU stanza (armgcc, gcc).
# Measured with WRF 4.6.0, NCAR CONUS 12 km benchmark, 64 MPI ranks on c8g.16xlarge (Graviton4),
# time per step relative to WRF's default -O2 dmpar build:
#   ieee  dmpar; FCOPTIM = -O3 -mcpu=<HPC_CPU_TARGET> -funroll-loops; IEEE floating point and
#         the system libm. 5.4% faster. Runs with the usual 8-10 MB stack limit.
#   fast  dm+sm; the -Ofast flags of patch/wrf/WRF-4.z-aarch64-*.patch with ArmPL libamath.
#         9.1% faster, not IEEE conforming (finite-math assumptions). -Ofast implies
#         -fstack-arrays, so wrf.exe needs "ulimit -s unlimited" (it crashed with a 10 MB limit);
#         adding -fno-stack-arrays avoids that but made it 2.9% slower than ieee.
# Field differences against the -O2 build were the same size for both profiles and for a
# GCC 11.5 -O2 build (CONUS T2 RMSE about 0.5% of its spread).
wrf_opt_mode()
{
    case "${HPC_OPT_PROFILE:-ieee}" in
	fast) echo "dm+sm" ;;
	*) echo "dmpar" ;;
    esac
}

# apply_wrf_opt_profile <configure.wrf>
apply_wrf_opt_profile()
{
    local f=$1 target=${HPC_CPU_TARGET:-native}
    case "${HPC_OPT_PROFILE:-ieee}" in
	ieee)
	    sed -i -E "s|^FCOPTIM[[:space:]]*=.*|FCOPTIM         =       -O3 -mcpu=${target} -funroll-loops|" "${f}"
	    sed -i -E "s|^LDFLAGS_LOCAL[[:space:]]*=.*|LDFLAGS_LOCAL   =|" "${f}"
	    ;;
	fast)
	    sed -i "s/-mcpu=native/-mcpu=${target}/g" "${f}"
	    ;;
	*)
	    echo "ERROR: HPC_OPT_PROFILE must be ieee or fast, got ${HPC_OPT_PROFILE}" 1>&2
	    return 1
	    ;;
    esac
    echo "zzz *** $(date) *** WRF optimisation profile ${HPC_OPT_PROFILE:-ieee}:"
    grep -E '^(FCOPTIM|LDFLAGS_LOCAL)' "${f}"
}
