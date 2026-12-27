#!/bin/bash
#
# Build a Kali Linux image for the uConsole CM4 from the official Kali
# Linux Raspberry Pi arm64 image: replace Kali's Raspberry Pi kernels with
# the uConsole kernel packages built in ../kernel, install the uConsole's
# support packages built in ../packages, add the uConsole hardware
# overlays to config.txt, then check that raspi-firmware put that kernel,
# its device trees and overlays into /boot/firmware.
#
# Runs directly on a Linux host as root, or on any Docker host through the
# wrappers in kali-build-docker/ (see kali-build-docker/README.md).
#
set -euo pipefail

# Default workdir lives inside the repo (next to this script) rather than
# /tmp, since /tmp is commonly a small RAM-backed tmpfs and these images
# are multi-GB. It's gitignored so the downloaded/built artifacts never
# get committed.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

IMG_URL="https://kali.download/arm-images/kali-2026.4/kali-linux-2026.4-raspberry-pi-arm64.img.xz"
IMG_SHA256="39cd3d676219df499048758f7479ddec3879855788c41c3e3c4f86a9e1671829"
# The 4G extension's enable/disable script and service, as ClockworkPi
# publishes it. Pinned by checksum.
FOURG_DEB_URL="https://raw.githubusercontent.com/clockworkpi/apt/main/bookworm/pool/main/u/uconsole-4g-util-cm4/uconsole-4g-util-cm4_0.2_arm64.deb"
FOURG_DEB_SHA256="fbcdef403bdd45fb19a7c9801f1a32bbb7827940a031fc4fba4ed6bbd577c385"
WORKDIR="$SCRIPT_DIR/kali-build-work"
BUILD_DIR=""
KERNEL_DEBS=""
KERNEL_REPO=""
SUPPORT_DEBS=""
WITH_4G=0
FORCE=0
EXTRA_SIZE_GB=8
COMMAND=""

usage() {
	cat <<EOF
Usage: $0 build (--kernel-repo|-r DIR | --kernel-debs|-k DIR --support-debs|-p DIR) [--with-4g|-4] [--force|-f] [--workdir|-w DIR] [--build-dir|-b DIR] [--image-url|-u URL] [--extra-size|-s GB]

  build             Required command. This is currently the only supported
                    command.
  --kernel-repo, -r DIR
                    Install the uConsole kernel and the support packages
                    from their apt repository, described by DIR, the ../apt
                    folder: repo.env names the repository and the
                    packages, and keyring/signing-key.asc is the key that
                    the repository's keyring package has to carry. The
                    image keeps the repository as an apt source, so apt
                    upgrades the kernel from it.
  --kernel-debs, -k DIR
                    Instead, install the uConsole kernel packages in DIR:
                    one linux-image-<release> of the rpi-v8 flavour, its
                    linux-headers package and the two meta packages, as
                    ../kernel builds them. The image gets no apt source
                    for them.
  --support-debs, -p DIR
                    With --kernel-debs: install the support packages in
                    DIR, every package once, as ../packages builds them.
  --with-4g, -4     Install pppoe + uconsole-4g-util-cm4 and blacklist
                    qmi_wwan/cdc_wdm for the uConsole 4G extension.
  --force, -f       Re-download the Kali image even if a (possibly
                    corrupt/partial) copy already exists in the workdir.
  --workdir, -w DIR   Working directory (default: $WORKDIR)
  --build-dir, -b DIR Where the working image is built and mounted
                    (default: the workdir). The finished .img and .img.bz2
                    are then moved to the workdir. Give a Linux filesystem
                    such as ext4: the Docker Desktop wrappers point it at a
                    Docker volume, because with Docker Desktop on Windows,
                    resize2fs on a loop device over a file in a folder
                    shared from the host corrupts the filesystem.
  --image-url, -u URL Kali RPi arm64 image URL (default: $IMG_URL)
  --extra-size, -s GB Grow the image's root partition by this many GiB before
                    chrooting (default: $EXTRA_SIZE_GB). Kali's RPi image
                    ships with its root partition sized tight to the base
                    install (meant to auto-expand on first real boot from
                    an SD card), so there's normally no room to install
                    anything else without growing it first.
  --help, -h          Show this help

Disk use: the workdir keeps the downloaded .img.xz (kept for later runs)
and gets the finished .img and .img.bz2. The working image (the
uncompressed Kali image plus the extra size) is built in the build
directory. Both are checked for free space before the build starts.
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	--with-4g | -4) WITH_4G=1 ;;
	--force | -f) FORCE=1 ;;
	--kernel-debs | -k)
		KERNEL_DEBS="$2"
		shift
		;;
	--kernel-repo | -r)
		KERNEL_REPO="$2"
		shift
		;;
	--support-debs | -p)
		SUPPORT_DEBS="$2"
		shift
		;;
	--workdir | -w)
		WORKDIR="$2"
		shift
		;;
	--build-dir | -b)
		BUILD_DIR="$2"
		shift
		;;
	--image-url | -u)
		IMG_URL="$2"
		IMG_SHA256=""
		shift
		;;
	--extra-size | -s)
		EXTRA_SIZE_GB="$2"
		shift
		;;
	--help | -h)
		usage
		exit 0
		;;
	-*)
		echo "Unknown argument: $1" >&2
		usage
		exit 1
		;;
	build)
		COMMAND="build"
		;;
	*)
		echo "Unknown command: $1" >&2
		usage
		exit 1
		;;
	esac
	shift
done

if [ -z "$COMMAND" ]; then
	usage
	exit 1
fi

if ! [[ "$EXTRA_SIZE_GB" =~ ^[0-9]+$ ]]; then
	echo "--extra-size must be a whole number of GiB, got: $EXTRA_SIZE_GB" >&2
	exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
	echo "Must be run as root" >&2
	exit 1
fi

MISSING=()
for cmd in curl sha256sum xz dd truncate df sfdisk losetup mknod mount umount \
	chroot e2fsck resize2fs tune2fs python3 pbzip2 dpkg-deb cmp md5sum; do
	command -v "$cmd" >/dev/null 2>&1 || MISSING+=("$cmd")
