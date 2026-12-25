#!/bin/bash
#
# The uConsole apt repository's tool inside Docker, on Linux or macOS: makes
# the signing key, builds and signs the repository, and tests it. On
# Windows use repo.ps1 or repo.cmd instead. See README.md.
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$HERE")"
IMAGE_TAG="uconsole-apt-tool"
BUILD_VOLUME="uconsole-kali-build"
OUT_DIR="$HERE/out"
PACKAGES_DIR="$REPO_DIR/kernel/out"
SUPPORT_DIR="$REPO_DIR/packages/out"
KEY_DIR="$HOME/.uconsole-apt-key"
PUBLIC_KEY="$HERE/keyring/signing-key.asc"
PREVIOUS_DIR=""
SITE_DIR=""
IMAGE_FILE=""
PUBLISHED=0

usage() {
	cat <<EOF
Usage: $0 keygen [--key-dir DIR] [--out DIR]
       $0 build [--packages DIR] [--support-packages DIR] [--previous DIR] [--key-dir DIR] [--out DIR]
       $0 test [--packages DIR] [--support-packages DIR] [--site DIR [--previous DIR]] [--out DIR]
       $0 upgrade-test --image FILE [--site DIR] [--published] [--out DIR]

  keygen        Makes the repository's signing key in the key folder and
                puts its public key into keyring/signing-key.asc. Asks for
                a passphrase. Run it once.
  build         Assembles the repository from the kernel packages and the
                support packages into <out>/site and signs it. Asks for
                the key's passphrase.
  test          Runs keygen and build with a throwaway key and checks the
                result, with apt among others; the repository it makes goes
                to <out>/test-site. With --site, checks a built repository
                against keyring/signing-key.asc, and with --previous also
                against the published repository that build kept kernels
                of.
  upgrade-test  Upgrades the kernel of a uConsole image from a repository,
                by default <out>/test-site, the way a uConsole does it, and
                installs the support packages. With
                --published, from the published repository, of which
                --site names the copy.

  --packages DIR  Kernel packages, default: $PACKAGES_DIR
  --support-packages DIR
                  Support packages, default: $SUPPORT_DIR
  --key-dir DIR   Signing key folder, default: $KEY_DIR
  --previous DIR  The published repository, whose kernels are kept
  --site DIR      A built repository
  --image FILE    A uConsole image (.img), as the image build makes it
  --out DIR       Output folder, default: $OUT_DIR
  --help, -h      Show this help
EOF
}

folder() { # <path> <what>: the absolute path of an existing folder
	[ -d "$1" ] || {
		echo "$2 not found: $1" >&2
		exit 1
	}
	(cd "$1" && pwd)
}

if [ $# -lt 1 ]; then
	usage
	exit 1
fi
COMMAND="$1"
shift
case "$COMMAND" in
keygen | build | test | upgrade-test) ;;
--help | -h)
	usage
	exit 0
	;;
*)
	echo "Unknown command: $COMMAND" >&2
	usage
	exit 1
	;;
esac
while [ $# -gt 0 ]; do
	case "$1" in
	--packages | --support-packages | --key-dir | --previous | --site | --image | --out)
		if [ $# -lt 2 ]; then
			echo "$1 needs a value" >&2
			exit 1
		fi
		case "$1" in
		--packages) PACKAGES_DIR="$2" ;;
		--support-packages) SUPPORT_DIR="$2" ;;
		--key-dir) KEY_DIR="$2" ;;
		--previous) PREVIOUS_DIR="$2" ;;
		--site) SITE_DIR="$2" ;;
		--image) IMAGE_FILE="$2" ;;
		--out) OUT_DIR="$2" ;;
		esac
		shift
		;;
	--published) PUBLISHED=1 ;;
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

# keygen and build ask for the key's passphrase in a terminal.
INTERACTIVE=0
if [ -t 0 ] && [ -t 1 ]; then
	INTERACTIVE=1
fi
if { [ "$COMMAND" = keygen ] || [ "$COMMAND" = build ]; } && [ "$INTERACTIVE" = 0 ]; then
	echo "$COMMAND asks for the key's passphrase: run it in a terminal." >&2
	exit 1
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

echo "== Building the $IMAGE_TAG container image =="
docker build -t "$IMAGE_TAG" "$HERE"

