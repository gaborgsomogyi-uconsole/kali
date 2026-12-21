# Environment for repo-tool.sh: Kali rolling's apt tools, GnuPG and dpkg.
# Its apt checks repository signatures with sqv, as apt does on the
# uConsole. The scripts are not baked in: the wrappers mount this directory
# at /src. The entrypoint strips CRs first, because a Windows checkout may
# hand the script over with CRLF line endings, which bash rejects.
FROM kalilinux/kali-rolling@sha256:cfd1eff8ffa42665ba7f0d3aa34669f9d9e76cecddc8b01ab0c1117c8f6c6a30

ENV DEBIAN_FRONTEND=noninteractive

# python3 serves the repository to apt in the tests, and runs keygen and
# build there in a terminal of their own. fdisk (sfdisk) and mount
# (losetup) attach a uConsole image for upgrade-test.
RUN apt-get update \
	&& apt-get install -y --no-install-recommends \
		apt-utils \
		ca-certificates \
		fdisk \
		gnupg \
		mount \
		python3 \
		xz-utils \
	&& rm -rf /var/lib/apt/lists/*

WORKDIR /tmp
ENTRYPOINT ["/bin/sh", "-c", "tr -d '\\r' < /src/repo-tool.sh > /usr/local/bin/repo-tool.sh && exec bash /usr/local/bin/repo-tool.sh \"$@\"", "repo-tool.sh"]