done
if [ ${#MISSING[@]} -gt 0 ]; then
	echo "Missing required commands: ${MISSING[*]}" >&2
	exit 1
fi

if [ -n "$KERNEL_REPO" ] && [ -n "$KERNEL_DEBS" ]; then
	echo "Give either --kernel-repo or --kernel-debs, not both." >&2
	exit 1
fi
if [ -z "$KERNEL_REPO" ] && [ -z "$KERNEL_DEBS" ]; then
	echo "--kernel-repo or --kernel-debs is required: where the uConsole kernel comes from." >&2
	exit 1
fi
if [ -n "$KERNEL_DEBS" ] && [ -z "$SUPPORT_DEBS" ]; then
	echo "--kernel-debs needs --support-debs: the support packages to install with that kernel." >&2
	exit 1
fi
if [ -n "$KERNEL_REPO" ] && [ -n "$SUPPORT_DEBS" ]; then
	echo "--support-debs goes with --kernel-debs; with --kernel-repo the support packages come from the repository." >&2
	exit 1
fi

# The repository's keyring package is fetched and checked before the long
# download. It installs the repository's key and apt source entry in the
# image, so it has to carry exactly the key that this checkout names:
# keyring/signing-key.asc, whose armored body is the keyring file.
check_keyring_package() { # <keyring package> <armored public key>
	local root
	root="$(mktemp -d)"
	dpkg-deb -x "$1" "$root"
	python3 - "$2" "$root/usr/share/keyrings/$KEYRING_PACKAGE.gpg" <<'PYEOF'
import base64, sys
armored, keyring = sys.argv[1], sys.argv[2]
body, state = [], "before"
for line in open(armored, encoding="ascii").read().splitlines():
    if state == "before":
        if line.startswith("-----BEGIN PGP PUBLIC KEY BLOCK-----"):
            state = "headers"
    elif state == "headers":
        if line.strip() == "":
            state = "body"
    elif line.startswith("=") or line.startswith("-----END"):
        break
    else:
        body.append(line.strip())
try:
    carried = open(keyring, "rb").read()
except OSError:
    carried = None
if not body or base64.b64decode("".join(body)) != carried:
    sys.exit("The keyring package does not carry the key of " + armored)
PYEOF
	rm -rf "$root"
}

if [ -n "$KERNEL_REPO" ]; then
	for f in "$KERNEL_REPO/repo.env" "$KERNEL_REPO/keyring/signing-key.asc"; do
		if [ ! -f "$f" ]; then
			echo "Not found: $f. --kernel-repo names the apt folder of this repository." >&2
			exit 1
		fi
	done
	# repo.env may have CRLF line endings in a Windows checkout. Only the
	# values the image build needs are taken from it.
	{
		read -r KERNEL_REPO_URL
		read -r KEYRING_PACKAGE
		read -r KERNEL_META_PKGS
		read -r SUPPORT_PKGS
	} < <(set -a && . <(tr -d '\r' <"$KERNEL_REPO/repo.env") &&
		printf '%s\n' "${REPO_URL:-}" "${KEYRING_PACKAGE:-}" "${REPO_KERNEL_PACKAGES:-}" "${REPO_SUPPORT_PACKAGES:-}")
	if [ -z "$KERNEL_REPO_URL" ] || [ -z "$KEYRING_PACKAGE" ] || [ -z "$KERNEL_META_PKGS" ] || [ -z "$SUPPORT_PKGS" ]; then
		echo "$KERNEL_REPO/repo.env must set REPO_URL, KEYRING_PACKAGE, REPO_KERNEL_PACKAGES and REPO_SUPPORT_PACKAGES." >&2
		exit 1
	fi
	# The meta packages are named after the release without its version:
	# linux-image-uconsole-rpi-v8.
	KERNEL_FLAVOUR="$(tr ' ' '\n' <<<"$KERNEL_META_PKGS" | sed -n 's/^linux-image-//p')"
	if [ -z "$KERNEL_FLAVOUR" ]; then
		echo "REPO_KERNEL_PACKAGES in $KERNEL_REPO/repo.env names no linux-image package." >&2
		exit 1
	fi
	KEYRING_DEB="$(mktemp -d)/$KEYRING_PACKAGE.deb"
	echo "Fetching the keyring package: $KERNEL_REPO_URL/$KEYRING_PACKAGE.deb"
	curl -fsSL -o "$KEYRING_DEB" "$KERNEL_REPO_URL/$KEYRING_PACKAGE.deb"
	check_keyring_package "$KEYRING_DEB" "$KERNEL_REPO/keyring/signing-key.asc"
	echo "The keyring package carries the key of keyring/signing-key.asc"
	echo "Kernel to install: the newest in $KERNEL_REPO_URL, through $KERNEL_META_PKGS"
	echo "Support packages to install from there: $SUPPORT_PKGS"
fi

# With --kernel-debs, the kernel packages are checked before the long
# download: exactly one linux-image package of the rpi-v8 flavour, the
# linux-headers package of the same release and version (DKMS needs it to
# build modules such as Kali's nexmon Wi-Fi driver), and the two meta
# packages of that version, through which apt upgrades to later kernel
# versions.
if [ -n "$KERNEL_DEBS" ]; then
	if [ ! -d "$KERNEL_DEBS" ]; then
		echo "Kernel package folder not found: $KERNEL_DEBS" >&2
		exit 1
	fi
	KERNEL_IMAGE_DEB=""
	# A kernel release starts with its version number; the meta packages'
	# names (linux-image-uconsole-rpi-v8) do not.
	for f in "$KERNEL_DEBS"/linux-image-[0-9]*-rpi-v8_*_arm64.deb; do
		[ -f "$f" ] || continue
		if [ -n "$KERNEL_IMAGE_DEB" ]; then
			echo "More than one linux-image-<release>-rpi-v8 package in $KERNEL_DEBS; keep only the one to install." >&2
			exit 1
		fi
		KERNEL_IMAGE_DEB="$f"
	done
	if [ -z "$KERNEL_IMAGE_DEB" ]; then
		echo "No linux-image-<release>-rpi-v8 package in $KERNEL_DEBS. Build the kernel first (../kernel)." >&2
		exit 1
	fi
	KERNEL_IMAGE_PKG="$(dpkg-deb -f "$KERNEL_IMAGE_DEB" Package)"
	KERNEL_PKG_VERSION="$(dpkg-deb -f "$KERNEL_IMAGE_DEB" Version)"
	KREL="${KERNEL_IMAGE_PKG#linux-image-}"
	KERNEL_HEADERS_DEB="$KERNEL_DEBS/linux-headers-${KREL}_${KERNEL_PKG_VERSION}_arm64.deb"
	# The meta packages are named after the release without its version:
	# uconsole-rpi-v8.
	KERNEL_FLAVOUR="${KREL#*-}"
	KERNEL_META_DEBS=(
		"$KERNEL_DEBS/linux-image-${KERNEL_FLAVOUR}_${KERNEL_PKG_VERSION}_arm64.deb"
		"$KERNEL_DEBS/linux-headers-${KERNEL_FLAVOUR}_${KERNEL_PKG_VERSION}_arm64.deb"
	)
	for f in "$KERNEL_HEADERS_DEB" "${KERNEL_META_DEBS[@]}"; do
		if [ ! -f "$f" ]; then
			echo "$(basename "$KERNEL_IMAGE_DEB") has no matching $(basename "$f") in $KERNEL_DEBS." >&2
			exit 1
		fi
	done
	echo "Kernel to install: $KREL, package version $KERNEL_PKG_VERSION"
fi

# With --support-debs, every package in the folder is installed, each
# package name once.
if [ -n "$SUPPORT_DEBS" ]; then
	if [ ! -d "$SUPPORT_DEBS" ]; then
		echo "Support package folder not found: $SUPPORT_DEBS" >&2
		exit 1
	fi
	SUPPORT_DEB_FILES=()
	SUPPORT_PKGS=""
	for f in "$SUPPORT_DEBS"/*.deb; do
		[ -f "$f" ] || continue
		pkg="$(dpkg-deb -f "$f" Package)"
		if [[ " $SUPPORT_PKGS " == *" $pkg "* ]]; then
			echo "$SUPPORT_DEBS holds more than one $pkg package; keep only the one to install." >&2
			exit 1
		fi
		SUPPORT_PKGS="${SUPPORT_PKGS:+$SUPPORT_PKGS }$pkg"
		SUPPORT_DEB_FILES+=("$f")
	done
	if [ ${#SUPPORT_DEB_FILES[@]} -eq 0 ]; then
		echo "No packages in $SUPPORT_DEBS. Build the support packages first (../packages)." >&2
		exit 1
	fi
	echo "Support packages to install: $SUPPORT_PKGS"
fi

# The commit this build comes from, recorded in the image's .info file so a
# release can be tied to exact sources. The Docker wrappers pass it in (the
# container has no git checkout); a direct run reads it from the repo.
# "-dirty" marks uncommitted changes to tracked files.
if [ -z "${BUILD_COMMIT:-}" ] && command -v git >/dev/null 2>&1 &&
	git -c safe.directory='*' -C "$SCRIPT_DIR" rev-parse HEAD >/dev/null 2>&1; then
	BUILD_COMMIT="$(git -c safe.directory='*' -C "$SCRIPT_DIR" rev-parse HEAD)"
	if [ -n "$(git -c safe.directory='*' -C "$SCRIPT_DIR" status --porcelain --untracked-files=no)" ]; then
		BUILD_COMMIT="$BUILD_COMMIT-dirty"
	fi
fi
BUILD_COMMIT="${BUILD_COMMIT:-unknown}"

# The chroot steps run the image's arm64 programs. On any other host CPU
# that needs a qemu-aarch64 binfmt handler registered with the F
# (fix-binary) flag, so the interpreter is found from inside the chroot.
# Checked up front so a missing handler fails in seconds rather than after
# the download and decompression.
check_arm64_handler() {
	case "$(uname -m)" in
	aarch64 | arm64) return 0 ;;
	esac
	local binfmt=/proc/sys/fs/binfmt_misc entry
	[ -e "$binfmt/status" ] || mount -t binfmt_misc binfmt_misc "$binfmt" 2>/dev/null || true
	for entry in "$binfmt"/*; do
		case "$(basename "$entry")" in
		register | status) continue ;;
		esac
		if grep -qx enabled "$entry" 2>/dev/null &&
			grep -q '^magic 7f454c460201010000000000000000000200b700' "$entry" 2>/dev/null; then
			return 0
		fi
	done
	cat >&2 <<EOF
No arm64 (aarch64) binfmt handler is registered on this $(uname -m) host, so
the Kali image's arm64 programs can't run in the chroot. Register one with
the F (fix-binary) flag, for example:
  docker run --privileged --rm tonistiigi/binfmt --install arm64
Docker Desktop (Windows, macOS) has one registered already.
EOF
	return 1
}
check_arm64_handler

IMG_XZ_NAME="$(basename "$IMG_URL")"
IMG_XZ_PATH="$WORKDIR/$IMG_XZ_NAME"
BUILD_DIR="${BUILD_DIR:-$WORKDIR}"
MNT="$BUILD_DIR/mnt"
SECTOR_SIZE=512

mkdir -p "$WORKDIR" "$BUILD_DIR" "$MNT"
# The build directory counts as separate from the workdir only when it is
# another directory, compared by device and inode, so two spellings of one
# path never make a file be copied onto itself.
SEPARATE_BUILD_DIR=0
if [ "$(stat -c %d:%i "$BUILD_DIR")" != "$(stat -c %d:%i "$WORKDIR")" ]; then
	SEPARATE_BUILD_DIR=1
fi

BUILD_IMG_PATH=""
BUILD_INFO_PATH=""
BUILD_LOG_PATH=""
LOG_TEE_PID=""
BOOT_LOOP=""
ROOT_LOOP=""
MOUNTED_BOOT=0
MOUNTED_ROOT=0
BOUND_DEV=0
BOUND_SYS=0
BOUND_PROC=0
BOUND_DEVPTS=0
RESOLV_REPLACED=0
RESOLV_SAVED=0

# The chroot gets this host's resolv.conf for its apt/wget steps. The
# image's own one is moved aside and put back before unmounting, so the
# finished image ships unchanged DNS settings.
restore_resolv() {
	if [ "$RESOLV_REPLACED" = 1 ]; then
		rm -f "$MNT/etc/resolv.conf"
		RESOLV_REPLACED=0
	fi
	if [ "$RESOLV_SAVED" = 1 ]; then
		mv "$MNT/etc/resolv.conf.kali-build-orig" "$MNT/etc/resolv.conf"
		RESOLV_SAVED=0
	fi
}

cleanup() {
	local rc=$?
	set +e
	echo "== Cleaning up (exit code $rc) =="
	[ "$MOUNTED_ROOT" = 1 ] && restore_resolv
	[ "$BOUND_DEVPTS" = 1 ] && umount "$MNT/dev/pts" 2>/dev/null
	[ "$BOUND_DEV" = 1 ] && umount "$MNT/dev" 2>/dev/null
	[ "$BOUND_SYS" = 1 ] && umount "$MNT/sys" 2>/dev/null
	[ "$BOUND_PROC" = 1 ] && umount "$MNT/proc" 2>/dev/null
	[ "$MOUNTED_BOOT" = 1 ] && umount "$MNT/boot/firmware" 2>/dev/null
	[ "$MOUNTED_ROOT" = 1 ] && umount "$MNT" 2>/dev/null && MOUNTED_ROOT=0
	[ -n "$BOOT_LOOP" ] && losetup -d "$BOOT_LOOP" 2>/dev/null
	[ -n "$ROOT_LOOP" ] && losetup -d "$ROOT_LOOP" 2>/dev/null
	[ "$rc" -ne 0 ] && [ -n "$BUILD_LOG_PATH" ] && echo "Build failed. The full log is $BUILD_LOG_PATH"
	# The log's tee gets end-of-file and finishes writing before the owner
	# changes below.
	if [ -n "$LOG_TEE_PID" ]; then
		exec 1>&3 2>&4
		wait "$LOG_TEE_PID" 2>/dev/null
	fi
	# OUTPUT_OWNER (uid:gid) hands the workdir files to a non-root user,
	# e.g. the Docker wrapper's caller, instead of leaving them root-owned.
	if [ -n "${OUTPUT_OWNER:-}" ]; then
		local f
		for f in "$WORKDIR" "$IMG_XZ_PATH" "$BUILD_IMG_PATH" "$BUILD_IMG_PATH.bz2" "$BUILD_INFO_PATH" "$BUILD_LOG_PATH" "$WORKDIR/$(basename "$FOURG_DEB_URL")"; do
			[ -n "$f" ] && [ -e "$f" ] && chown "$OUTPUT_OWNER" "$f"
		done
		[ "$MOUNTED_ROOT" = 0 ] && chown "$OUTPUT_OWNER" "$MNT"
	fi
	exit "$rc"
}
trap cleanup EXIT

if [ "$FORCE" = 1 ]; then
	rm -f "$IMG_XZ_PATH" "$IMG_XZ_PATH.part"
fi

echo "== Downloading Kali image (skip if already present) =="
if [ ! -f "$IMG_XZ_PATH" ]; then
	# Downloaded under a temporary name so an interrupted download is never
	# mistaken for a complete one on the next run.
	curl -L --fail -o "$IMG_XZ_PATH.part" "$IMG_URL"
	mv "$IMG_XZ_PATH.part" "$IMG_XZ_PATH"
fi
if [ -n "$IMG_SHA256" ]; then
	echo "$IMG_SHA256  $IMG_XZ_PATH" | sha256sum -c -
fi

# Name the build kali-linux-<kali-version>-uconsole-cm4-arm64[-4g].img,
# matching Kali's own naming scheme (kali-linux-<ver>-<board>-<arch>.img)
# since that's fundamentally what this is - a re-spun Kali image. Without a
# version in the name, every rebuild produces an identical filename with
# no way to tell builds apart once they're floating around on shared
# drives/SD cards.
if [[ "$IMG_XZ_NAME" =~ kali-linux-([0-9]+\.[0-9]+)- ]]; then
	KALI_VERSION="${BASH_REMATCH[1]}"
else
	KALI_VERSION="unknown"
fi
CONFIG_SUFFIX=""
[ "$WITH_4G" = 1 ] && CONFIG_SUFFIX="-4g"
BUILD_IMG_NAME="kali-linux-${KALI_VERSION}-uconsole-cm4-arm64${CONFIG_SUFFIX}.img"
BUILD_IMG_PATH="$WORKDIR/$BUILD_IMG_NAME"
# The image is built as WORK_IMG_PATH in the build directory and ends up as
# BUILD_IMG_PATH in the workdir; without a separate build directory the two
# are the same file.
WORK_IMG_PATH="$BUILD_DIR/$BUILD_IMG_NAME"
BUILD_INFO_PATH="${BUILD_IMG_PATH%.img}.info"
BUILD_LOG_PATH="${BUILD_IMG_PATH%.img}.log"

# From here on everything this script prints also goes to the build log,
# kept next to the image for reviewing warnings after the build.
exec 3>&1 4>&2
exec > >(tee "$BUILD_LOG_PATH") 2>&1
LOG_TEE_PID=$!
echo "Build log: $BUILD_LOG_PATH"

echo "== Checking free space =="
IMG_BYTES=$(xz --robot --list "$IMG_XZ_PATH" | awk -F'\t' '$1 == "totals" {print $5}')
# The previous build of this same config is replaced, so its space counts
# as available.
rm -f "$BUILD_IMG_PATH"
if [ "$SEPARATE_BUILD_DIR" = 1 ]; then
	# Left in the build directory by a build that failed or was stopped.
	rm -f "$WORK_IMG_PATH" "$WORK_IMG_PATH.bz2"
fi
# The .info file only appears once a build has finished, so it never
# vouches for an older or half-built image.
rm -f "$BUILD_INFO_PATH" "$BUILD_INFO_PATH.tmp"
GIB=$((1024 * 1024 * 1024))
check_space() { # <directory> <bytes needed> <what needs them> <hint>
	local avail
	avail=$(df -B1 --output=avail "$1" | tail -n 1 | tr -d ' ')
	echo "$3 in $1: needs up to $((($2 + GIB - 1) / GIB)) GiB, $((avail / GIB)) GiB available"
	if [ "$avail" -lt "$2" ]; then
		echo "Not enough free space in $1. $4" >&2
		exit 1
	fi
}
if [ "$SEPARATE_BUILD_DIR" = 1 ]; then
	check_space "$BUILD_DIR" $((IMG_BYTES + (EXTRA_SIZE_GB + 1) * GIB)) "Working image" \
		"Free space there or use --build-dir on a bigger disk."
	# The finished image is the Kali image plus what the build installs
	# (within 1 GiB), and its .bz2 is about 1.4 times the size of the
	# downloaded .xz; 1.5 times is reserved for it.
	check_space "$WORKDIR" $((IMG_BYTES + $(stat -c %s "$IMG_XZ_PATH") * 3 / 2 + GIB)) \
		"Finished image and .bz2" "Use --workdir on a bigger disk."
else
	check_space "$WORKDIR" $((IMG_BYTES + (EXTRA_SIZE_GB + 1) * GIB)) "Working image" \
		"Use --workdir on a bigger disk."
fi

# Each build decompresses straight from the downloaded .xz into its own
# working image, so builds of different configs never share or clobber a
# file and no second full-size copy of the image is kept around. Zero
# blocks are skipped rather than written, which keeps the empty space in
# the image from taking disk space on filesystems with sparse-file support.
echo "== Decompressing into working image: $BUILD_IMG_NAME =="
xz -dc -T0 "$IMG_XZ_PATH" | dd of="$WORK_IMG_PATH" bs=4M iflag=fullblock conv=sparse status=progress
truncate -s "$IMG_BYTES" "$WORK_IMG_PATH"

# Partition layout is read from the image file itself (sfdisk) and each
# partition is attached as its own offset loop device, instead of a
# partitioned loop device with /dev/loopNpM nodes. Those nodes only appear
# where udev creates them, which isn't the case inside a container.
partition_field() { # <partition number> <start|size>, in sectors
	sfdisk -J "$WORK_IMG_PATH" | python3 -c '
import json, sys
table = json.load(sys.stdin)["partitiontable"]
print(table["partitions"][int(sys.argv[1]) - 1][sys.argv[2]])
' "$1" "$2"
}

disk_id() {
	sfdisk -J "$WORK_IMG_PATH" | python3 -c '
import json, sys
print(json.load(sys.stdin)["partitiontable"]["id"])
'
}

# cmdline.txt hardcodes root=PARTUUID=<disk-id>-02, so the disk identifier
# must survive every partition table change, or the kernel hangs forever
# at rootwait (no journal, no cloud-init log, not even a display, since it
# never reaches userspace).
DISK_ID="$(disk_id)"
echo "Disk identifier: $DISK_ID"
check_disk_id() {
	local now
	now="$(disk_id)"
	if [ "$now" != "$DISK_ID" ]; then
		echo "Disk identifier changed from $DISK_ID to $now, which would break root=PARTUUID= in cmdline.txt" >&2
		exit 1
	fi
}

attach_loop() { # <offset bytes> <size bytes>; prints the loop device
	local dev attempt
	for attempt in 1 2 3 4 5; do
		dev="$(losetup -f)"
		# A container's /dev is populated once at start, so a loop device
		# the kernel adds later has no node there yet.
		[ -b "$dev" ] || mknod "$dev" b 7 "${dev#/dev/loop}" 2>/dev/null || true
		if losetup -o "$1" --sizelimit "$2" "$dev" "$WORK_IMG_PATH"; then
			echo "$dev"
			return 0
		fi
	done
	echo "Could not attach a loop device to $WORK_IMG_PATH" >&2
	return 1
}

echo "== Growing image by ${EXTRA_SIZE_GB}G and its root partition to fill it =="
truncate -s "+${EXTRA_SIZE_GB}G" "$WORK_IMG_PATH"
echo ", +" | sfdisk --no-reread --no-tell-kernel -N 2 "$WORK_IMG_PATH"
check_disk_id

BOOT_START=$(partition_field 1 start)
BOOT_SIZE=$(partition_field 1 size)
ROOT_START=$(partition_field 2 start)
ROOT_SIZE=$(partition_field 2 size)

echo "== Setting up loop devices =="
BOOT_LOOP="$(attach_loop $((BOOT_START * SECTOR_SIZE)) $((BOOT_SIZE * SECTOR_SIZE)))"
ROOT_LOOP="$(attach_loop $((ROOT_START * SECTOR_SIZE)) $((ROOT_SIZE * SECTOR_SIZE)))"
echo "Boot: $BOOT_LOOP  Root: $ROOT_LOOP"

echo "== Growing root filesystem =="
e2fsck -f -y "$ROOT_LOOP" || true
resize2fs "$ROOT_LOOP"

echo "== Mounting partitions =="
mount "$ROOT_LOOP" "$MNT"
MOUNTED_ROOT=1
# This image's fstab mounts the FAT boot partition at /boot/firmware, not
# /boot (/boot itself lives on the rootfs, holding vmlinuz-*/initrd.img-*
# for Debian's kernel package tooling). raspi-firmware's hooks copy the
# kernel, initramfs, device trees and overlays into /boot/firmware, so the
# boot partition has to be mounted exactly there.
mkdir -p "$MNT/boot/firmware"
mount "$BOOT_LOOP" "$MNT/boot/firmware"
MOUNTED_BOOT=1

echo "== Bind-mounting chroot environment =="
mount --bind /dev "$MNT/dev"
BOUND_DEV=1
mount --bind /sys "$MNT/sys"
BOUND_SYS=1
mount --bind /proc "$MNT/proc"
BOUND_PROC=1
mount --bind /dev/pts "$MNT/dev/pts"
BOUND_DEVPTS=1

echo "== Giving the chroot this host's DNS settings =="
if [ -e "$MNT/etc/resolv.conf" ] || [ -L "$MNT/etc/resolv.conf" ]; then
	mv "$MNT/etc/resolv.conf" "$MNT/etc/resolv.conf.kali-build-orig"
	RESOLV_SAVED=1
fi
RESOLV_REPLACED=1
cp -L /etc/resolv.conf "$MNT/etc/resolv.conf"

if ! chroot "$MNT" /bin/true; then
	echo "Can't run the image's arm64 programs in the chroot (see the arm64 binfmt handler note above)" >&2
	exit 1
fi

# Package scripts never stop to ask questions, whether or not the build
# runs in a terminal: debconf takes each question's default. apt-get, not
# apt, since apt's command line is meant for interactive use.
export DEBIAN_FRONTEND=noninteractive

# Kali's redirector, http.kali.org, sends each download to one of Kali's
# mirrors, and a mirror can turn a client away for a while: mirror1.sox.rs
# answers a burst of requests with "403 Forbidden" and serves the same
# files again shortly after. apt retries only the answers it takes as
# passing (408, 429 and 5xx, in apt's methods/basehttp.cc), never a 403,
# so one refused file stops the whole command. Downloads are repeated, a
# pause apart, until they succeed or have failed APT_DOWNLOAD_TRIES times;
# each new try downloads only what is still missing.
APT_DOWNLOAD_TRIES=5
APT_DOWNLOAD_PAUSE=60
download_with_retries() { # <command that downloads>...
	local try=1
	until "$@"; do
		if [ "$try" -ge "$APT_DOWNLOAD_TRIES" ]; then
			echo "Downloading failed $try times: $*" >&2
			return 1
		fi
		try=$((try + 1))
		echo "Some downloads failed; trying again in $APT_DOWNLOAD_PAUSE s (try $try of $APT_DOWNLOAD_TRIES)"
		sleep "$APT_DOWNLOAD_PAUSE"
	done
}

# apt-get in the image, for a command that installs or upgrades packages:
# it downloads them first, with retries, then installs them from apt's
# cache and empties the cache, so no .deb file stays in the image.
apt_get_install() { # <apt-get arguments>...
	download_with_retries chroot "$MNT" apt-get --download-only "$@" || return
	chroot "$MNT" apt-get "$@" || return
	chroot "$MNT" apt-get clean
}

echo "== Removing Kali's Raspberry Pi kernels =="
# Every Kali kernel goes, the rpi-2712 (Pi 5) flavour too: for each
# installed flavour, raspi-firmware's hook copies that kernel's device
# trees and overlays into /boot/firmware, which the flavours share, so a
# leftover Kali kernel could overwrite the uConsole kernel's ones.
# dpkg-query fails when a pattern matches no package; the packages it does
# find are still listed.
KALI_KERNEL_PKGS="$({ chroot "$MNT" dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' \
	'linux-image-*' 'linux-headers-*' 'linux-kbuild-*' 2>/dev/null || true; } |
	awk '$1 ~ /^.i/ {print $2}' | tr '\n' ' ')"
if [ -n "${KALI_KERNEL_PKGS// /}" ]; then
	echo "Kernel packages: $KALI_KERNEL_PKGS"
	# Purging them must not take any other package along, for example a
	# metapackage that depends on a kernel.
	# shellcheck disable=SC2086
	OTHER_PKGS="$(chroot "$MNT" apt-get -s purge $KALI_KERNEL_PKGS |
		awk '/^(Purg|Remv) / {print $2}' | grep -v -E '^linux-(image|headers|kbuild)-' || true)"
	if [ -n "$OTHER_PKGS" ]; then
		echo "Removing Kali's kernels would also remove these packages:" >&2
		echo "$OTHER_PKGS" >&2
		exit 1
	fi
	# shellcheck disable=SC2086
	chroot "$MNT" apt-get purge -y $KALI_KERNEL_PKGS