RUN_ARGS=(--rm --init)
if [ "$INTERACTIVE" = 1 ]; then
	RUN_ARGS+=(-it)
fi
if [ "$(uname -s)" = Linux ]; then
	RUN_ARGS+=(-e "OUTPUT_OWNER=$(id -u):$(id -g)")
fi
RUN_ARGS+=(-v "$HERE:/src:ro" -v "$OUT_DIR:/out")
TOOL_ARGS=("$COMMAND")
case "$COMMAND" in
keygen)
	if [ -e "$PUBLIC_KEY" ]; then
		echo "$PUBLIC_KEY exists already: the repository has its key." >&2
		exit 1
	fi
	mkdir -p "$KEY_DIR"
	chmod 700 "$KEY_DIR"
	KEY_DIR="$(cd "$KEY_DIR" && pwd)"
	RUN_ARGS+=(-v "$KEY_DIR:/key")
	;;
build)
	KEY_DIR="$(folder "$KEY_DIR" "Key folder")"
	PACKAGES_DIR="$(folder "$PACKAGES_DIR" "Kernel package folder")"
	SUPPORT_DIR="$(folder "$SUPPORT_DIR" "Support package folder")"
	RUN_ARGS+=(-v "$KEY_DIR:/key:ro" -v "$PACKAGES_DIR:/packages:ro" -v "$SUPPORT_DIR:/support-packages:ro")
	if [ -n "$PREVIOUS_DIR" ]; then
		PREVIOUS_DIR="$(folder "$PREVIOUS_DIR" "Published repository folder")"
		RUN_ARGS+=(-v "$PREVIOUS_DIR:/previous:ro")
	fi
	;;
test)
	PACKAGES_DIR="$(folder "$PACKAGES_DIR" "Kernel package folder")"
	SUPPORT_DIR="$(folder "$SUPPORT_DIR" "Support package folder")"
	RUN_ARGS+=(-v "$PACKAGES_DIR:/packages:ro" -v "$SUPPORT_DIR:/support-packages:ro")
	if [ -n "$SITE_DIR" ]; then
		SITE_DIR="$(folder "$SITE_DIR" "Repository folder")"
		RUN_ARGS+=(-v "$SITE_DIR:/site:ro")
		TOOL_ARGS+=(--site)
		if [ -n "$PREVIOUS_DIR" ]; then
			PREVIOUS_DIR="$(folder "$PREVIOUS_DIR" "Published repository folder")"
			RUN_ARGS+=(-v "$PREVIOUS_DIR:/previous:ro")
		fi
	elif [ -n "$PREVIOUS_DIR" ]; then
		echo "test takes --previous only with --site." >&2
		exit 1
	fi
	;;
upgrade-test)
	if [ -z "$IMAGE_FILE" ] || [ ! -f "$IMAGE_FILE" ]; then
		echo "upgrade-test needs --image FILE, a uConsole image." >&2
		exit 1
	fi
	IMAGE_DIR="$(cd "$(dirname "$IMAGE_FILE")" && pwd)"
	SITE_DIR="$(folder "${SITE_DIR:-$OUT_DIR/test-site}" "Repository folder")"
	# The image is attached through loop devices, and the changes go into
	# an overlay in the Docker volume of the image build.
	RUN_ARGS+=(--privileged
		-v "$IMAGE_DIR:/w:ro"
		-v "$SITE_DIR:/site:ro"
		-v "$REPO_DIR/image/kali-build-cm4.sh:/s/kali-build-cm4.sh:ro"
		-v "$BUILD_VOLUME:/build")
	TOOL_ARGS+=("/w/$(basename "$IMAGE_FILE")")
	if [ "$PUBLISHED" = 1 ]; then
		TOOL_ARGS+=(--published)
	fi
	;;
esac

echo "== $COMMAND =="
rc=0
docker run "${RUN_ARGS[@]}" "$IMAGE_TAG" "${TOOL_ARGS[@]}" || rc=$?
if [ "$COMMAND" = keygen ] && [ "$rc" = 0 ]; then
	mkdir -p "$(dirname "$PUBLIC_KEY")"
	cp "$OUT_DIR/signing-key.asc" "$PUBLIC_KEY"
	echo "The public key is in $PUBLIC_KEY; the key folder is $KEY_DIR"
fi
exit "$rc"
