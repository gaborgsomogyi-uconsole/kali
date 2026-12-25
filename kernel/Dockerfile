# Build environment for build-kernel.sh: Kali rolling with its GCC cross
# compiler for arm64. DKMS on the uConsole builds modules with Kali's gcc,
# so the kernel and its modules come from the same GCC major version. The
# scripts are not baked in: the wrappers mount this directory at /src. The
# entrypoint strips CRs first, because a Windows checkout may hand the
# script over with CRLF line endings, which bash rejects.
FROM kalilinux/kali-rolling@sha256:cfd1eff8ffa42665ba7f0d3aa34669f9d9e76cecddc8b01ab0c1117c8f6c6a30

ENV DEBIAN_FRONTEND=noninteractive

# bindeb-pkg checks the build dependencies of the linux-headers package,
# which include libssl-dev for arm64 and, from Linux 7.3, libdw-dev; Kali's
# archive has both architectures. device-tree-compiler and libfdt-dev are for
# check-overlays.sh, which builds dtmerge and reads the trees it merges.
RUN dpkg --add-architecture arm64 \
	&& apt-get update \
	&& apt-get install -y --no-install-recommends \
		bc \
		bison \
		build-essential \
		ca-certificates \
		cpio \
		crossbuild-essential-arm64 \
		debhelper \
		device-tree-compiler \
		dwarves \
		file \
		flex \
		git \
		kmod \
		libdw-dev \
		libelf-dev \
		libfdt-dev \
		libssl-dev \
		libssl-dev:arm64 \
		python3 \
		rsync \
		xz-utils \
	&& rm -rf /var/lib/apt/lists/*

WORKDIR /build

ENTRYPOINT ["/bin/sh", "-c", "tr -d '\\r' < /src/build-kernel.sh > /usr/local/bin/build-kernel.sh && exec bash /usr/local/bin/build-kernel.sh \"$@\"", "build-kernel.sh"]