fi

echo "== Keeping Kali's kernels and its nexmon driver package from coming back =="
# Pinned by origin, so only Kali's packages are refused; the uConsole's
# have other origins. Set before the upgrade, so nothing the upgrade
# installs can bring one back, and so that the upgrade does not install a
# version of Kali's nexmon Wi-Fi driver that is higher than the uConsole
# repository's. The driver's file is uconsole-defaults', which takes it
# over when it is installed.
cat >"$MNT/etc/apt/preferences.d/uconsole-kernel" <<'EOL'
# The uConsole kernel replaces Kali's kernels: never install those again.
Package: linux-image-* linux-headers-* linux-kbuild-*
Pin: release o=Kali
Pin-Priority: -1
EOL
cat >"$MNT/etc/apt/preferences.d/uconsole-nexmon" <<'EOL'
# The nexmon Wi-Fi driver for the uConsole kernel comes from the uConsole
# repository: never install Kali's own package of it.
Package: brcmfmac-nexmon-dkms
Pin: release o=Kali
Pin-Priority: -1
EOL

echo "== Updating the package lists =="
download_with_retries chroot "$MNT" apt-get update

echo "== Upgrading every package to Kali rolling's current version =="
# Kali's release image is as old as its release. The upgrade brings every
# package to the version the uConsole gets with its first full upgrade,
# so the image is tested as it will run. Kali rolling replaces libraries
# as their versions change, so the upgrade removes packages that apt
# installed only as dependencies (automatically installed ones). A
# package installed for its own sake (apt-mark showmanual: the base
# system, Kali's metapackages and the tools it chose) that the upgrade
# would remove stops the build: that needs a decision. Configuration files
# changed in Kali's image stay as they are (--force-confold); those left
# unchanged take the new version (--force-confdef).
REMOVED_PKGS="$(chroot "$MNT" apt-get -s full-upgrade | awk '/^(Purg|Remv) / {print $2}' | sort)"
MANUAL_PKGS="$(chroot "$MNT" apt-mark showmanual | sort)"
REMOVED_MANUAL="$(comm -12 <(printf '%s\n' "$REMOVED_PKGS") <(printf '%s\n' "$MANUAL_PKGS") | sed '/^$/d')"
if [ -n "$REMOVED_MANUAL" ]; then
	echo "Upgrading would remove these packages, which were installed for their own sake:" >&2
	echo "$REMOVED_MANUAL" >&2
	exit 1
