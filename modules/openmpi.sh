#!/bin/bash
# SPDX-License-Identifier: MIT
# Copyright (C) 2022 by Amazon.com, Inc. or its affiliates.  All Rights Reserved.

OPENMPI_VERSION=${2:-4.1.8}
OPENMPI_SRC="openmpi-${OPENMPI_VERSION}.tar.gz"
DISABLE_COMPILER_ENV=false

install_sys_dependency_for_openmpi()
{
    case ${S_VERSION_ID} in
	7)
	    sudo yum -y update
	    case  "${S_NAME}" in
		"Alibaba Cloud Linux (Aliyun Linux)"|"Oracle Linux Server"|"Red Hat Enterprise Linux Server"|"CentOS Linux")
		    sudo yum -y install libfabric libfabric-devel rdma-core-devel librdmacm-utils libpsm2-devel infinipath-psm-devel libibverbs-utils libnl3 libnl3-devel
		    ;;
		"Amazon Linux")
		    sudo yum -y install libfabric libfabric-devel rdma-core-devel librdmacm-utils libpsm2-devel infinipath-psm-devel libibverbs-utils libnl3 libnl3-devel
		    ;;
	    esac
	    ;;
	8)
	    sudo $(dnf check-release-update 2>&1 | grep "dnf update --releasever" | tail -n1) -y 2> /dev/null
	    sudo dnf -y update
	    sudo dnf -y install libfabric libfabric-devel rdma-core-devel librdmacm-utils libibverbs-utils libnl3 libnl3-devel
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
	    ;;
	*)
	    exit 1
	    ;;
    esac
}

download_openmpi() {
    echo "zzz *** $(date) *** Downloading source code ${OPENMPI_SRC}"
    if [ -f ${OPENMPI_SRC} ]
    then
        return
    else
	curl --retry 3 -JLOk "https://download.open-mpi.org/release/open-mpi/v${OPENMPI_VERSION%.*}/${OPENMPI_SRC}"
	return $?
    fi
}

install_openmpi()
{
    if [ ${HPC_MPI} != "openmpi" ]
    then
	echo "Current MPI is not openmpi, installation stopped" 1>&2
	return 1
    fi
    
    sudo rm -rf "${OPENMPI_SRC%.tar.gz}"
    verify_sources "${OPENMPI_SRC}" || exit 1
    tar xf "${OPENMPI_SRC}"
    cd "${OPENMPI_SRC%.tar.gz}"
    mkdir -p build
    cd build
    # Open MPI is always built with the compiler selected for the stack (CC/CXX/FC come from
    # set_compiler_env), never taken from /opt/amazon/openmpi. libevent, hwloc and PMIx are
    # built in so compute nodes need nothing from the build host's package set.
    OPENMPI_CONFIGURE_OPTS="--prefix=${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI} \
	--enable-orterun-prefix-by-default \
	--enable-wrapper-rpath \
	--with-libevent=internal \
	--with-hwloc=internal \
	--with-pmix=internal"
    if [ -d /opt/amazon/efa ]
    then
	# libfabric from the EFA installer (part of every ParallelCluster AMI). The same build
	# runs on EFA instances and, through the TCP/shared-memory BTLs, on instances without EFA.
	# Open MPI 4.1.8 builds against libfabric 2.x; 4.1.6 and older do not.
	OPENMPI_CONFIGURE_OPTS="${OPENMPI_CONFIGURE_OPTS} --with-ofi=/opt/amazon/efa --without-verbs --without-ucx"
    fi
    ../configure ${OPENMPI_CONFIGURE_OPTS}
    result=$?
    if [ $result -ne 0 ]
    then
        return  $result
    fi
    make && \
	sudo --preserve-env=PATH,LD_LIBRARY_PATH,CC,CXX,F77,FC,AR,RANLIB env make install && \
	cd ../.. && \
	sudo rm -rf "${OPENMPI_SRC%.tar.gz}" || exit 1
    # The wrappers must call the stack compiler, otherwise every MPI application is built
    # with a different compiler than its libraries.
    local wrapper_cc wrapper_fc
    wrapper_cc=$(${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/bin/mpicc --showme:command)
    wrapper_fc=$(${HPC_PREFIX}/${HPC_COMPILER}/${HPC_MPI}/bin/mpifort --showme:command)
    if [ -n "${CC}" ] && [ "$(readlink -f "$(command -v ${wrapper_cc})")" != "$(readlink -f "${CC}")" ]
    then
	echo "ERROR: mpicc calls ${wrapper_cc}, expected the stack compiler ${CC}" 1>&2
	exit 1
    fi
    if [ -n "${FC}" ] && [ "$(readlink -f "$(command -v ${wrapper_fc})")" != "$(readlink -f "${FC}")" ]
    then
	echo "ERROR: mpifort calls ${wrapper_fc}, expected the stack compiler ${FC}" 1>&2
	exit 1
    fi
}

update_openmpi_version()
{
    MODULE_VERSION=${OPENMPI_VERSION}
}
