#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.
#
# Download the archives pinned in modules/sources.lock, check their SHA256 and optionally
# upload them to S3, so that hpc_build.sh can build from HPC_SRC_S3 / HPC_SRC_CACHE on hosts
# with slow access to upstream sites (for example AWS China regions, where GitHub and the
# Arm download site run at about 20-60 KB/s). Run it where downloads are fast: an EC2
# instance in a global region, or a laptop.
#
# Usage:
#   [OUT_DIR=./src-cache] scripts/fetch_sources.sh [--with-compiler]
#   S3_URI=s3://my-bucket/hpc-src AWS_PROFILE=<profile> AWS_REGION=cn-northwest-1 \
#     scripts/fetch_sources.sh --with-compiler --upload
# then build with:  HPC_SRC_S3=s3://my-bucket/hpc-src sudo -E ./hpc_build.sh ...
#
#   --with-compiler  also fetch the Arm Compiler for Linux package (about 2 GB)
#   --upload         copy each verified file to S3_URI (every time: nothing on the S3 side proves
#                    that an existing object still has the pinned content).
#                    Build nodes then need only s3:GetObject on the prefix (hpc_build.sh copies
#                    the files listed in modules/sources.lock one by one).
# Works on Linux and macOS (bash 3.2+, curl, sha256sum or shasum; aws CLI only for --upload).
set -Eeuo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LOCK=${LOCK:-${SCRIPT_DIR}/../modules/sources.lock}
OUT_DIR=${OUT_DIR:-${PWD}/src-cache}
S3_URI=${S3_URI:-}
WITH_COMPILER=0
UPLOAD=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --with-compiler) WITH_COMPILER=1 ;;
        --upload) UPLOAD=1 ;;
        -h|--help) sed -n '5,19p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done
[[ -r "${LOCK}" ]] || { echo "ERROR: ${LOCK} not found" >&2; exit 2; }
if [[ "${UPLOAD}" == 1 ]]; then
    [[ -n "${S3_URI}" ]] || { echo "ERROR: --upload needs S3_URI, e.g. s3://my-bucket/hpc-src" >&2; exit 2; }
    command -v aws >/dev/null 2>&1 || { echo "ERROR: aws CLI not found" >&2; exit 2; }
fi
mkdir -p "${OUT_DIR}"

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi
}
curl_progress=(-sS)
[[ -t 2 ]] && curl_progress=(--progress-bar)
aws_region_args=()
[[ -n "${AWS_REGION:-}" ]] && aws_region_args=(--region "${AWS_REGION}")

failures=0
fetch_one() {
    local expected=$1 name=$2 url=$3
    local dest="${OUT_DIR}/${name}" tmp actual
    if [[ -s "${dest}" && "$(sha256_of "${dest}")" == "${expected}" ]]; then
        echo "OK (cached)  ${name}"
    else
        tmp="${dest}.part.$$"
        echo "DOWNLOAD     ${name} <- ${url%%\?*}"
        if ! curl -fL --retry 3 "${curl_progress[@]}" -o "${tmp}" "${url}"; then
            rm -f "${tmp}"; echo "FAIL         ${name}: download failed"; failures=$((failures + 1)); return
        fi
        actual=$(sha256_of "${tmp}")
        if [[ "${actual}" != "${expected}" ]]; then
            rm -f "${tmp}"; echo "FAIL         ${name}: sha256 ${actual}, expected ${expected}"; failures=$((failures + 1)); return
        fi
        mv "${tmp}" "${dest}"
        echo "OK           ${name}"
    fi
    if [[ "${UPLOAD}" == 1 ]]; then
        # always upload the verified local copy; builds check the sha256 again after download
        local uri="${S3_URI%/}/${name}"
        if aws ${aws_region_args[@]+"${aws_region_args[@]}"} s3 cp --only-show-errors "${dest}" "${uri}"; then
            echo "S3 OK        ${name}"
        else
            echo "FAIL         ${name}: upload to ${S3_URI%/}/ failed"; failures=$((failures + 1))
        fi
    fi
}

while read -r sha name url; do
    [[ -z "${sha}" || "${sha}" == \#* ]] && continue
    if [[ "${name}" == arm-compiler-for-linux_* && "${WITH_COMPILER}" != 1 ]]; then
        echo "SKIP         ${name} (use --with-compiler)"
        continue
    fi
    fetch_one "${sha}" "${name}" "${url}" < /dev/null
done < "${LOCK}"

echo "OUT_DIR=${OUT_DIR}"
[[ "${UPLOAD}" == 1 ]] && echo "S3_URI=${S3_URI}"
echo "FAILURES=${failures}"
(( failures == 0 ))