fi
if [ -n "$REMOVED_PKGS" ]; then
	echo "The upgrade replaces these packages, which were installed only as dependencies:"
	sed 's/^/  /' <<<"$REMOVED_PKGS"
fi
apt_get_install full-upgrade -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
UPGRADABLE="$(chroot "$MNT" apt-get -s full-upgrade | awk '/^Inst / {print $2}')"
if [ -n "$UPGRADABLE" ]; then
	echo "These packages are still not at their current version:" >&2
	echo "$UPGRADABLE" >&2
	exit 1
fi

if [ -n "$KERNEL_REPO" ]; then
	echo "== Installing the uConsole kernel from $KERNEL_REPO_URL =="
	# The keyring package adds the repository's key and apt source entry.
	cp "$KEYRING_DEB" "$MNT/tmp/"
	apt_get_install install -y "/tmp/$KEYRING_PACKAGE.deb"
	rm -f "$MNT/tmp/$KEYRING_PACKAGE.deb"
	download_with_retries chroot "$MNT" apt-get update
	read -r -a KERNEL_INSTALL <<<"$KERNEL_META_PKGS"
else
	echo "== Installing the uConsole kernel $KREL =="
	mkdir -p "$MNT/tmp/uconsole-kernel"
	cp "$KERNEL_IMAGE_DEB" "$KERNEL_HEADERS_DEB" "${KERNEL_META_DEBS[@]}" "$MNT/tmp/uconsole-kernel/"
	KERNEL_INSTALL=(
		"/tmp/uconsole-kernel/$(basename "$KERNEL_IMAGE_DEB")"
		"/tmp/uconsole-kernel/$(basename "$KERNEL_HEADERS_DEB")"
		"/tmp/uconsole-kernel/$(basename "${KERNEL_META_DEBS[0]}")"
		"/tmp/uconsole-kernel/$(basename "${KERNEL_META_DEBS[1]}")"
	)
	# A support package that the kernel's Breaks field names, such as the
	# nexmon Wi-Fi driver in a version that builds for this kernel, is
	# installed with the kernel: Kali's archive has no version that the
	# kernel accepts, as the apt repository has for a repository build.
	for pkg in $(dpkg-deb -f "$KERNEL_IMAGE_DEB" Breaks | tr ',' '\n' | sed -E 's/\(.*\)//; s/ //g'); do
		for f in "${SUPPORT_DEB_FILES[@]}"; do
			if [ "$(dpkg-deb -f "$f" Package)" = "$pkg" ]; then
				cp "$f" "$MNT/tmp/uconsole-kernel/"
				KERNEL_INSTALL+=("/tmp/uconsole-kernel/$(basename "$f")")
				echo "Installed with the kernel, which breaks its older versions: $pkg $(dpkg-deb -f "$f" Version)"
			fi
		done
	done
fi
# DKMS runs one compiler job per CPU. On a non-arm64 host every job in the
# chroot runs under emulation, and Kali's nexmon Wi-Fi module then needs up
# to about 380 MiB per job, so many CPUs with little memory (a Docker
# Desktop VM) end in the out-of-memory killer stopping the build. While the
# image is built, DKMS runs one job per 512 MiB of available memory instead.
# The setting is removed once the modules are built, so on the uConsole
# DKMS keeps its own default.
DKMS_JOBS="$(awk '/^MemAvailable:/ {print int($2 / (512 * 1024))}' /proc/meminfo)"
[ "$DKMS_JOBS" -ge 1 ] || DKMS_JOBS=1
[ "$DKMS_JOBS" -le "$(nproc)" ] || DKMS_JOBS="$(nproc)"
DKMS_JOBS_CONF="$MNT/etc/dkms/framework.conf.d/zz-image-build-jobs.conf"
mkdir -p "$(dirname "$DKMS_JOBS_CONF")"
echo "parallel_jobs=$DKMS_JOBS" >"$DKMS_JOBS_CONF"
echo "DKMS compiler jobs during the build: $DKMS_JOBS"
# The kernel packages name older versions of packages that do not work
# with them in their Breaks field, such as a DKMS module that no longer
# builds for the kernel; apt upgrades those along with the kernel, to a
# version from the uConsole repository, from Kali's archive or, for a
# build from local packages, from the support packages. Where none has a
# fixed version, apt would remove the package instead, so installing the
# kernel must not remove any package.
REMOVED_PKGS="$(chroot "$MNT" apt-get -s install "${KERNEL_INSTALL[@]}" | awk '/^(Purg|Remv) / {print $2}')"
if [ -n "$REMOVED_PKGS" ]; then
	echo "Installing the uConsole kernel would remove these packages:" >&2
	echo "$REMOVED_PKGS" >&2
	exit 1
