#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2026 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.
#
# Acceptance check for a WRF stack built by hpc_build.sh on shared storage (FSx for Lustre).
# Run it on a node that only mounts the file system, ideally a compute node of each queue.
# It re-executes itself in an empty environment, loads only ${PREFIX}/scripts/env.sh and
# checks that every program resolves its libraries from PREFIX or the OS image, that MPI
# wrappers use the stack compiler, that MPI and NetCDF work, and that the binaries were
# built for a CPU this node supports.
#
# usage: [PREFIX=/fsx] [HPC_ENV_ARGS="0 0"] [REPORT=/tmp/x.log] wrf_verify.sh [--smoke <case_dir>]
#   HPC_ENV_ARGS  arguments for env.sh: <compiler> <MPI> (default "0 0": vendor compiler, Open MPI)
#   WRF_VERSION / WPS_VERSION / WRFDA_VERSION / OBSGRID_VERSION  default: newest installed
#   --smoke <case_dir>  also run mpirun -np 2 real.exe and wrf.exe in a copy of a small case
#                       (namelist.input and met_em.d01.*) and require SUCCESS COMPLETE
# Exit status is non-zero when any check fails. NOT_VERIFIED items are reported separately.
set -Eeo pipefail

PREFIX=${PREFIX:-/fsx}
HPC_ENV_ARGS=${HPC_ENV_ARGS:-0 0}
if [[ "${WRF_VERIFY_CLEAN:-0}" != 1 ]]; then
    exec env -i HOME="${HOME:-/root}" PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
        PREFIX="${PREFIX}" HPC_ENV_ARGS="${HPC_ENV_ARGS}" \
        ${REPORT:+REPORT="${REPORT}"} ${WRF_VERSION:+WRF_VERSION="${WRF_VERSION}"} \
        ${WPS_VERSION:+WPS_VERSION="${WPS_VERSION}"} ${WRFDA_VERSION:+WRFDA_VERSION="${WRFDA_VERSION}"} \
        ${OBSGRID_VERSION:+OBSGRID_VERSION="${OBSGRID_VERSION}"} \
        WRF_VERIFY_CLEAN=1 bash --noprofile --norc "$0" "$@"
fi

