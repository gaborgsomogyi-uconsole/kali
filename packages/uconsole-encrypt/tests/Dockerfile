# The container that runs conversion-test.sh: Kali rolling on the host's
# own platform, as the encryption happens in the kernel, with device-mapper
# on loop devices, and cryptsetup, e2fsprogs and the other tools are
# Kali's, as on the uConsole. faketime sets the clock to 1970 for the
# script, and busybox's sh runs it, as in the uConsole's initramfs. gcc
# and cryptsetup's headers build the test's stand-in for cryptsetup's
# plugin of a security key. The wrappers run it with --privileged, for the
# loop devices and device-mapper, with the packages folder at /src and the
# output folder at /out, where the test's log goes.
FROM kalilinux/kali-rolling@sha256:cfd1eff8ffa42665ba7f0d3aa34669f9d9e76cecddc8b01ab0c1117c8f6c6a30

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
	&& apt-get install -y --no-install-recommends \
		busybox \
		cryptsetup-bin \
		e2fsprogs \
		faketime \
		fdisk \
		gcc \
		libc6-dev \
		libcryptsetup-dev \
		procps \
		util-linux \
	&& rm -rf /var/lib/apt/lists/*

# OUTPUT_OWNER (uid:gid) hands the log to the calling user on Linux hosts.
ENTRYPOINT ["/bin/bash", "-c", "set -o pipefail; log=/out/uconsole-encrypt-conversion-test.log; bash /src/uconsole-encrypt/tests/conversion-test.sh /src/uconsole-encrypt/initramfs/local-top 2>&1 | tee \"$log\"; rc=$?; if [ -n \"${OUTPUT_OWNER:-}\" ]; then chown \"$OUTPUT_OWNER\" \"$log\"; fi; exit $rc"]
