#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.
#
# Helpers shared by the WRF, WRFDA and WPS modules.

# Extract a WRF archive into ./WRF-<version> whatever its top directory is called
# (release assets unpack to WRFV<version>, tag archives to WRF-<version>).
extract_wrf_source()
{
    local archive=$1 target=$2 topdir
    topdir=$(tar tf "${archive}" | head -n1 | cut -d/ -f1)
    sudo rm -rf "${topdir}" "${target}"
    tar xf "${archive}" || return 1
    if [ "${topdir}" != "${target}" ]
    then
	mv "${topdir}" "${target}"
    fi
}

# Fetch Noah-MP only when the source tree does not already contain it.
ensure_noahmp()
{
    local version=$1
    if [ -n "$(find phys/noahmp -name '*.F*' -print -quit 2>/dev/null)" ]
    then
	return 0
    fi
    rm -rf phys/noahmp
    git clone --branch release-v$(echo ${version} | awk -F. '{print $1"."$2}')-WRF https://github.com/NCAR/noahmp.git phys/noahmp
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
