# Build environment for build-packages.sh: Kali rolling for arm64, the
# uConsole's architecture, so the packages are built and tried natively
# (under qemu emulation on other hosts). The wrappers build and run this
# image with --platform linux/arm64. The scripts are not baked in: the
# wrappers mount this directory at /src. The entrypoint strips CRs first,
# because a Windows checkout may hand the script over with CRLF line
# endings, which bash rejects. dbus-daemon and xfconf are there to try
# uconsole-defaults with xfconf's own settings service; xfconf-query needs
# libxfconf-0-3, which xfconf only recommends. udev checks its udev rule.
# dh-dkms packages the nexmon Wi-Fi driver, and Kali's own kernel headers
# (Linux 7.3) are there to build that driver once as a check. The compiler
# for the Wi-Fi chip's own processor (gcc-arm-none-eabi), gawk, libgmp-dev,
# qpdf and xxd build the Wi-Fi firmware, python3-unicorn, an emulator of
# such processors, runs a part of it as a check, and Kali's
# firmware-nexmon is there to try the package with it.
FROM kalilinux/kali-rolling@sha256:cfd1eff8ffa42665ba7f0d3aa34669f9d9e76cecddc8b01ab0c1117c8f6c6a30

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
	&& apt-get install -y --no-install-recommends \
		build-essential \
		ca-certificates \
		cmake \
		dbus-daemon \
		debhelper \
		dh-dkms \
		firmware-nexmon \
		gawk \
		gcc-arm-none-eabi \
		git \
		kmod \
		libgmp-dev \
		libxfconf-0-3 \
		linux-headers-arm64 \
		python3 \
		python3-unicorn \
		qpdf \
		udev \
		xfconf \
		xxd \
	&& rm -rf /var/lib/apt/lists/*

WORKDIR /build

ENTRYPOINT ["/bin/sh", "-c", "tr -d '\\r' < /src/build-packages.sh > /usr/local/bin/build-packages.sh && exec bash /usr/local/bin/build-packages.sh \"$@\"", "build-packages.sh"]