fi
# The kernel's postinst runs the hooks in /etc/kernel/postinst.d: DKMS
# builds its modules for the new kernel, initramfs-tools writes its
# initramfs, and raspi-firmware copies kernel, initramfs, device trees and
# overlays into /boot/firmware.
apt_get_install install -y "${KERNEL_INSTALL[@]}"
rm -rf "$MNT/tmp/uconsole-kernel"
if [ -n "$KERNEL_REPO" ]; then
	# The kernel release and package version are those the installed meta
	# package depends on: "linux-image-<release> (= <version>)".
	KERNEL_META_DEPENDS="$(chroot "$MNT" dpkg-query -W -f '${Depends}' "linux-image-$KERNEL_FLAVOUR")"
	KREL="$(sed -n -E 's/^linux-image-([^ ,]+) \(= [^)]+\)$/\1/p' <<<"$KERNEL_META_DEPENDS")"
	if [ -z "$KREL" ]; then
		echo "linux-image-$KERNEL_FLAVOUR depends on '$KERNEL_META_DEPENDS', not on exactly one kernel" >&2
		exit 1
	fi
	KERNEL_PKG_VERSION="$(chroot "$MNT" dpkg-query -W -f '${Version}' "linux-image-$KREL")"
	echo "Installed kernel: $KREL, package version $KERNEL_PKG_VERSION"
fi
# Builds any DKMS module the kernel's own hook could not yet build because
# the headers were configured after the kernel.
chroot "$MNT" dkms autoinstall -k "$KREL"
rm -f "$DKMS_JOBS_CONF"

echo "== Installing the support packages: $SUPPORT_PKGS =="
# pinctrl switches the uConsole's GPIO lines, for uconsole-audio and the 4G
# extension's helper; uconsole-audio's postinst enables its service, which
# starts at boot. uconsole-defaults puts the desktop's defaults for the
# uConsole (XPresent vsync, no screen saver, a screen that stays on) in
# /etc/uconsole/xdg, which its X session script puts ahead of Kali's
# /etc/xdg; Kali's files stay as kali-themes installs them. uconsole-check
# --static, at the end, checks the settings a desktop session gets.
if [ -n "$KERNEL_REPO" ]; then
	read -r -a SUPPORT_INSTALL <<<"$SUPPORT_PKGS"
else
	mkdir -p "$MNT/tmp/uconsole-support"
	cp "${SUPPORT_DEB_FILES[@]}" "$MNT/tmp/uconsole-support/"
	SUPPORT_INSTALL=()
	for f in "${SUPPORT_DEB_FILES[@]}"; do
		SUPPORT_INSTALL+=("/tmp/uconsole-support/$(basename "$f")")
	done
fi
REMOVED_PKGS="$(chroot "$MNT" apt-get -s install "${SUPPORT_INSTALL[@]}" | awk '/^(Purg|Remv) / {print $2}')"
if [ -n "$REMOVED_PKGS" ]; then
	echo "Installing the support packages would remove these packages:" >&2
	echo "$REMOVED_PKGS" >&2
	exit 1
fi
# The driver's apt preference is there already: dpkg takes it over without
# a question when it is uconsole-defaults' own, and keeps it when it is
# not, which the check of the support packages finds.
apt_get_install install -y -o Dpkg::Options::=--force-confold "${SUPPORT_INSTALL[@]}"
rm -rf "$MNT/tmp/uconsole-support"

echo "== Adding uConsole hardware overlays to config.txt =="
# The kernel packages don't touch config.txt, and Kali's stock one has
# only the generic vc4-kms-v3d/dwc2 overlays, nothing for the uConsole's
# DSI panel, keyboard, PMU/battery or backlight GPIO. Without these lines
# the uConsole's own screen and keyboard stay dark.
if ! grep -q '^dtoverlay=clockworkpi-uconsole$' "$MNT/boot/firmware/config.txt"; then
	python3 - "$MNT/boot/firmware/config.txt" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path) as f:
	content = f.read()
anchor = "otg_mode=1\n"
addition = """
# uConsole CM4 hardware: DSI panel, keyboard, PMU/battery, backlight GPIO
dtoverlay=clockworkpi-uconsole
dtoverlay=audremap,pins_12_13
dtparam=ant2
gpio=10=ip,np
gpio=9=op,dh
enable_uart=1
"""
if anchor not in content:
	raise SystemExit(f"anchor {anchor!r} not found in {path}")
content = content.replace(anchor, anchor + addition, 1)
with open(path, "w") as f:
	f.write(content)
PYEOF
fi
# SPI0 stays off: its pins, GPIO 7 to 11, are the uConsole's SPI4 clock,
# display reset, backlight, headphone detection and speaker amplifier,
# and dtparam=spi=on would switch them to SPI0. The uConsole's SPI4
# (/dev/spidev4.0) comes from the clockworkpi-uconsole overlay.
SPI_ON_LINES="$(grep -n -E '^[[:space:]]*dtparam=([^#]*,)?spi(=(on|yes|true|1))?([,[:space:]]|$)' "$MNT/boot/firmware/config.txt" || true)"
if [ -n "$SPI_ON_LINES" ]; then
	echo "config.txt switches on SPI0, whose pins the uConsole uses for other things:" >&2
	echo "$SPI_ON_LINES" >&2
	exit 1
fi
echo "config.txt leaves SPI0 off"

echo "== Forcing persistent journal storage =="
# Default Storage=auto only commits to /var/log/journal once /var is
# writable, and if the device gets hard-power-cycled at a crash/emergency
# prompt rather than cleanly shut down, whatever's still sitting in
# volatile /run is lost. Storage=persistent makes journald write straight
# to the SD card from the start, so a boot-log survives even a hard
# power-cut - important for debugging over "pull the card and read it
# here" rather than a live console.
mkdir -p "$MNT/etc/systemd/journald.conf.d"
cat >"$MNT/etc/systemd/journald.conf.d/persistent.conf" <<'EOL'
[Journal]
Storage=persistent
EOL

echo "== Configuring lightdm screen rotation =="
cat >"$MNT/etc/lightdm/setup.sh" <<'EOL'
#!/bin/bash
xrandr --output DSI-1 --rotate right
exit 0
EOL
chmod +x "$MNT/etc/lightdm/setup.sh"
# Use a drop-in rather than editing the package's lightdm.conf: an edited
# conffile triggers dpkg's keep/replace prompt on lightdm upgrades, and
# accepting the maintainer's version silently drops the rotation.
mkdir -p "$MNT/etc/lightdm/lightdm.conf.d"
cat >"$MNT/etc/lightdm/lightdm.conf.d/50-uconsole.conf" <<'EOL'
[LightDM]
logind-check-graphical=false

[Seat:*]
greeter-setup-script=/etc/lightdm/setup.sh
EOL

echo "== Moving Kali's SSH root login setting into a drop-in =="
# On first boot, Kali's runonce script 03-check-ssh-keys sets
# PermitRootLogin no by editing /etc/ssh/sshd_config. openssh-server
# manages that file with ucf, so every upgrade that changes the default
# file stops to ask whether to keep the edited one or replace it. The
# setting goes into a drop-in instead, which upgrades leave alone, and the
# script is removed: no package owns it, so no upgrade brings it back.
SSH_RUNONCE="$MNT/etc/runonce.d/03-check-ssh-keys"
SSH_RUNONCE_EDIT="sed -re's/^#?PermitRootLogin.*/PermitRootLogin no/g' -i /etc/ssh/sshd_config"
if [ ! -f "$SSH_RUNONCE" ] ||
	[ "$(grep -v -E '^[[:space:]]*(#|$)' "$SSH_RUNONCE")" != "$SSH_RUNONCE_EDIT" ]; then
	echo "Kali's $SSH_RUNONCE should exist and do nothing but run:" >&2
	echo "  $SSH_RUNONCE_EDIT" >&2
	exit 1
fi
rm "$SSH_RUNONCE"
cat >"$MNT/etc/ssh/sshd_config.d/90-no-root-login.conf" <<'EOL'
# No root login over SSH, as Kali sets it. sshd uses the first value it
# reads for a setting and reads this folder in name order, so a file that
# sorts before this one overrides it.
PermitRootLogin no
EOL
# sshd_config stays exactly as openssh-server installed it, so upgrades
# replace it without asking: it matches the version ucf recorded, and no
# first-boot script edits it.
SSHD_CONFIG_SUM="$(md5sum <"$MNT/etc/ssh/sshd_config" | cut -d' ' -f1)"
SSHD_CONFIG_UCF_SUM="$(awk '$2 == "/etc/ssh/sshd_config" {print $1}' "$MNT/var/lib/ucf/hashfile")"
if [ "$SSHD_CONFIG_SUM" != "$SSHD_CONFIG_UCF_SUM" ]; then
	echo "/etc/ssh/sshd_config ($SSHD_CONFIG_SUM) is not the version ucf recorded ($SSHD_CONFIG_UCF_SUM)" >&2
	exit 1
