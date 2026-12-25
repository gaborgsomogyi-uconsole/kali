#!/bin/bash
#
# Build the uConsole's support packages inside Docker, on Linux or macOS.
# On Windows use build.ps1 or build.cmd instead. See README.md.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_TAG="uconsole-packages-builder"
OUT_DIR="$HERE/out"

usage() {
	cat <<EOF
Usage: $0 [--out DIR]

Builds the uConsole's support packages for arm64 in a Docker container:
pinctrl, from the source pinned in pinctrl/source.env, brcmfmac-nexmon-dkms,
from the source pinned in brcmfmac-nexmon-dkms/source.env, and
uconsole-audio, uconsole-check, uconsole-defaults and uconsole-encrypt.
Then it tests uconsole-encrypt's encryption on loop devices, in a
privileged container.
The packages, logs and build info go to the output folder, default:
$OUT_DIR

  --out, -o DIR   Output folder
  --help, -h      Show this help
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	--out | -o)
		if [ $# -lt 2 ]; then
			echo "$1 needs a directory" >&2
			exit 1
		fi
		OUT_DIR="$2"
		shift
		;;
	--help | -h)
		usage
		exit 0
		;;
	*)
		echo "Unknown argument: $1" >&2
		usage
		exit 1
		;;
	esac
	shift
done

if ! command -v docker >/dev/null 2>&1; then
	echo "docker not found. Install Docker Desktop (macOS) or Docker Engine (Linux)." >&2
	exit 1
fi
if ! docker info >/dev/null 2>&1; then
	echo "Docker isn't running, or this user can't reach it ('docker info' failed)." >&2
	exit 1
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

echo "== Building the $IMAGE_TAG container image =="
docker build --platform linux/arm64 -t "$IMAGE_TAG" "$HERE"

# The container has no git checkout, so the commit for the build info is
# read here. "-dirty" marks changed or untracked files under packages/.
BUILD_COMMIT=""
if command -v git >/dev/null 2>&1 && git -C "$HERE" rev-parse HEAD >/dev/null 2>&1; then
	BUILD_COMMIT="$(git -C "$HERE" rev-parse HEAD)"
	if [ -n "$(git -C "$HERE" status --porcelain -- .)" ]; then
		BUILD_COMMIT="$BUILD_COMMIT-dirty"
	fi
fi

TTY_ARGS=()
if [ -t 0 ] && [ -t 1 ]; then
	TTY_ARGS=(-it)
fi
OWNER_ARGS=()
if [ "$(uname -s)" = Linux ]; then
	OWNER_ARGS=(-e "OUTPUT_OWNER=$(id -u):$(id -g)")
fi

echo "== Building the packages (output folder $OUT_DIR is /out in the container) =="
docker run --rm --init --platform linux/arm64 \
	${TTY_ARGS[@]+"${TTY_ARGS[@]}"} \
	${OWNER_ARGS[@]+"${OWNER_ARGS[@]}"} \
	-e "BUILD_COMMIT=$BUILD_COMMIT" \
	-v "$HERE:/src:ro" \
	-v "$OUT_DIR:/out" \
	"$IMAGE_TAG"

# The encryption needs loop devices and device-mapper, which only a
# privileged container has.
TESTER_TAG="uconsole-encrypt-tester"
echo "== Testing uconsole-encrypt's encryption on loop devices, in a privileged container =="
docker build -t "$TESTER_TAG" "$HERE/uconsole-encrypt/tests"
docker run --rm --privileged \
	${OWNER_ARGS[@]+"${OWNER_ARGS[@]}"} \
	-v "$HERE:/src:ro" \
	-v "$OUT_DIR:/out" \
	"$TESTER_TAG"

echo "Packages are in $OUT_DIR"
