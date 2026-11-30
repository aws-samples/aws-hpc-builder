## AWS HPC Builder - HPC Application Builder for Cloud

[![License](https://img.shields.io/badge/License-MIT--0-blue)](https://opensource.org/licenses/MIT-0)

AWS HPC Builder is a universal HPC application(which is called module for the builder) build and management system that make it easy for you to compile and deploy HPC applications on Amazon Linux 2 and Amazon Linux 2022, which support all major platforms that are Intel/AMD/Graviton. This tool compiles HPC applications(WRF, VASP etc.) and their dependencies with vendor compilers or GNU compilers. It standardizes and modularizes the build procedure across all supported platforms. 

## Quick Start

**IMPORTANT**: run the tool as a regular user with **sudo** rights (for example `ec2-user`), not as root. It uses sudo to install into the prefix; the Arm Compiler for Linux installer must run as a regular user, because as root it registers RPM packages and a later install into another prefix removes the first one.

AWS HPC Builder can be used through a command line interface with options and parameters; run it as a regular user with sudo rights. Run ./hpc_build.sh -h to see all available options and parameters.

List all available modules

```
$ ./hpc_build.sh -l
aocl
compiler
hdf5
mpich
netcdf-c
netcdf-fortran
openmpi
osu
pnetcdf
scalapack
vasp
wps
```

List installed modules

```
$ ./hpc_build.sh -p /data -L
icc-openmpi-compiler-2022.2.0.262
icx-openmpi-compiler-2022.2.0.262
icc-mpich-compiler-2022.2.0.262
icx-mpich-compiler-2022.2.0.262
icc-intelmpi-compiler-2022.2.0.262
icx-intelmpi-compiler-2022.2.0.262
icc-openmpi-openmpi-4.1.4
icc-openmpi-osu-6.1
```

Build application and its dependencies with vendor's compilers(ARM's gcc/g++/gfortran on aarch64, AMD's AOCC(clang/flang/ on amd64, Intel's OneAPI(icc/ipsc/ifort), i.e build WRF version 4.2.2.

```
$ ./hpc_build.sh -p /data -m wrf -M 4.2.2
```

Build application and its dependencies with GNU/gcc/g++/gfortran compilers

```
$ ./hpc_build.sh -p /data -c gcc -m wrf -M 4.2.2
```
Build application and its dependencies with Intel compilers and Intel MPI, i.e build VASP 6.3.0 on AMD machine with Intel compilers and Intel MPI

```
$ ./hpc_build.sh -p /fsx -m vasp -M 6.3.0 -i intelmpi
```

More options see:

```
$ ./hpc_build.sh -h
Usage: hpc_build.sh [-p PREFIX] [-c COMPILER] [-m MODULE] [-i MPI] [-M MOD_VERSION] [-l] [-L]
Description:
  -p PREFIX
     specify installation prefix(default /fsx)
  -c COMPILER
     specify HPC compilers(icc|icx|amdclang|armgcc|armclang|gcc|clang, default vendor's)
  -i MPI
     specify mpi(supported MPIs: openmpi|intelmpi|mpich, default=openmpi)
  -m MODULE
     specify module(default compiler)
  -M MODULE_VERSION
     specify module version
  -l
     list all available modules
  -L
     List installed modules
  -h
     display this page
```


## Amazon Linux 2023 on AWS Graviton with FSx for Lustre
This is the tested path for AWS ParallelCluster: the official AL2023 arm64 AMI, Graviton
instances, and one FSx for Lustre 2.15 file system mounted at `/fsx` on every node. Compilers,
MPI, libraries and applications are built once into `/fsx` and used from every node; nodes
only need the FSx mount and `source /fsx/scripts/env.sh 0 0`. Amazon Linux 2 reached end of
life on 2026-06-30 and is no longer tested.

Tested combination: Arm Compiler for Linux 24.04 (Arm GNU 13.2, `armgcc`) with Open MPI 4.1.8,
WRF/WPS/WRFDA 4.6.0 and OBSGRID.
```
$ ./hpc_build.sh -p /fsx -m wrf -M 4.6.0
$ ./hpc_build.sh -p /fsx -m wps -M 4.6.0
$ ./hpc_build.sh -p /fsx -m wrfda -M 4.6.0
$ ./hpc_build.sh -p /fsx -m obsgrid
$ /fsx/scripts/wrf_verify.sh          # on a compute node: libraries, MPI, NetCDF, CPU target
```
Behaviour on this path:
- A PREFIX under `/fsx` must be an FSx for Lustre mount. Libraries record absolute paths when
  they are built, so a stack built on a local `/fsx` directory cannot be copied to FSx later.
  `HPC_ALLOW_LOCAL_PREFIX=1` overrides the check.
- Modules no longer run `dnf update` or release upgrades, which can move a ParallelCluster
  node's kernel away from its Lustre client and EFA driver. `HPC_SYSTEM_UPDATE=1` restores it.
- Open MPI is built with the selected compiler and with libfabric from `/opt/amazon/efa`, so
  the same build runs on EFA instances (c8g.24xlarge, c8g.48xlarge) and on instances without
  EFA (c8g.16xlarge) over TCP and shared memory.
- `-mcpu=native` tunes for the build host. When compute nodes differ from the build host, set
  `HPC_CPU_TARGET` to the oldest generation the binaries must run on (`neoverse-v1` for
  Graviton3, `neoverse-v2` for Graviton4); `wrf_verify.sh` checks it on each node.
- WRF and WRFDA 4.4+ use the release archive, which includes Noah-MP, and compile in parallel.
  WPS links against the WRF built in the same stack.
- NetCDF-C is built with the stack's HDF5, so NetCDF-4 files (for example NCAR's benchmark
  inputs or ERA5 downloads) can be read.

### WRF optimisation profiles (aarch64, armgcc/gcc)
`HPC_OPT_PROFILE` selects the WRF and WRFDA build. Measured with WRF 4.6.0 on the NCAR CONUS
12 km benchmark (12 h, 64 MPI ranks, c8g.16xlarge), time per step relative to WRF's default
`-O2` build:

| Profile | Build | Speed | Notes |
|--|--|--|--|
| `ieee` (default) | dmpar, `-O3 -mcpu=$HPC_CPU_TARGET -funroll-loops` | +5.4% | IEEE floating point; runs with the usual 8-10 MB stack limit |
| `fast` | dm+sm, `-Ofast` with ArmPL libamath | +9.1% | finite-math assumptions; jobs need `ulimit -s unlimited` |

`-Ofast` places large temporary arrays on the stack, and wrf.exe crashed under a 10 MB stack
limit; `-fno-stack-arrays` avoids the crash but made the build 2.9% slower than `ieee`. In both
profiles the 12 h fields differ from the `-O2` build by about as much as a GCC 11.5 `-O2` build
does (for example T2 RMSE 0.5% of its spread).

### Source cache for regions with slow downloads
In AWS China regions GitHub and the Arm download site are slow (about 20-60 KB/s). Prepare
the archives pinned in `modules/sources.lock` where downloads are fast, then build from S3:
```
$ S3_URI=s3://my-bucket/hpc-src AWS_PROFILE=<profile> AWS_REGION=cn-northwest-1 \
    scripts/fetch_sources.sh --with-compiler --upload
$ HPC_SRC_S3=s3://my-bucket/hpc-src ./hpc_build.sh -p /fsx -m wrf -M 4.6.0
```
`HPC_SRC_CACHE=<dir>` uses a local or FSx directory instead. The modules of the WRF stack
(compiler, openmpi, zlib, hdf5, pnetcdf, netcdf-c, netcdf-fortran, jasper, wrf, wrfda, wps,
obsgrid) check their archive against its SHA256 in `modules/sources.lock` before extracting it,
whether downloaded or taken from the cache. An archive that is not listed there, for example
after choosing another version, stops the build; add its checksum to `modules/sources.lock`, or
list its file name in `HPC_UNPINNED_SOURCES` to build it unchecked. Noah-MP is checked out at the commit
each WRF release pins.

## Security

See [CONTRIBUTING](CONTRIBUTING.md#security-issue-notifications) for more information.

## Changes

New features released regularly, which you can read about in the [Change Log](CHANGELOG.md)

## License

This library is licensed under the MIT-0 License. See the LICENSE file.