fi
for script in "$MNT"/etc/runonce.d/*; do
	# A line that is not a comment and names sshd_config.
	if awk '!/^[[:space:]]*(#|$)/ && /sshd_config/ {found = 1} END {exit !found}' "$script"; then
		echo "The first-boot script ${script#"$MNT"} edits sshd_config" >&2
		exit 1
	fi
done
# sshd reads the setting from the drop-in. sshd -G prints the settings it
# would run with, without needing host keys, which the image gets on first
# boot.
SSHD_ROOT_LOGIN="$(chroot "$MNT" /usr/sbin/sshd -G | awk 'tolower($1) == "permitrootlogin" {print $2}')" || true
if [ "$SSHD_ROOT_LOGIN" != no ]; then
	echo "sshd reads PermitRootLogin ${SSHD_ROOT_LOGIN:-(none)}, expected no" >&2
	exit 1
fi
echo "sshd_config matches ucf's record; sshd reads PermitRootLogin no"

echo "== Leaving eth0 to NetworkManager =="
# Kali's image sets up eth0 for ifupdown with "auto eth0": networking.service
# then waits for a DHCP lease at every start, about 30 seconds without a
# cable, and NetworkManager leaves an interface that ifupdown sets up
# alone. Without the file, NetworkManager manages eth0 like the Wi-Fi.
ETH0_FILE=/etc/network/interfaces.d/eth0
if [ -e "$MNT$ETH0_FILE" ]; then
	if [ "$(cat "$MNT$ETH0_FILE")" != "$(printf 'auto eth0\n    allow-hotplug eth0\n    iface eth0 inet dhcp')" ]; then
		echo "$ETH0_FILE is not Kali's three-line DHCP setup of eth0:" >&2
		cat "$MNT$ETH0_FILE" >&2
		exit 1
	fi
	if chroot "$MNT" dpkg-query -S "$ETH0_FILE" >/dev/null 2>&1; then
		echo "A package owns $ETH0_FILE" >&2
		exit 1
	fi
	rm "$MNT$ETH0_FILE"
	echo "Removed $ETH0_FILE"
fi
ETH0_LINES="$(grep -r -n -w eth0 "$MNT/etc/network/interfaces" "$MNT/etc/network/interfaces.d" || true)"
if [ -n "$ETH0_LINES" ]; then
	echo "ifupdown still sets up eth0:" >&2
	echo "$ETH0_LINES" >&2
	exit 1
fi
echo "ifupdown leaves eth0 to NetworkManager"

echo "== Removing Kali's unpackaged pinctrl =="
# Kali's image has Raspberry Pi's utilities, built from source, in
# /usr/local. Their pinctrl comes before /usr/bin in the PATH of services
# and shells, so it would run instead of the pinctrl package's, and no
# package updates it.
for f in /usr/local/bin/pinctrl /usr/local/share/bash-completion/completions/pinctrl; do
	[ -e "$MNT$f" ] || continue
	if chroot "$MNT" dpkg-query -S "$f" >/dev/null 2>&1; then
		echo "A package owns $f" >&2
		exit 1
	fi
	rm "$MNT$f"
	echo "Removed $f"
done
# systemd starts services with this PATH.
PINCTRL_PATH="$(chroot "$MNT" env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin sh -c 'command -v pinctrl' || true)"
if [ "$PINCTRL_PATH" != /usr/bin/pinctrl ]; then
	echo "A service would run pinctrl from '${PINCTRL_PATH:-nowhere}', not from /usr/bin/pinctrl" >&2
	exit 1
fi
echo "A service runs pinctrl from /usr/bin/pinctrl"

echo "== Removing triggerhappy =="
# Kali's image keeps triggerhappy's service disabled, but its udev rule
# still runs th-cmd for every input device, which fails without the
# service and logs an error each time. No other package needs it.
if [ "$(chroot "$MNT" dpkg-query -W -f '${db:Status-Abbrev}' triggerhappy 2>/dev/null)" = "ii " ]; then
	REMOVED_PKGS="$(chroot "$MNT" apt-get -s purge triggerhappy | awk '/^(Purg|Remv) / {print $2}')"
	if [ "$REMOVED_PKGS" != triggerhappy ]; then
		echo "Removing triggerhappy would remove: $REMOVED_PKGS" >&2
		exit 1
	fi
	chroot "$MNT" apt-get purge -y triggerhappy
fi
TRIGGERHAPPY_STATUS="$(chroot "$MNT" dpkg-query -W -f '${db:Status-Abbrev}' triggerhappy 2>/dev/null || true)"
if [ -n "$TRIGGERHAPPY_STATUS" ] && [ "$TRIGGERHAPPY_STATUS" != "un " ]; then
	echo "triggerhappy is still installed or has files left (dpkg status '$TRIGGERHAPPY_STATUS')" >&2
	exit 1
fi
echo "triggerhappy is not installed"

if [ "$WITH_4G" = 1 ]; then
	echo "== Installing 4G extension support =="
	FOURG_DEB_NAME="$(basename "$FOURG_DEB_URL")"
	FOURG_DEB_PATH="$WORKDIR/$FOURG_DEB_NAME"
	if [ ! -f "$FOURG_DEB_PATH" ]; then
		curl -L --fail -o "$FOURG_DEB_PATH.part" "$FOURG_DEB_URL"
		mv "$FOURG_DEB_PATH.part" "$FOURG_DEB_PATH"
	fi
	echo "$FOURG_DEB_SHA256  $FOURG_DEB_PATH" | sha256sum -c -
	cp "$FOURG_DEB_PATH" "$MNT/tmp/$FOURG_DEB_NAME"
	apt_get_install install -y pppoe "/tmp/$FOURG_DEB_NAME"
	rm -f "$MNT/tmp/$FOURG_DEB_NAME"
	cat >"$MNT/etc/modprobe.d/blacklist-qmi.conf" <<'EOL'
blacklist qmi_wwan
blacklist cdc_wdm
EOL
fi

echo "== Checking the installed kernel =="
# Installed kernels: only the uConsole one, in /boot and in dpkg, where
# its meta package is the only other linux-image package.
BOOT_KERNELS="$({ cd "$MNT/boot" && ls vmlinuz-* 2>/dev/null || true; } | tr '\n' ' ')"
if [ "$BOOT_KERNELS" != "vmlinuz-$KREL " ]; then
	echo "/boot should hold only vmlinuz-$KREL, but holds: $BOOT_KERNELS" >&2
	exit 1
fi
INSTALLED_KERNEL_PKGS="$({ chroot "$MNT" dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' \
	'linux-image-*' 2>/dev/null || true; } | awk '$1 ~ /^.i/ {print $2}' | sort | tr '\n' ' ')"
EXPECTED_KERNEL_PKGS="$(printf '%s\n' "linux-image-$KREL" "linux-image-$KERNEL_FLAVOUR" | sort | tr '\n' ' ')"
if [ "$INSTALLED_KERNEL_PKGS" != "$EXPECTED_KERNEL_PKGS" ]; then
	echo "The installed linux-image packages should be $EXPECTED_KERNEL_PKGS but are: $INSTALLED_KERNEL_PKGS" >&2
	exit 1
fi
# From the repository, the keyring package stays installed, and apt takes
# the meta packages, and so later kernel versions, from the repository.
if [ -n "$KERNEL_REPO" ]; then
	if [ "$(chroot "$MNT" dpkg-query -W -f '${db:Status-Abbrev}' "$KEYRING_PACKAGE" 2>/dev/null)" != "ii " ]; then
		echo "$KEYRING_PACKAGE is not installed" >&2
		exit 1
	fi
	for pkg in $KERNEL_META_PKGS; do
		# apt-cache policy lists the source as "500 <URL> <suite>/<component> ...".
		# Read whole, as grep -q ending the pipe early would fail it under
		# pipefail.
		POLICY="$(chroot "$MNT" apt-cache policy "$pkg")"
		if ! grep -q -F " $KERNEL_REPO_URL " <<<"$POLICY"; then
			echo "apt does not take $pkg from $KERNEL_REPO_URL" >&2
			exit 1
		fi
	done
	echo "$KEYRING_PACKAGE is installed; apt takes $KERNEL_META_PKGS from $KERNEL_REPO_URL"
fi

echo "== Checking the support packages =="
# Each is installed, in a version from the repository when the kernel came
# from there.
installed_from() { # <package>: the URLs of the repositories that have its installed version
	# apt-cache policy marks the installed version with *** and lists below
	# it where that version comes from.
	chroot "$MNT" apt-cache policy "$1" | awk '$1 == "***" {i = 1; next} NF == 2 {i = 0} i {print $2}'
}
for pkg in $SUPPORT_PKGS; do
	if [ "$(chroot "$MNT" dpkg-query -W -f '${db:Status-Abbrev}' "$pkg" 2>/dev/null)" != "ii " ]; then
		echo "$pkg is not installed" >&2
		exit 1
	fi
	if [ -n "$KERNEL_REPO" ]; then
		SOURCES="$(installed_from "$pkg")"
		if ! grep -q -x -F "$KERNEL_REPO_URL" <<<"$SOURCES"; then
			echo "The installed $pkg is not from $KERNEL_REPO_URL, but from: ${SOURCES:-no repository}" >&2
			exit 1
		fi
	fi
done
echo "Installed$([ -n "$KERNEL_REPO" ] && echo " from $KERNEL_REPO_URL"): $SUPPORT_PKGS"
# uconsole-defaults' files are as in its package, also the nexmon driver's
# apt preference, which the build writes before the upgrade.
CHANGED="$(chroot "$MNT" dpkg --verify uconsole-defaults || true)"
if [ -n "$CHANGED" ]; then
	echo "These files of uconsole-defaults are not as in its package:" >&2
	echo "$CHANGED" >&2
	exit 1
fi
# The pinctrl that uconsole-audio and the 4G extension's helper call is the
# package's, and uconsole-audio's service starts at boot.
PINCTRL_OWNER="$(chroot "$MNT" dpkg -S /usr/bin/pinctrl 2>/dev/null || true)"
if [ "$PINCTRL_OWNER" != "pinctrl: /usr/bin/pinctrl" ]; then
	echo "/usr/bin/pinctrl does not come from the pinctrl package (dpkg -S: ${PINCTRL_OWNER:-nothing})" >&2
	exit 1
fi
# Kali disables new services unless a systemd preset enables them;
# uconsole-audio ships one.
AUDIO_STATE="$(chroot "$MNT" systemctl --root=/ is-enabled uconsole-audio.service 2>&1 || true)"
if [ "$AUDIO_STATE" != enabled ]; then
	echo "systemctl says uconsole-audio.service is '$AUDIO_STATE', not enabled" >&2
	exit 1
fi
echo "/usr/bin/pinctrl comes from the pinctrl package; systemctl says uconsole-audio.service is enabled"

# What the kernel loads for Adiantum, uconsole-encrypt's cipher, when it
# opens an encrypted system: Adiantum's module and the modules of its
# algorithms, each by the name the kernel asks modprobe for. Which modules
# stand behind a name differs between kernel versions, and a kernel has
# none for an algorithm that it has built in or does not use by name.
# modprobe, working on the unpacked initramfs as it does at a start, has
# to find a module there for each name that it finds one for in the
# kernel's own module tree.
check_cipher_modules() { # <initramfs, by its path in the image>, for the kernel KREL in MNT
	local unpacked=/tmp/initramfs-cipher-check root name system inside known bad=0
	local module='s#^insmod [^ ]*/([^/ ]+)\.ko[^/ ]*( .*)?$#\1#p'
	rm -rf "$MNT$unpacked"
	mkdir -p "$MNT$unpacked"
	if ! chroot "$MNT" unmkinitramfs "$1" "$unpacked"; then
		echo "$1 cannot be unpacked" >&2
		rm -rf "$MNT$unpacked"
		return 1
	fi
	root="$unpacked"
	[ ! -d "$MNT$unpacked/main" ] || root="$unpacked/main"
	for name in crypto-adiantum crypto-xchacha12 crypto-aes crypto-nhpoly1305; do
		system="$(chroot "$MNT" modprobe -S "$KREL" --show-depends "$name" 2>/dev/null || true)"
		if grep -q '^insmod ' <<<"$system"; then
			inside="$(chroot "$MNT" modprobe -d "$root" -S "$KREL" --show-depends "$name" 2>/dev/null |
				sed -n -E "$module" | sort -u | tr '\n' ' ' || true)"
			if [ -n "$inside" ]; then
				echo "  $name: ${inside% }"
			else
				known="$(sed -n -E "$module" <<<"$system" | sort -u | tr '\n' ' ')"
				echo "$1 gives modprobe no module for $name; $KREL has ${known% }" >&2
				bad=1
			fi
		elif grep -q '^builtin ' <<<"$system"; then
			echo "  $name: built into the kernel"
		elif [ "$name" = crypto-adiantum ]; then
			echo "$KREL has no Adiantum: modprobe finds nothing for $name" >&2
			bad=1
		else
			echo "  $name: no module in $KREL"
		fi
	done
	rm -rf "$MNT$unpacked"
	return "$bad"
}

