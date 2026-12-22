#!/bin/bash
#
# Build the uConsole CM4 Kali image inside Docker, on Linux or macOS.
# On Windows use build.ps1 or build.cmd instead. See README.md.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(dirname "$HERE")"
REPO_DIR="$(dirname "$SCRIPTS_DIR")"
IMAGE_TAG="uconsole-kali-builder"
BUILD_VOLUME="uconsole-kali-build"
WORKDIR="$SCRIPTS_DIR/kali-build-work"
KERNEL_REPO="$REPO_DIR/apt"
KERNEL_DEBS=""
SUPPORT_DEBS=""
ARGS=()

usage() {
	cat <<EOF
Usage: $0 build [--with-4g] [--kernel-debs DIR [--support-debs DIR]] [--workdir DIR] [other options]

Runs kali-build-cm4.sh in a privileged Docker container. The downloaded
Kali image and the finished image go to the workdir on this machine,
default: $WORKDIR
The working image is built in the workdir with Docker Engine on Linux,
and in the Docker volume $BUILD_VOLUME with Docker Desktop.
The uConsole kernel and the support packages come from their apt
repository, as $KERNEL_REPO describes it, and the image keeps that
repository as an apt source. With --kernel-debs they come from folders on
this machine instead: the kernel packages from that folder, such as
kernel/out, where ../../kernel/build.sh puts them, and the support
packages from --support-debs, by default packages/out, where
../../packages/build.sh puts them.

Options of kali-build-cm4.sh, all passed through:

EOF
	bash "$SCRIPTS_DIR/kali-build-cm4.sh" --help | sed -n '/^  build/,$p'
}

while [ $# -gt 0 ]; do
	case "$1" in
	--workdir | -w)
		if [ $# -lt 2 ]; then
			echo "$1 needs a directory" >&2
			exit 1
		fi
		WORKDIR="$2"
		shift
		;;
	--kernel-debs | -k)
		if [ $# -lt 2 ]; then
			echo "$1 needs a directory" >&2
			exit 1
		fi
		KERNEL_DEBS="$2"
		shift
		;;
	--support-debs | -p)
		if [ $# -lt 2 ]; then
			echo "$1 needs a directory" >&2
			exit 1
		fi
		SUPPORT_DEBS="$2"
		shift
		;;
	--build-dir | -b)
		echo "$1 is chosen by this wrapper: a Docker volume with Docker Desktop, the workdir otherwise." >&2
		exit 1
		;;
	--help | -h)
		usage
		exit 0
		;;
	*) ARGS+=("$1") ;;
	esac
	shift
done

if [ ${#ARGS[@]} -eq 0 ]; then
	usage
	exit 1
fi

if ! command -v docker >/dev/null 2>&1; then
	echo "docker not found. Install Docker Desktop (macOS) or Docker Engine (Linux)." >&2
	exit 1
fi
if ! docker info >/dev/null 2>&1; then
	echo "Docker isn't running, or this user can't reach it ('docker info' failed)." >&2
	exit 1
fi

mkdir -p "$WORKDIR"
WORKDIR="$(cd "$WORKDIR" && pwd)"
if [ -n "$SUPPORT_DEBS" ] && [ -z "$KERNEL_DEBS" ]; then
	echo "--support-debs goes with --kernel-debs; otherwise the support packages come from the apt repository." >&2
	exit 1
fi
if [ -n "$KERNEL_DEBS" ]; then
	if [ ! -d "$KERNEL_DEBS" ]; then
		echo "Kernel package folder not found: $KERNEL_DEBS. Build the kernel first (kernel/build.sh)." >&2
		exit 1
	fi
	SUPPORT_DEBS="${SUPPORT_DEBS:-$REPO_DIR/packages/out}"
	if [ ! -d "$SUPPORT_DEBS" ]; then
		echo "Support package folder not found: $SUPPORT_DEBS. Build the support packages first (packages/build.sh)." >&2
		exit 1
	fi
	KERNEL_DEBS="$(cd "$KERNEL_DEBS" && pwd)"
	SUPPORT_DEBS="$(cd "$SUPPORT_DEBS" && pwd)"
	KERNEL_ARGS=(-v "$KERNEL_DEBS:/kernel-debs:ro" -v "$SUPPORT_DEBS:/support-debs:ro")
	KERNEL_SCRIPT_ARGS=(--kernel-debs /kernel-debs --support-debs /support-debs)
else
	KERNEL_ARGS=(-v "$KERNEL_REPO:/apt:ro")
	KERNEL_SCRIPT_ARGS=(--kernel-repo /apt)
fi

echo "== Building the $IMAGE_TAG container image =="
docker build -t "$IMAGE_TAG" "$HERE"

# The container has no git checkout, so the commit for the image's .info
# file is read here. "-dirty" marks uncommitted changes to tracked files.
BUILD_COMMIT=""
if command -v git >/dev/null 2>&1 && git -C "$SCRIPTS_DIR" rev-parse HEAD >/dev/null 2>&1; then
	BUILD_COMMIT="$(git -C "$SCRIPTS_DIR" rev-parse HEAD)"
	if [ -n "$(git -C "$SCRIPTS_DIR" status --porcelain --untracked-files=no)" ]; then
		BUILD_COMMIT="$BUILD_COMMIT-dirty"
	fi
fi

TTY_ARGS=()
if [ -t 0 ] && [ -t 1 ]; then
	TTY_ARGS=(-it)
fi
# On Linux the container's root-owned output would land in the user's
# tree as root-owned files; hand them back to the caller instead.
OWNER_ARGS=()
if [ "$(uname -s)" = Linux ]; then
	OWNER_ARGS=(-e "OUTPUT_OWNER=$(id -u):$(id -g)")
fi

# Docker Desktop (macOS, Windows, Linux) runs containers in a VM and shares
# this machine's folders into it. With Docker Desktop on Windows, resize2fs
# on a loop device over a file in such a folder corrupts the filesystem, so
# with Docker Desktop the working image is built in a Docker volume, a Linux
# filesystem inside the VM, and the script then moves the finished image to
# the workdir. Docker Engine on Linux mounts the workdir's own filesystem.
BUILD_DIR_ARGS=()
SCRIPT_BUILD_DIR_ARGS=()
if [ "$(docker info --format '{{.OperatingSystem}}')" = "Docker Desktop" ]; then
	BUILD_DIR_ARGS=(-v "$BUILD_VOLUME:/build")
	SCRIPT_BUILD_DIR_ARGS=(--build-dir /build)
fi

echo "== Running the build (workdir $WORKDIR is /work in the container) =="
docker run --rm --init --privileged \
	${TTY_ARGS[@]+"${TTY_ARGS[@]}"} \
	${OWNER_ARGS[@]+"${OWNER_ARGS[@]}"} \
	-e "BUILD_COMMIT=$BUILD_COMMIT" \
	-v "$WORKDIR:/work" \
	${BUILD_DIR_ARGS[@]+"${BUILD_DIR_ARGS[@]}"} \
	"${KERNEL_ARGS[@]}" \
	-v "$SCRIPTS_DIR/kali-build-cm4.sh:/src/kali-build-cm4.sh:ro" \
	"$IMAGE_TAG" --workdir /work ${SCRIPT_BUILD_DIR_ARGS[@]+"${SCRIPT_BUILD_DIR_ARGS[@]}"} \
	"${KERNEL_SCRIPT_ARGS[@]}" "${ARGS[@]}"

echo "Output files are in $WORKDIR"
