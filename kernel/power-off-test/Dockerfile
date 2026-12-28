# The tools of test.sh: QEMU for the emulated board, the device tree tools,
# and busybox for arm64, the one program that runs on that board.
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979

ENV DEBIAN_FRONTEND=noninteractive

RUN dpkg --add-architecture arm64 \
	&& apt-get update \
	&& apt-get install -y --no-install-recommends \
		busybox-static:arm64 \
		cpio \
		device-tree-compiler \
		qemu-system-arm \
		xz-utils \
	&& rm -rf /var/lib/apt/lists/*

COPY board.dts init test.sh /t/

ENTRYPOINT ["/bin/bash", "/t/test.sh"]