# uconsole-encrypt's initramfs hook, run by update-initramfs with Kali's
# initramfs-tools and the uConsole kernel, puts into the initramfs that
# the next start loads what an encryption at that start needs: its script,
# resize2fs, dumpe2fs, cryptsetup, dm-crypt, Adiantum with the modules of
# its algorithms, and the display driver, panel and backlight that show
# the passphrase prompt. Its service, which finishes an encryption, starts
# at boot.
ENCRYPT_STATE="$(chroot "$MNT" systemctl --root=/ is-enabled uconsole-encrypt.service 2>&1 || true)"
if [ "$ENCRYPT_STATE" != enabled ]; then
	echo "systemctl says uconsole-encrypt.service is '$ENCRYPT_STATE', not enabled" >&2
	exit 1
fi
INITRAMFS_FILES="$(chroot "$MNT" lsinitramfs /boot/firmware/initramfs8)"
for f in scripts/local-top/uconsole-encrypt usr/sbin/resize2fs usr/sbin/dumpe2fs usr/sbin/cryptsetup \
	kernel/drivers/md/dm-crypt.ko kernel/crypto/adiantum.ko kernel/drivers/gpu/drm/vc4/vc4.ko \
	kernel/drivers/gpu/drm/panel/panel-cwu50.ko kernel/drivers/video/backlight/ocp8178_bl.ko; do
	if ! grep -q -F "$f" <<<"$INITRAMFS_FILES"; then
		echo "/boot/firmware/initramfs8 lacks $f, which uconsole-encrypt needs" >&2
		exit 1
	fi
done
echo "What modprobe finds in /boot/firmware/initramfs8 for Adiantum:"
check_cipher_modules /boot/firmware/initramfs8 || exit 1
echo "systemctl says uconsole-encrypt.service is enabled; /boot/firmware/initramfs8 holds what uconsole-encrypt needs"

# Every file raspi-firmware's hooks manage in /boot/firmware must be
# byte-identical to the one the uConsole kernel package installed.
check_boot_firmware() {
	local src="$MNT/usr/lib/linux-image-$KREL" fw="$MNT/boot/firmware" f bad=0 count=0
	cmp "$MNT/boot/vmlinuz-$KREL" "$fw/kernel8.img" || bad=1
	cmp "$MNT/boot/initrd.img-$KREL" "$fw/initramfs8" || bad=1
	for f in "$src"/broadcom/bcm27*.dtb; do
		cmp "$f" "$fw/$(basename "$f")" || bad=1
		count=$((count + 1))
	done
	for f in "$src"/overlays/*.dtb* "$src/overlays/README"; do
		cmp "$f" "$fw/overlays/$(basename "$f")" || bad=1
		count=$((count + 1))
	done
	if [ "$bad" = 0 ]; then
		echo "kernel8.img, initramfs8 and $count device tree and overlay files match the kernel package"
	fi
	return "$bad"
}
check_boot_firmware

# The overlays config.txt asks for must exist.
for overlay in $(sed -n -E 's/^[[:space:]]*dtoverlay=([^,[:space:]]+).*/\1/p' "$MNT/boot/firmware/config.txt"); do
	if [ ! -f "$MNT/boot/firmware/overlays/$overlay.dtbo" ]; then
		echo "config.txt loads overlay $overlay, but /boot/firmware/overlays/$overlay.dtbo is missing" >&2
		exit 1
	fi
	echo "config.txt overlay present: $overlay"
done

# raspi-firmware keeps its hooks, and reinstalling it (what every upgrade
# of it does) succeeds and leaves /boot/firmware matching the kernel.
for hook in /etc/kernel/postinst.d/z50-raspi-firmware /etc/kernel/postrm.d/z50-raspi-firmware \
	/etc/initramfs/post-update.d/z50-raspi-firmware; do
	if [ ! -f "$MNT$hook" ]; then
		echo "raspi-firmware's hook $hook is missing" >&2
		exit 1
	fi
done
apt_get_install install --reinstall -y raspi-firmware
check_boot_firmware

# Every DKMS module, such as the nexmon Wi-Fi driver, is built and
# installed for the uConsole kernel. Their build logs go into this build's
# log for review. The kernel is built with the GCC major version of Kali's
# gcc, which DKMS compiles with, so no module build may find that the
# compiler differs from the kernel's. Its modules get no BTF, which is all
# a module build runs pahole for, so none may find that pahole differs
# either.
DKMS_STATUS="$(chroot "$MNT" dkms status)"
echo "$DKMS_STATUS"
for module in $(sed -n -E 's#^([^/,:]+/[^,:]+)[,:].*#\1#p' <<<"$DKMS_STATUS" | sort -u); do
	# Compared as text: a module's version, such as 6.12.5+uconsole1, and
	# the kernel release hold characters that a regular expression reads
	# otherwise.
	if ! awk -v prefix="$module, $KREL, " 'index($0, prefix) == 1 && substr($0, length(prefix) + 1) ~ /^[^:]+: installed/ { found = 1 } END { exit !found }' <<<"$DKMS_STATUS"; then
		echo "DKMS module $module is not installed for $KREL" >&2
		exit 1
	fi
	for make_log in "$MNT/var/lib/dkms/$module/$KREL/"*/log/make.log; do
		[ -f "$make_log" ] || continue
		echo "---- DKMS build log of $module for $KREL ----"
		cat "$make_log"
		if grep -q 'the compiler differs' "$make_log"; then
			echo "DKMS built $module for $KREL with a compiler of another GCC major version than the kernel's" >&2
			exit 1
		fi
		if grep -q 'pahole version differs' "$make_log"; then
			echo "DKMS built $module for $KREL with a warning about pahole, which its build does not run" >&2
			exit 1
		fi
	done
done

echo "== Checking that no downloaded package stays in the image =="
LEFT_DEBS="$(find "$MNT/var/cache/apt/archives" -name '*.deb' -printf '%P\n' | sort)"
if [ -n "$LEFT_DEBS" ]; then
	echo "These downloaded packages would stay in the image, in /var/cache/apt/archives:" >&2
	echo "$LEFT_DEBS" >&2
	exit 1
fi

echo "== Checking the image with uconsole-check --static =="
# uconsole-check, as installed, checks the installed files and packages:
# kernel, boot partition, config.txt, raspi-firmware's hooks, the Kali
# kernel pin, the pinctrl services run, the DKMS modules, the window
# manager's vsync, the uConsole packages and their repository, eth0 and
# free space. Each of those has to be OK; the checks of the running
# system are left out. --no-report keeps its report out of the image.
UCONSOLE_CHECK_RC=0
UCONSOLE_CHECK="$(chroot "$MNT" uconsole-check --static --no-report)" || UCONSOLE_CHECK_RC=$?
echo "$UCONSOLE_CHECK"
# Every line of its list of checks is OK, or a check of the running system
# that --static leaves out. An image with packages from folders has no apt
# source for the uConsole repository, which uconsole-check reports.
UCONSOLE_CHECK_LIST="$(sed -n '/^Checks$/,/^$/p' <<<"$UCONSOLE_CHECK" | sed '1d;/^$/d')"
UCONSOLE_CHECK_BAD="$(grep -v -E '^  (OK +\S+ |NOT CHECKED +\S+ +not checked with --static$)' <<<"$UCONSOLE_CHECK_LIST" || true)"
if [ -z "$KERNEL_REPO" ]; then
	UCONSOLE_CHECK_BAD="$(grep -v -x -F '  WARNING     packages.repository  no /etc/apt/sources.list.d/gaborgsomogyi-uconsole.sources' \
		<<<"$UCONSOLE_CHECK_BAD" || true)"
fi
UCONSOLE_CHECK_OK="$(grep -c -E '^  OK ' <<<"$UCONSOLE_CHECK_LIST" || true)"
if [ "$UCONSOLE_CHECK_RC" != 0 ] || [ -n "$UCONSOLE_CHECK_BAD" ] || [ "$UCONSOLE_CHECK_OK" = 0 ]; then
	echo "uconsole-check --static exited with $UCONSOLE_CHECK_RC; checks that are not OK:" >&2
	echo "${UCONSOLE_CHECK_BAD:-(none, but no check was OK either)}" >&2
	exit 1
fi
if [ -e "$MNT/var/log/uconsole-check" ]; then
	echo "uconsole-check left reports in the image: $(ls "$MNT/var/log/uconsole-check")" >&2
	exit 1
fi
echo "uconsole-check --static: $UCONSOLE_CHECK_OK checks OK$([ -z "$KERNEL_REPO" ] &&
	echo "; packages.repository warns that there is no apt source, as an image with packages from folders has none")"

