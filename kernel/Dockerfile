# Build environment for build-kernel.sh: Ubuntu 22.04 with its GCC 11
# cross compiler for arm64, the toolchain family the pinned configuration
# (config/cm4.config) was generated with. The scripts are not baked in:
# the wrappers mount this directory at /src. The entrypoint strips CRs
# first, because a Windows checkout may hand the script over with CRLF
# line endings, which bash rejects.
FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

# bindeb-pkg checks the build dependencies of the linux-headers package,
# which include libssl-dev for arm64, so arm64 packages come from Ubuntu's
# ports archive and the existing sources are limited to amd64.
RUN sed -i 's/^deb http/deb [arch=amd64] http/' /etc/apt/sources.list \
	&& for suite in jammy jammy-updates jammy-security; do \
		echo "deb [arch=arm64] http://ports.ubuntu.com/ubuntu-ports/ $suite main restricted universe multiverse"; \
	done >/etc/apt/sources.list.d/arm64-ports.list \
	&& dpkg --add-architecture arm64

RUN apt-get update \
	&& apt-get install -y --no-install-recommends \
		bc \
		bison \
		build-essential \
		ca-certificates \
		cpio \
		crossbuild-essential-arm64 \
		debhelper \
		dwarves \
		file \
		flex \
		git \
		kmod \
		libelf-dev \
		libssl-dev \
		libssl-dev:arm64 \
		python3 \
		rsync \
		xz-utils \
	&& rm -rf /var/lib/apt/lists/*

WORKDIR /build

ENTRYPOINT ["/bin/sh", "-c", "tr -d '\\r' < /src/build-kernel.sh > /usr/local/bin/build-kernel.sh && exec bash /usr/local/bin/build-kernel.sh \"$@\"", "build-kernel.sh"]