SMOKE_DIR=
while [[ $# -gt 0 ]]; do
    case "$1" in
        --smoke) [[ $# -ge 2 ]] || { echo "--smoke needs a directory" >&2; exit 2; }; SMOKE_DIR=$2; shift 2 ;;
        -h|--help) sed -n '5,18p' "$0"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

VERIFY_DIR=$(mktemp -d /tmp/wrf-verify.XXXXXX)
# mktemp creates the default report exclusively (mode 0600), so a file or symlink planted
# under a guessable /tmp name cannot redirect it; the work dir is removed on success.
REPORT=${REPORT:-$(mktemp --suffix=.log /tmp/wrf-verify-$(id -u)-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX)}
exec > >(tee "${REPORT}") 2>&1

passes=0; failures=0; warnings=0; not_verified=0
pass() { echo "PASS: $*"; passes=$((passes + 1)); }
fail() { echo "FAIL: $*"; failures=$((failures + 1)); }
warn() { echo "WARN: $*"; warnings=$((warnings + 1)); }
nv()   { echo "NOT_VERIFIED: $*"; not_verified=$((not_verified + 1)); }
info() { echo "INFO: $*"; }

echo "=== NODE ==="
date -u +%Y-%m-%dT%H:%M:%SZ; hostname -f 2>/dev/null || hostname
uname -m; nproc
if findmnt -n -t lustre -T "${PREFIX}" >/dev/null 2>&1; then
    pass "${PREFIX} is on FSx for Lustre ($(findmnt -n -o SOURCE -T "${PREFIX}"))"
else
    warn "${PREFIX} is not on a Lustre mount; this does not prove the shared-storage layout"
fi
if [[ ${EUID} -eq 0 ]]; then
    export OMPI_ALLOW_RUN_AS_ROOT=1 OMPI_ALLOW_RUN_AS_ROOT_CONFIRM=1
    warn "running as root (mpirun allowed via OMPI_ALLOW_RUN_AS_ROOT); run as a cluster user for a realistic check"
fi

echo "=== ENVIRONMENT (${PREFIX}/scripts/env.sh ${HPC_ENV_ARGS}) ==="
[[ -r "${PREFIX}/scripts/env.sh" ]] || { fail "${PREFIX}/scripts/env.sh is missing"; echo "FAILURES=${failures}"; exit 1; }
# env.sh and compiler.sh are written for interactive shells
set +e
# shellcheck disable=SC1090,SC2086
source "${PREFIX}/scripts/env.sh" ${HPC_ENV_ARGS}
set -e
STACK=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}
echo "HPC_PREFIX=${HPC_PREFIX} HPC_COMPILER=${HPC_COMPILER} HPC_MPI=${HPC_MPI}"
[[ -d "${STACK}" ]] || { fail "stack directory ${STACK} is missing"; echo "FAILURES=${failures}"; exit 1; }

newest() { ls -d "$1"-* 2>/dev/null | sed "s|^$1-||" | sort -V | tail -n1 || true; }
WRF_VERSION=${WRF_VERSION:-$(newest "${STACK}/WRF")}
WPS_VERSION=${WPS_VERSION:-$(newest "${STACK}/WRF-${WRF_VERSION}/WPS")}
WRFDA_VERSION=${WRFDA_VERSION:-$(newest "${STACK}/WRFDA")}
OBSGRID_VERSION=${OBSGRID_VERSION:-$(newest "${STACK}/OBSGRID")}
WRF_DIR=${STACK}/WRF-${WRF_VERSION}
WPS_DIR=${WRF_DIR}/WPS-${WPS_VERSION}
WRFDA_DIR=${STACK}/WRFDA-${WRFDA_VERSION}
OBSGRID_DIR=${STACK}/OBSGRID-${OBSGRID_VERSION}
echo "WRF=${WRF_VERSION:-none} WPS=${WPS_VERSION:-none} WRFDA=${WRFDA_VERSION:-none} OBSGRID=${OBSGRID_VERSION:-none}"

echo "=== TOOLCHAIN AND MPI ==="
for tool in gcc gfortran; do
    p=$(command -v ${tool} || true)
    if [[ "${p}" == "${PREFIX}"/* ]]; then pass "${tool} resolves under PREFIX: ${p}"; else fail "${tool} resolves outside PREFIX: ${p:-not found}"; fi
done
for tool in mpicc mpif90 mpirun; do
    p=$(command -v ${tool} || true)
    if [[ "${p}" == "${STACK}"/* ]]; then pass "${tool} resolves to the stack: ${p}"; else fail "${tool} is not the stack MPI: ${p:-not found}"; fi
done
if command -v mpicc >/dev/null 2>&1; then
    w_cc=$(readlink -f "$(command -v "$(mpicc --showme:command)")" 2>/dev/null || true)
    w_fc=$(readlink -f "$(command -v "$(mpif90 --showme:command)")" 2>/dev/null || true)
    if [[ "${w_cc}" == "$(readlink -f "$(command -v gcc)")" && "${w_fc}" == "$(readlink -f "$(command -v gfortran)")" ]]; then
        pass "MPI wrappers call the stack compiler (${w_cc}, ${w_fc})"
    else
        fail "MPI wrappers call ${w_cc} / ${w_fc}, not the stack compiler"
    fi
    mpirun --version 2>/dev/null | head -n1
    if [[ -d /opt/amazon/efa ]]; then
        if ompi_info 2>/dev/null | grep -q 'MCA mtl: ofi'; then
            pass "Open MPI has the OFI (libfabric/EFA) component"
        else
            fail "Open MPI was built without OFI although /opt/amazon/efa exists"
        fi
        if /opt/amazon/efa/bin/fi_info -p efa >/dev/null 2>&1; then
            info "EFA device present on this node; run a two-node osu_latency/osu_bw to validate the fabric"
            efa_node=1
        else
            info "no EFA device on this node (expected on instance types without EFA, e.g. c8g.16xlarge)"
        fi
    fi
fi

# systemd-logind removes a user's POSIX shared memory (/dev/shm) when the user's last session
# ends (RemoveIPC=yes, the default). A login session that closes while a job runs, for example
# the short one ParallelCluster opens when a job starts, then deletes the regions MPI ranks use
# on the node; with libfabric on EFA the ranks spin forever waiting for them.
remove_ipc=$(busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager RemoveIPC 2>/dev/null | awk '{print $2}' || true)
case "${remove_ipc}" in
    false) pass "systemd-logind keeps shared memory after logouts (RemoveIPC=no)" ;;
    true)
        if [[ "${efa_node:-0}" == 1 ]]; then
            fail "systemd-logind RemoveIPC=yes: MPI shared memory is deleted when a session ends, EFA jobs can hang. Set RemoveIPC=no in /etc/systemd/logind.conf.d/ and restart systemd-logind"
        else
            warn "systemd-logind RemoveIPC=yes: MPI shared memory is deleted when a session ends; set RemoveIPC=no in /etc/systemd/logind.conf.d/"
        fi ;;
    *) nv "could not read the systemd-logind RemoveIPC setting" ;;
esac
echo "=== CPU TARGET ==="
cpu_rank() { case "$1" in 0xd0c|neoverse-n1) echo 1 ;; 0xd40|neoverse-v1) echo 2 ;; 0xd4f|neoverse-v2) echo 3 ;; *) echo 0 ;; esac; }
host_part=$(awk '/^CPU part/{print $NF; exit}' /proc/cpuinfo)
if [[ -r "${STACK}/.build-info" ]]; then
    while read -r mod target_kv part_kv rest; do
        target=${target_kv#cpu_target=}; part=${part_kv#build_cpu_part=}
        case "${mod}" in
            wrf-*|wrfda-*)
                profile=$(sed -nE 's/.*opt_profile=([^ ]*).*/\1/p' <<< "${rest}")
                [[ -n "${profile}" ]] && info "${mod}: optimisation profile ${profile}"
                if [[ "${profile}" == fast && "$(ulimit -s)" != unlimited ]]; then
                    warn "${mod}: profile fast (-Ofast, stack arrays) needs 'ulimit -s unlimited' in jobs; this shell has $(ulimit -s) KB"
                fi
                ;;
        esac
        [[ "${target}" == native ]] && need=${part} || need=${target}
        if [[ $(cpu_rank "${need}") -eq 0 || $(cpu_rank "${host_part}") -eq 0 ]]; then
            info "${mod}: built for ${target} (build host CPU part ${part}); this node is ${host_part:-unknown}"
        elif [[ $(cpu_rank "${host_part}") -ge $(cpu_rank "${need}") ]]; then
            pass "${mod}: built for ${need}, runs on this CPU (${host_part})"
        else
            fail "${mod}: built for ${need}, this node (${host_part}) lacks those instructions; rebuild with HPC_CPU_TARGET"
        fi
    done < <(grep -E '^(wrf|wps|wrfda|obsgrid|openmpi|netcdf-c|netcdf-fortran|hdf5|pnetcdf)-' "${STACK}/.build-info" | sort -u -k1,1)
else
    nv "no ${STACK}/.build-info; cannot tell which CPU the stack was built for"
fi

echo "=== MPI TWO-RANK TEST ==="
cat > "${VERIFY_DIR}/hello.c" <<'SRC'
#include <mpi.h>
#include <stdio.h>
int main(int argc, char **argv) {
    int rank, size;
    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);
    printf("rank=%d size=%d\n", rank, size);
    MPI_Finalize();
    return size == 2 ? 0 : 2;
}
SRC
if mpicc "${VERIFY_DIR}/hello.c" -o "${VERIFY_DIR}/hello" && out=$(OMP_NUM_THREADS=1 mpirun -np 2 "${VERIFY_DIR}/hello" 2>&1); then
    echo "${out}"
    [[ $(grep -c 'size=2' <<< "${out}") -eq 2 ]] && pass "Open MPI two-rank run" || fail "Open MPI two-rank run: ${out}"
else
    fail "Open MPI two-rank run: ${out:-compile failed}"
fi

echo "=== MPI FULL-NODE TEST ==="
# One rank per core with the transport mpirun picks by default (on EFA instances that is the
# OFI/EFA path, also between ranks on the same node), exchanging halo-sized messages and
# collectives the way WRF does. A transport problem shows up here as a hang, not an error.
cat > "${VERIFY_DIR}/comm.c" <<'SRC'
#include <mpi.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    int rank, size, i, it, n = 1 << 19, a2a = 8192;
    MPI_Init(&argc, &argv);
    MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    MPI_Comm_size(MPI_COMM_WORLD, &size);
    double *s = malloc(n * sizeof(double)), *r = malloc(n * sizeof(double));
    double *as = malloc((size_t)size * a2a * sizeof(double)), *ar = malloc((size_t)size * a2a * sizeof(double));
    for (i = 0; i < n; i++) s[i] = rank;
    for (i = 0; i < size * a2a; i++) as[i] = rank;
    double t = MPI_Wtime(), sum = 0;
    for (it = 0; it < 20; it++) {
        int len = (it % 2) ? 1024 : n;   /* small and 4 MB halo-like exchanges with both neighbours */
        MPI_Sendrecv(s, len, MPI_DOUBLE, (rank + 1) % size, 1, r, len, MPI_DOUBLE, (rank + size - 1) % size, 1, MPI_COMM_WORLD, MPI_STATUS_IGNORE);
        MPI_Sendrecv(s, len, MPI_DOUBLE, (rank + size - 1) % size, 2, r, len, MPI_DOUBLE, (rank + 1) % size, 2, MPI_COMM_WORLD, MPI_STATUS_IGNORE);
        MPI_Alltoall(as, a2a, MPI_DOUBLE, ar, a2a, MPI_DOUBLE, MPI_COMM_WORLD);
        MPI_Allreduce(s, r, 1024, MPI_DOUBLE, MPI_SUM, MPI_COMM_WORLD);
        sum = r[0];
    }
    MPI_Barrier(MPI_COMM_WORLD);
    if (rank == 0) printf("COMM ranks=%d seconds=%.2f allreduce=%.0f expected=%.0f\n", size, MPI_Wtime() - t, sum, size * (size - 1) / 2.0);
    MPI_Finalize();
    return sum == size * (size - 1) / 2.0 ? 0 : 2;
}
SRC
ncores=$(nproc)
if mpicc -O2 "${VERIFY_DIR}/comm.c" -o "${VERIFY_DIR}/comm"; then
    t0=${SECONDS}
    rc=0
    out=$(OMP_NUM_THREADS=1 timeout 300 mpirun -np "${ncores}" --bind-to core --map-by core "${VERIFY_DIR}/comm" 2>&1) || rc=$?
    echo "${out}" | tail -n 5
    if [[ ${rc} -eq 0 ]] && grep -q "COMM ranks=${ncores} " <<< "${out}"; then
        pass "Open MPI ${ncores}-rank exchange on one node ($((SECONDS - t0)) s)"
    elif [[ ${rc} -eq 124 ]]; then
        fail "Open MPI ${ncores}-rank exchange on one node did not finish in 300 s (transport hang; see the MPI notes in the troubleshooting guide)"
    else
        fail "Open MPI ${ncores}-rank exchange on one node failed (rc=${rc})"
    fi
else
    fail "Open MPI ${ncores}-rank exchange: compile failed"
fi
echo "=== NETCDF FORTRAN WRITE/READ ==="
cat > "${VERIFY_DIR}/nc.f90" <<'SRC'
program nc
  use netcdf
  implicit none
  integer :: ncid, dimid, vid, i
  integer, dimension(3) :: w = (/ 4, 6, 10 /), r
  call chk(nf90_create('t.nc', NF90_CLOBBER, ncid))
  call chk(nf90_def_dim(ncid, 'n', 3, dimid))
  call chk(nf90_def_var(ncid, 'v', NF90_INT, dimid, vid))
  call chk(nf90_enddef(ncid))
  call chk(nf90_put_var(ncid, vid, w))
  call chk(nf90_close(ncid))
  call chk(nf90_open('t.nc', NF90_NOWRITE, ncid))
  call chk(nf90_get_var(ncid, vid, r))
  call chk(nf90_close(ncid))
  do i = 1, 3
    if (r(i) /= w(i)) call exit(10)
  end do
contains
  subroutine chk(s)
    integer, intent(in) :: s
    if (s /= nf90_noerr) then
      print *, trim(nf90_strerror(s))
      call exit(1)
    end if
  end subroutine chk
end program nc
SRC
if (cd "${VERIFY_DIR}" && gfortran $(nf-config --fflags) nc.f90 -o nc $(nf-config --flibs) && ./nc && ncdump t.nc | tr -d ' \n' | grep -q 'v=4,6,10;'); then
    pass "NetCDF-Fortran write, read-back and ncdump values match"
else
    fail "NetCDF-Fortran write/read-back check"
fi

echo "=== NETCDF-4 (HDF5) WRITE/READ ==="
# Many inputs from outside the stack are NetCDF-4 files, which are HDF5 underneath: NCAR's WRF
# benchmark inputs, ERA5 downloads, wrfinput/wrfout written by other WRF builds. A NetCDF-C
# built without HDF5 cannot open them (WRF reports "error opening wrfinput_d01 ... ierr=-1021").
# nc-config --has-nc4 is not enough: NetCDF-C 4.9 reports yes even without HDF5.
echo "nc-config --has-hdf5: $(nc-config --has-hdf5 2>&1)  nf-config --has-nc4: $(nf-config --has-nc4 2>&1)"
cat > "${VERIFY_DIR}/nc4.cdl" <<'CDL'
netcdf nc4 { dimensions: x = 3 ; variables: int v(x) ; data: v = 4, 6, 10 ; }
CDL
if (cd "${VERIFY_DIR}" && ncgen -k nc4 -o nc4c.nc nc4.cdl && [[ "$(ncdump -k nc4c.nc)" == netCDF-4 ]] && ncdump nc4c.nc | tr -d ' \n' | grep -q 'v=4,6,10;'); then
    pass "NetCDF-C writes and reads NetCDF-4 files (ncgen -k nc4, ncdump)"
else
    fail "NetCDF-C cannot write/read NetCDF-4 files; build NetCDF-C with HDF5 (nc-config --has-hdf5 must be yes)"
fi
cat > "${VERIFY_DIR}/nc4.f90" <<'SRC'
program nc4
  use netcdf
  implicit none
  integer :: ncid, dimid, vid, i, fmt
  integer, dimension(1000) :: w, r
  w = (/ (i * 3, i = 1, 1000) /)
  ! NetCDF-4 file with a zlib-compressed variable: needs HDF5 and its deflate filter
  call chk(nf90_create('nc4f.nc', ior(NF90_CLOBBER, NF90_NETCDF4), ncid))
  call chk(nf90_def_dim(ncid, 'n', 1000, dimid))
  call chk(nf90_def_var(ncid, 'v', NF90_INT, (/ dimid /), vid, deflate_level=1))
  call chk(nf90_enddef(ncid))
  call chk(nf90_put_var(ncid, vid, w))
  call chk(nf90_close(ncid))
  call chk(nf90_open('nc4f.nc', NF90_NOWRITE, ncid))
  call chk(nf90_inquire(ncid, formatNum=fmt))
  if (fmt /= NF90_FORMAT_NETCDF4) call exit(11)
  call chk(nf90_get_var(ncid, vid, r))
  call chk(nf90_close(ncid))
  if (any(r /= w)) call exit(10)
contains
  subroutine chk(s)
    integer, intent(in) :: s
    if (s /= nf90_noerr) then
      print *, trim(nf90_strerror(s))
      call exit(1)
    end if
  end subroutine chk
end program nc4
SRC
if (cd "${VERIFY_DIR}" && gfortran $(nf-config --fflags) nc4.f90 -o nc4 $(nf-config --flibs) && ./nc4); then
    pass "NetCDF-Fortran writes and reads a compressed NetCDF-4 variable (1000 values match)"
else
    fail "NetCDF-Fortran NetCDF-4 write/read check (needs NetCDF-C and NetCDF-Fortran built with HDF5)"
fi

echo "=== PROGRAMS ==="
declare -a programs=()
add_program() {
    local label=$1 path=$2
    if [[ -x "${path}" ]]; then
        pass "${label}: ${path}"
        programs+=("$(readlink -f "${path}")")
    else
        fail "${label} missing: ${path}"
    fi
}
add_program "WRF wrf.exe (MPI)" "${WRF_DIR}/main/wrf.exe"
add_program "WRF real.exe (MPI)" "${WRF_DIR}/main/real.exe"
if [[ -n "${WPS_VERSION}" ]]; then
    add_program "WPS geogrid.exe (MPI)" "${WPS_DIR}/geogrid.exe"
    add_program "WPS metgrid.exe (MPI)" "${WPS_DIR}/metgrid.exe"
    add_program "WPS ungrib.exe (serial)" "${WPS_DIR}/ungrib.exe"
else
    fail "WPS is not installed under ${WRF_DIR}"
fi
if [[ -n "${WRFDA_VERSION}" ]]; then
    add_program "WRFDA da_wrfvar.exe (MPI)" "${WRFDA_DIR}/var/build/da_wrfvar.exe"
    add_program "WRFDA da_update_bc.exe" "${WRFDA_DIR}/var/build/da_update_bc.exe"
    add_program "WRFDA obsproc.exe (serial)" "${WRFDA_DIR}/var/obsproc/obsproc.exe"
else
    nv "WRFDA is not installed"
fi
if [[ -n "${OBSGRID_VERSION}" ]]; then
    add_program "OBSGRID obsgrid.exe (serial)" "${OBSGRID_DIR}/obsgrid.exe"
else
    nv "OBSGRID is not installed"
fi

echo "=== SHARED LIBRARIES ==="
declare -A root_only_checked=()
# 0 when the path, its target and all their parent directories belong to root and are not
# group/world writable; a world-writable directory (not file) with the sticky bit is accepted,
# since nobody but root can rename or replace root's entries in it
root_only_path() {
    local p d uid mode target
    target=$(readlink -f -- "$1") || return 1
    for p in "$1" "${target}"; do
        d=${p}
        while :; do
            if [[ -z "${root_only_checked[${d}]+x}" ]]; then
                read -r uid mode < <(stat -c '%u %A' -- "${d}" 2>/dev/null) || return 1
                # a symlink's own mode is always lrwxrwxrwx; only its owner matters
                if [[ "${uid}" != 0 ]] || { [[ "${mode:0:1}" != l ]] && ! [[ "${mode:0:1}" == d && "${mode:9:1}" == t ]] &&
                                             [[ "${mode:5:1}" == w || "${mode:8:1}" == w ]]; }; then
                    return 1
                fi
                root_only_checked[${d}]=1
            fi
            [[ "${d}" == / ]] && break
            d=$(dirname -- "${d}")
        done
    done
}
allowed_lib() {
    case "$1" in
        "${PREFIX}"/*|/lib64/*|/usr/lib64/*|/lib/*|/usr/lib/*|/opt/amazon/efa/*) return 0 ;;
        *) return 1 ;;
    esac
}
declare -A system_libs=()
for exe in "${programs[@]}"; do
    out=$(ldd "${exe}" 2>&1 || true)
    name=${exe#"${STACK}"/}
    if grep -q 'not found' <<< "${out}"; then
        fail "${name}: missing libraries: $(grep 'not found' <<< "${out}" | awk '{print $1}' | tr '\n' ' ')"
        continue
    fi
    bad=$(awk '/=> \// {print $3}' <<< "${out}" | while read -r lib; do allowed_lib "${lib}" || echo "${lib}"; done)
    forbidden=$(grep -E '/home/|/opt/amazon/openmpi|/tmp/' <<< "${out}" || true)
    # A library found through an empty or relative LD_LIBRARY_PATH entry (the current
    # directory) is printed without "=> /path"; every dependency must resolve to an absolute path.
    unattributed=$(awk '/not a dynamic executable|statically linked/ {next} $1 !~ /^linux-vdso/ && $1 !~ /^\// && !/=> \// {print $1}' <<< "${out}" | tr '\n' ' ')
    # and nobody but root may be able to replace them: check the path as printed (a symlink),
    # the file it resolves to and every directory above both; a path that cannot be checked counts
    writable=$(awk '/=> \// {print $3} $1 ~ /^\// {print $1}' <<< "${out}" | sort -u | while read -r lib; do
        root_only_path "${lib}" || echo "${lib}"
    done | tr '\n' ' ')
    if [[ -n "${bad}${forbidden}${unattributed}${writable}" ]]; then
        fail "${name}: libraries outside PREFIX and the OS image: ${bad} ${forbidden}${unattributed:+ not resolved to an absolute path: ${unattributed}}${writable:+ writable by non-root users: ${writable}}"
    else
        pass "${name}: all libraries from PREFIX, the OS image or /opt/amazon/efa"
    fi
    while read -r lib; do
        case "${lib}" in /lib64/*|/usr/lib64/*|/lib/*|/usr/lib/*) system_libs["${lib}"]=1 ;; esac
    done < <(awk '/=> \// {print $3}' <<< "${out}")
done

echo "=== RPATH / RUNPATH ==="
# ldd shows where libraries resolve today; an RPATH entry outside PREFIX is a latent
# dependency that wins as soon as that directory exists on some node.
rpath_bad=0
mapfile -t stack_libs < <(find "${STACK}/lib" "${STACK}/lib64" -maxdepth 1 -name '*.so*' -type f 2>/dev/null)
for f in "${programs[@]}" "${stack_libs[@]}"; do
    while IFS= read -r entry; do
        [[ -z "${entry}" ]] && continue
        case "${entry}" in
            "${PREFIX}"/*|/opt/amazon/efa/*|'$ORIGIN'*) ;;
            *) echo "  ${f}: ${entry}"; rpath_bad=1 ;;
        esac
    done < <(readelf -d "${f}" 2>/dev/null | sed -nE 's/.*\((RPATH|RUNPATH)\).*\[(.*)\]/\2/p' | tr ':' '\n')
done
(( rpath_bad )) && fail "RPATH/RUNPATH entries outside PREFIX (listed above)" || pass "every RPATH/RUNPATH entry of the programs and stack libraries is under PREFIX or /opt/amazon/efa"

echo "=== OS PACKAGES THE PROGRAMS NEED AT RUN TIME ==="
if [[ ${#system_libs[@]} -gt 0 ]] && command -v rpm >/dev/null 2>&1; then
    pkgs=$(for lib in "${!system_libs[@]}"; do rpm -qf --qf '%{NAME}\n' "${lib}" 2>/dev/null; done | sort -u | tr '\n' ' ')
    info "install these on nodes built from a different image: ${pkgs}"
fi

echo "=== FUNCTIONAL CASES ==="
if [[ -n "${SMOKE_DIR}" ]]; then
    if [[ ! -f "${SMOKE_DIR}/namelist.input" ]] || ! compgen -G "${SMOKE_DIR}/met_em.d01.*" >/dev/null; then
        nv "smoke: ${SMOKE_DIR} needs namelist.input and met_em.d01.*"
    else
        work=$(mktemp -d "${VERIFY_DIR}/smoke.XXXXXX")
        cp -a "${SMOKE_DIR}/." "${work}/"
        for f in "${WRF_DIR}"/run/*; do [[ -e "${work}/$(basename "${f}")" ]] || ln -s "${f}" "${work}/"; done
        for exe in real.exe wrf.exe; do
            rm -f "${work}"/rsl.out.* "${work}"/rsl.error.*
            if (cd "${work}" && OMP_NUM_THREADS=1 mpirun -np 2 "${WRF_DIR}/main/${exe}" > "${exe}.stdout" 2>&1) && grep -q 'SUCCESS COMPLETE' "${work}/rsl.out.0000"; then
                pass "smoke: mpirun -np 2 ${exe} SUCCESS COMPLETE (${work})"
            else
                fail "smoke: ${exe} did not report SUCCESS COMPLETE (see ${work}/rsl.out.0000)"
                break
            fi
        done
    fi
else
    nv "WPS/real/wrf, WRFDA 3D-Var and OBSGRID cases not run (use --smoke <case_dir>, or the WRF run workflow with public data)"
fi

echo "=== SUMMARY ==="
echo "report=${REPORT}"
echo "PASSED=${passes} WARNINGS=${warnings} NOT_VERIFIED=${not_verified} (not counted as failures)"
echo "FAILURES=${failures}"
if (( failures == 0 )); then rm -rf "${VERIFY_DIR}"; else echo "work files kept in ${VERIFY_DIR}"; fi
(( failures == 0 ))