echo "== Recording where this system comes from in /etc/uconsole-image =="
# uconsole-check reports it, so a report shows which image a uConsole was
# installed from.
cat >"$MNT/etc/uconsole-image" <<EOL
NAME="Kali Linux $KALI_VERSION for the ClockworkPi uConsole CM4"
BUILD_COMMIT=$BUILD_COMMIT
BUILT_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
BASE_IMAGE=$IMG_URL
BASE_IMAGE_SHA256=${IMG_SHA256:-not-checked}
WITH_4G=$([ "$WITH_4G" = 1 ] && echo yes || echo no)
KERNEL=$KREL
KERNEL_PACKAGE_VERSION=$KERNEL_PKG_VERSION
EOL
cat "$MNT/etc/uconsole-image"

echo "== Clearing bash history =="
rm -f "$MNT/root/.bash_history"

echo "== Leaving the machine ID and the SSH host keys to the first start =="
# Every uConsole makes its own at its first start. Upgrading systemd, dbus
# and openssh-server makes them in the chroot too, and every uConsole
# installed from the image would share those. /etc/machine-id stays as an
# empty file, as in Kali's image: systemd takes a missing one for a first
# boot, on which it sets every service to its preset. The D-Bus copy goes
# too, because systemd takes the ID from it before it makes a new one.
: >"$MNT/etc/machine-id"
rm -f "$MNT/var/lib/dbus/machine-id" "$MNT"/etc/ssh/ssh_host_*
# What systemd's guide for images says to leave out, NetworkManager's key
# and the SSH host keys: https://systemd.io/BUILDING_IMAGES/
for f in "$MNT"/etc/machine-id "$MNT"/var/lib/dbus/machine-id \
	"$MNT"/var/lib/systemd/random-seed "$MNT"/var/lib/systemd/credential.secret \
	"$MNT"/var/lib/NetworkManager/secret_key "$MNT"/etc/ssh/ssh_host_*; do
	if [ -s "$f" ]; then
		echo "${f#"$MNT"} belongs to a single machine, but the image has it" >&2
		exit 1
	fi
done
echo "The image has no machine ID and no SSH host keys"

echo "== Writing build info: $(basename "$BUILD_INFO_PATH") =="
# Same idea as pi-gen's .info file: where the image came from, then the
# installed packages.
{
	echo "Kali Linux $KALI_VERSION for the ClockworkPi uConsole CM4"
	echo "Built with kali-build-cm4.sh, commit $BUILD_COMMIT"
	echo "Built at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "Base image: $IMG_URL"
	echo "Base image SHA256: ${IMG_SHA256:-not checked}"
	echo "4G extension support: $([ "$WITH_4G" = 1 ] && echo yes || echo no)"
	echo "Kernel: $KREL, package version $KERNEL_PKG_VERSION"
	if [ -n "$KERNEL_REPO" ]; then
		echo "Kernel repository: $KERNEL_REPO_URL"
		echo "Kernel packages, with their SHA256 from the repository's signed index:"
		for pkg in "linux-image-$KREL" "linux-headers-$KREL" $KERNEL_META_PKGS "$KEYRING_PACKAGE"; do
			echo "  $(chroot "$MNT" apt-cache show --no-all-versions "$pkg" | sed -n 's/^SHA256: //p' | head -n 1)  $pkg"
		done
		echo "Support packages, with their SHA256 from the repository's signed index:"
		for pkg in $SUPPORT_PKGS; do
			echo "  $(chroot "$MNT" apt-cache show --no-all-versions "$pkg" | sed -n 's/^SHA256: //p' | head -n 1)  $pkg"
		done
	else
		echo "Kernel packages:"
		(cd "$KERNEL_DEBS" && sha256sum -- "$(basename "$KERNEL_IMAGE_DEB")" "$(basename "$KERNEL_HEADERS_DEB")" \
			"$(basename "${KERNEL_META_DEBS[0]}")" "$(basename "${KERNEL_META_DEBS[1]}")") | sed 's/^/  /'
		if [ -f "$KERNEL_DEBS/BUILDINFO" ]; then
			echo "Kernel build info:"
			sed 's/^/  /' "$KERNEL_DEBS/BUILDINFO"
		fi
		echo "Support packages:"
		for f in "${SUPPORT_DEB_FILES[@]}"; do
			(cd "$SUPPORT_DEBS" && sha256sum -- "$(basename "$f")") | sed 's/^/  /'
		done
		if [ -f "$SUPPORT_DEBS/BUILDINFO" ]; then
			echo "Support package build info:"
			sed 's/^/  /' "$SUPPORT_DEBS/BUILDINFO"
		fi
	fi
	echo
	echo "Packages:"
	chroot "$MNT" dpkg -l
} >"$BUILD_INFO_PATH.tmp"

echo "== Restoring the image's DNS settings =="
restore_resolv

echo "== Unmounting before shrink =="
umount "$MNT/dev/pts"
BOUND_DEVPTS=0
umount "$MNT/dev"
BOUND_DEV=0
umount "$MNT/sys"
BOUND_SYS=0
umount "$MNT/proc"
BOUND_PROC=0
umount "$MNT/boot/firmware"
MOUNTED_BOOT=0
umount "$MNT"
MOUNTED_ROOT=0

echo "== Shrinking image to minimum size =="
# The +${EXTRA_SIZE_GB}G growth is only headroom for the build (apt
# installs, the kernel swap, DKMS builds); it is reclaimed here so the
# distributed image is as small as possible to download and flash.
# cloud-init's growpart+resizefs (confirmed present and enabled in this
# image) will grow it back to fill whatever card it's flashed onto on
# first real boot, so shrinking here is safe.
e2fsck -f -y "$ROOT_LOOP"
resize2fs -M "$ROOT_LOOP"

BLOCK_COUNT=$(tune2fs -l "$ROOT_LOOP" | awk -F': *' '/^Block count:/ {print $2}')
BLOCK_SIZE=$(tune2fs -l "$ROOT_LOOP" | awk -F': *' '/^Block size:/ {print $2}')
MIN_BYTES=$((BLOCK_COUNT * BLOCK_SIZE))
SLACK_BYTES=$((500 * 1024 * 1024))
ALIGN_BYTES=$((1024 * 1024))
TARGET_BYTES=$(((MIN_BYTES + SLACK_BYTES + ALIGN_BYTES - 1) / ALIGN_BYTES * ALIGN_BYTES))

NEW_PART_SECTORS=$((TARGET_BYTES / SECTOR_SIZE))
NEW_END_SECTOR=$((ROOT_START + NEW_PART_SECTORS - 1))
NEW_TOTAL_BYTES=$(((NEW_END_SECTOR + 1) * SECTOR_SIZE))

losetup -d "$BOOT_LOOP"
BOOT_LOOP=""
losetup -d "$ROOT_LOOP"
ROOT_LOOP=""

# sfdisk, not "parted --script": parted asks for a "shrinking can cause
# data loss" confirmation that --script does not suppress, and without it
# silently skips the resize, leaving a partition table that claims more
# space than the truncated file has. The label-id line keeps the disk
# identifier, which sfdisk would otherwise regenerate at random.
sfdisk "$WORK_IMG_PATH" <<SFEOF
label: dos
label-id: $DISK_ID
unit: sectors

start=$BOOT_START, size=$BOOT_SIZE, type=c
start=$ROOT_START, size=$NEW_PART_SECTORS, type=83
SFEOF
check_disk_id

truncate -s "$NEW_TOTAL_BYTES" "$WORK_IMG_PATH"
echo "Shrunk image to $((NEW_TOTAL_BYTES / 1024 / 1024 / 1024)) GiB ($NEW_TOTAL_BYTES bytes)"

echo "== Compressing image =="
# -k keeps the uncompressed .img alongside (useful for re-flashing/
# re-inspecting without re-extracting), -f overwrites a .bz2 from a
# previous run of this same config.
pbzip2 -k -f "$WORK_IMG_PATH"
# The .bz2 must decompress to exactly the image. Its own CRCs can't show
# that: bzip2 computes them from the data as it reads it, so data that was
# already corrupted in memory gets a matching CRC.
echo "== Checking that the .bz2 decompresses to the image =="
if ! pbzip2 -dc "$WORK_IMG_PATH.bz2" | cmp - "$WORK_IMG_PATH"; then
	echo "$(basename "$WORK_IMG_PATH").bz2 does not decompress to the image" >&2
	exit 1
fi

# Copies a finished file from the build directory to the workdir with plain
# sequential writes, reads the copy back from the disk rather than from
# memory, compares it with the original and only then removes the original.
move_to_workdir() { # <source> <destination>
	dd if="$1" of="$2" bs=4M iflag=fullblock conv=fsync status=progress
	# Drops the copy's pages from the page cache, so cmp reads it back from
	# the disk.
	dd if="$2" iflag=nocache count=0 status=none
	if ! cmp "$1" "$2"; then
		echo "The copy of $(basename "$1") in $WORKDIR differs from the original in $BUILD_DIR" >&2
		exit 1
	fi
	rm -f "$1"
}
if [ "$SEPARATE_BUILD_DIR" = 1 ]; then
	echo "== Moving the finished image to $WORKDIR =="
	move_to_workdir "$WORK_IMG_PATH.bz2" "$BUILD_IMG_PATH.bz2"
	move_to_workdir "$WORK_IMG_PATH" "$BUILD_IMG_PATH"
fi
mv "$BUILD_INFO_PATH.tmp" "$BUILD_INFO_PATH"

echo "== Done. Image ready at: $BUILD_IMG_PATH =="
echo "Compressed: $BUILD_IMG_PATH.bz2"
echo "Build info: $BUILD_INFO_PATH"
echo "Flash with: sudo dd if=$BUILD_IMG_PATH of=/dev/sdX bs=1M status=progress"
