#!/bin/bash
#
# Builds the uConsole kernel as Debian packages (linux-image and
# linux-headers) from the source, patches and configuration pinned in
# source.env, then checks what it built. Runs inside the
# uconsole-kernel-builder container, started by build.sh or build.ps1:
#
#   /src    this repository's kernel/ directory, read-only
#   /build  a Docker volume with the kernel source and the build tree. It
#           is a Linux filesystem: the kernel source has file names that
#           differ only in case, which a Windows folder can't hold.
#   /out    where the packages, the logs and the build info go
#
set -euo pipefail

SRC=/src
TREE=/build/linux
OBJ=/build/obj
OUT=/out
PATCH_DIR=/tmp/patches

export ARCH=arm64
export CROSS_COMPILE=aarch64-linux-gnu-

log() { echo "== $* =="; }
fail() {
	echo "ERROR: $*" >&2
	exit 1
}

mkdir -p "$OUT"
LOG="$OUT/build.log"
: >"$LOG"
# Everything this script prints also goes to build.log. finish() waits for
# tee to write the last lines before the log is scanned.
exec 3>&1 4>&2
exec > >(tee -a "$LOG") 2>&1
TEE_PID=$!

finish() {
	local rc=$?
	exec 1>&3 2>&4 3>&- 4>&-
	wait "$TEE_PID" 2>/dev/null || true
	# OUTPUT_OWNER (uid:gid) hands the results to the calling user on Linux
	# hosts instead of leaving them root-owned.
	if [ -n "${OUTPUT_OWNER:-}" ]; then
		chown -R "$OUTPUT_OWNER" "$OUT" 2>/dev/null || true
	fi
	if [ "$rc" -ne 0 ]; then
		echo "Build failed (exit code $rc). The full log is $LOG in the output folder." >&2
	fi
	exit "$rc"
}
trap finish EXIT

# source.env may have CRLF line endings in a Windows checkout.
# shellcheck source=source.env
. <(tr -d '\r' <"$SRC/source.env")
for var in KERNEL_REPO KERNEL_COMMIT KERNEL_PATCHES KERNEL_CONFIG KERNEL_LOCALVERSION KERNEL_PKG_REVISION KERNEL_MAINTAINER RPI_UTILS_REPO RPI_UTILS_COMMIT OVERLAY_CHECKS; do
	[ -n "${!var:-}" ] || fail "$var is not set in source.env"
done
case "$KERNEL_LOCALVERSION" in
*-rpi-v8) ;;
*) fail "KERNEL_LOCALVERSION must end in -rpi-v8, or raspi-firmware won't install the kernel as kernel8.img (got $KERNEL_LOCALVERSION)" ;;
esac
maintainer_re='^([^<>]+) <([^<>[:space:]]+@[^<>[:space:]]+)>$'
[[ "$KERNEL_MAINTAINER" =~ $maintainer_re ]] ||
	fail "KERNEL_MAINTAINER must be \"Name <address>\" (got $KERNEL_MAINTAINER)"
MAINTAINER_NAME="${BASH_REMATCH[1]}"
MAINTAINER_EMAIL="${BASH_REMATCH[2]}"

fetch_source() {
	mkdir -p "$TREE"
	cd "$TREE"
	[ -d .git ] || git init -q
	if ! git cat-file -e "$KERNEL_COMMIT^{commit}" 2>/dev/null; then
		log "Fetching $KERNEL_COMMIT from $KERNEL_REPO"
		# The single-commit download is a few hundred MB in one HTTPS
		# response; a dropped connection is retried.
		local attempt
		for attempt in 1 2 3 4 5; do
			if git -c http.version=HTTP/1.1 fetch --depth 1 "$KERNEL_REPO" "$KERNEL_COMMIT"; then
				break
			fi
			[ "$attempt" -lt 5 ] || fail "could not fetch $KERNEL_COMMIT from $KERNEL_REPO"
			echo "Fetch attempt $attempt failed, retrying in 15 seconds"
			sleep 15
		done
	fi
	# Every build starts from the pinned commit without local changes.
	git -c advice.detachedHead=false checkout -q --force --detach "$KERNEL_COMMIT"
	git clean -q -f -d -x
	[ "$(git rev-parse HEAD)" = "$KERNEL_COMMIT" ] || fail "the source tree is not at $KERNEL_COMMIT"
}

apply_patches() {
	local p
	rm -rf "$PATCH_DIR"
	mkdir -p "$PATCH_DIR"
	cd "$TREE"
	for p in $KERNEL_PATCHES; do
		log "Applying $p"
		# A Windows checkout may give the patch CRLF line endings.
		tr -d '\r' <"$SRC/patches/$p" >"$PATCH_DIR/$p"
		git apply --check "$PATCH_DIR/$p"
		git apply "$PATCH_DIR/$p"
	done
	git status --short
}

configure() {
	rm -rf "$OBJ"
	mkdir -p "$OBJ"
	tr -d '\r' <"$SRC/config/$KERNEL_CONFIG" >"$OBJ/.config"
	"$TREE/scripts/config" --file "$OBJ/.config" --set-str LOCALVERSION "$KERNEL_LOCALVERSION"
	make -C "$TREE" O="$OBJ" olddefconfig
}

# The final configuration may differ from the pinned one only in
# LOCALVERSION and in what the toolchain reports about itself. Any other
# difference means the build would not produce the pinned kernel.
check_config() {
	log "Comparing the configuration with config/$KERNEL_CONFIG"
	python3 - "$OBJ/.config.pinned" "$OBJ/.config" "$OUT/config.diff" <<'PY'
import re
import sys

def load(path):
    values = {}
    with open(path, encoding="utf-8", errors="replace") as f:
        for line in f:
            line = line.rstrip("\r\n")
            m = re.match(r"^CONFIG_([A-Za-z0-9_]+)=(.*)$", line)
            if m:
                values[m.group(1)] = m.group(2)
                continue
            m = re.match(r"^# CONFIG_([A-Za-z0-9_]+) is not set$", line)
            if m:
                values[m.group(1)] = "n"
    return values

pinned, final = load(sys.argv[1]), load(sys.argv[2])
allowed = re.compile(
    r"^(LOCALVERSION|CC_VERSION_TEXT|GCC_VERSION|CLANG_VERSION|AS_VERSION"
    r"|LD_VERSION|LLD_VERSION|PAHOLE_VERSION|RUSTC_VERSION|RUSTC_LLVM_VERSION"
    r"|BINDGEN_VERSION_TEXT|CC_HAS_\w+|AS_HAS_\w+|CC_CAN_\w+|TOOLS_SUPPORT_\w+"
    r"|GCC_ASM_GOTO_OUTPUT_BROKEN)$")
changes, unexpected = [], []
for key in sorted(set(pinned) | set(final)):
    before, after = pinned.get(key, "(absent)"), final.get(key, "(absent)")
    if before != after:
        changes.append(f"{key}: {before} -> {after}")
        if not allowed.match(key):
            unexpected.append(key)
with open(sys.argv[3], "w") as f:
    f.write("".join(line + "\n" for line in changes))
for line in changes:
    print("  " + line)
if unexpected:
    print("Options changed that must not: " + ", ".join(unexpected), file=sys.stderr)
    sys.exit(1)
PY
}

build_packages() {
	local commit_epoch
	commit_epoch="$(git -C "$TREE" show -s --format=%ct HEAD)"
	# The build date in "uname -v" and in the packages is the source
	# commit's date, so the same inputs give the same version strings.
	export KBUILD_BUILD_TIMESTAMP
	KBUILD_BUILD_TIMESTAMP="$(LC_ALL=C date -u -d "@$commit_epoch")"
	export SOURCE_DATE_EPOCH="$commit_epoch"
	# Every file of the source tree carries the commit's date. The headers
	# package holds source files, and dpkg-deb sets only dates later than
	# SOURCE_DATE_EPOCH to it: without this, the package would depend on
	# when the tree was checked out.
	find "$TREE" -path "$TREE/.git" -prune -o -exec touch -h -d "@$commit_epoch" {} +
	export KBUILD_BUILD_USER=builder
	export KBUILD_BUILD_HOST=uconsole-kernel
	export KDEB_CHANGELOG_DIST=unstable
	# mkdebian makes the packages' Maintainer field "$DEBFULLNAME <$DEBEMAIL>".
	export DEBFULLNAME="$MAINTAINER_NAME"
	export DEBEMAIL="$MAINTAINER_EMAIL"
	# The Breaks field of the kernel and headers packages (patch 0004).
	export KDEB_BREAKS="${KERNEL_BREAKS:-}"
	# Short "CC file.o" lines instead of full compiler command lines, so the
	# log's warnings stand out.
	export KBUILD_VERBOSE=0
	rm -f /build/*.deb /build/*.buildinfo /build/*.changes
	# LOCALVERSION set (to nothing) keeps setlocalversion from appending
	# "+" for a source tree that isn't at a release tag. The release must
	# end in -rpi-v8 exactly.
	make -C "$TREE" O="$OBJ" LOCALVERSION= \
		KDEB_PKGVERSION="$PKGVER" KDEB_COMPRESS=xz \
		-j"$JOBS" bindeb-pkg
}

# Every kernel version is a package of its own name, which apt installs
# as an upgrade only when an installed package depends on it. The meta
# packages linux-image-uconsole-rpi-v8 and linux-headers-uconsole-rpi-v8
# depend on this build's kernel and headers, so each new build of them
# brings the new kernel along. Their documentation is the kernel package's.
build_meta_packages() {
	local kind name target dir description
	for kind in image headers; do
		name="linux-$kind$KERNEL_LOCALVERSION"
		target="$OUT/linux-$kind-${RELEASE}_${PKGVER}_arm64.deb"
		case "$kind" in
		image)
			description="Linux kernel for the ClockworkPi uConsole CM4 (meta package)
 Depends on the newest uConsole CM4 kernel, so that apt installs a new
 kernel version as an upgrade."
			;;
		headers)
			description="Header files for the uConsole CM4 kernel (meta package)
 Depends on the header files of the newest uConsole CM4 kernel, so that
 DKMS builds modules for each new kernel version."
			;;
		esac
		dir="$(mktemp -d)"
		# The package root becomes "/" on install; mktemp makes it 0700.
		chmod 0755 "$dir"
		mkdir -p "$dir/DEBIAN" "$dir/usr/share/doc/$name"
		dpkg-deb --fsys-tarfile "$target" |
			tar -x -C "$dir/usr/share/doc/$name" --strip-components=5 \
				"./usr/share/doc/linux-$kind-$RELEASE/copyright" \
				"./usr/share/doc/linux-$kind-$RELEASE/changelog.Debian.gz"
		cat >"$dir/DEBIAN/control" <<EOF
Package: $name
Version: $PKGVER
Architecture: arm64
Maintainer: $(dpkg-deb -f "$target" Maintainer)
Section: kernel
Priority: optional
Depends: linux-$kind-$RELEASE (= $PKGVER)
Description: $description
EOF
		find "$dir" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
		dpkg-deb --root-owner-group -Zxz --build "$dir" "$OUT/${name}_${PKGVER}_arm64.deb"
		rm -rf "$dir"
	done
}

# The kernel and headers packages carry KERNEL_BREAKS as their Breaks
# field, exactly; without it they have none.
check_breaks() { # <package file>
	local breaks
	breaks="$(dpkg-deb -f "$1" Breaks)"
	[ "$breaks" = "${KERNEL_BREAKS:-}" ] ||
		fail "$(basename "$1") has Breaks '$breaks', expected '${KERNEL_BREAKS:-}' from source.env"
	echo "  Breaks: ${breaks:-(none)}"
}

# Checks the packages against what raspi-firmware's kernel hook and DKMS
# on the uConsole need.
verify_packages() {
	local image="$OUT/linux-image-${RELEASE}_${PKGVER}_arm64.deb"
	local headers="$OUT/linux-headers-${RELEASE}_${PKGVER}_arm64.deb"
	local list links path tmp prog kind banner trailer expected meta depends target pkg maintainer undated
	[ -f "$image" ] || fail "missing $(basename "$image")"
	[ -f "$headers" ] || fail "missing $(basename "$headers")"
	# Each package is listed or unpacked completely before it is searched:
	# grep -q ending a pipe early would fail the pipe under pipefail.
	tmp="$(mktemp -d)"

	log "Checking $(basename "$image")"
	check_breaks "$image"
	list="$(dpkg-deb -c "$image" | awk '{print $6}')"
	for path in \
		"./boot/vmlinuz-$RELEASE" \
		"./boot/config-$RELEASE" \
		"./usr/lib/linux-image-$RELEASE/broadcom/bcm2711-rpi-cm4.dtb" \
		"./usr/lib/linux-image-$RELEASE/overlays/README" \
		"./usr/lib/linux-image-$RELEASE/overlays/clockworkpi-uconsole.dtbo" \
		"./usr/lib/linux-image-$RELEASE/overlays/vc4-kms-v3d-pi4.dtbo" \
		"./usr/lib/linux-image-$RELEASE/overlays/audremap.dtbo" \
		"./usr/lib/linux-image-$RELEASE/overlays/dwc2.dtbo" \
		"./lib/modules/$RELEASE/kernel/drivers/gpu/drm/panel/panel-cwu50.ko.xz" \
		"./lib/modules/$RELEASE/kernel/drivers/video/backlight/ocp8178_bl.ko.xz" \
		"./lib/modules/$RELEASE/kernel/drivers/power/supply/axp20x_battery.ko.xz" \
		"./lib/modules/$RELEASE/kernel/drivers/power/supply/adc-battery-helper.ko.xz"; do
		grep -qxF "$path" <<<"$list" || fail "$(basename "$image") has no $path"
	done
	dpkg-deb -x "$image" "$tmp/image"
	gzip -dc "$tmp/image/boot/vmlinuz-$RELEASE" >"$tmp/Image"
	banner="$(grep -a -o "Linux version $RELEASE ([^)]*)[^%]*" "$tmp/Image" | head -n 1 || true)"
	[ -n "$banner" ] || fail "vmlinuz-$RELEASE does not report kernel release $RELEASE"
	echo "  vmlinuz reports: $banner"
	# The changelog ends with the maintainer and a date from
	# SOURCE_DATE_EPOCH, the source commit's date (patch 0003), so the same
	# inputs give the same packages.
	trailer="$(gzip -dc "$tmp/image/usr/share/doc/linux-image-$RELEASE/changelog.Debian.gz" | grep '^ -- ' || true)"
	expected=" -- $KERNEL_MAINTAINER  $(date -R -d "@$SOURCE_DATE_EPOCH")"
	[ "$trailer" = "$expected" ] ||
		fail "the package changelog ends with '$trailer', expected '$expected'"
	echo "  changelog:$trailer"

	log "Checking $(basename "$headers")"
	check_breaks "$headers"
	list="$(dpkg-deb -c "$headers" | awk '{print $6}')"
	# External module builds read the configuration from
	# include/config/auto.conf; the full .config is in linux-image as
	# /boot/config-<release>.
	for path in Makefile Module.symvers include/config/auto.conf include/generated/autoconf.h scripts/basic/fixdep scripts/mod/modpost; do
		grep -qxF "./usr/src/linux-headers-$RELEASE/$path" <<<"$list" ||
			fail "$(basename "$headers") has no /usr/src/linux-headers-$RELEASE/$path"
	done
	links="$(dpkg-deb -c "$headers" | awk '$1 ~ /^l/ {print $6, $7, $8}')"
	grep -qxF "./lib/modules/$RELEASE/build -> /usr/src/linux-headers-$RELEASE" <<<"$links" ||
		fail "$(basename "$headers") has no /lib/modules/$RELEASE/build link to its headers"
	# DKMS runs these helper programs on the uConsole, so they must be
	# arm64 programs even though the kernel is cross-compiled.
	dpkg-deb -x "$headers" "$tmp/headers"
	for prog in scripts/basic/fixdep scripts/mod/modpost; do
		kind="$(file -b "$tmp/headers/usr/src/linux-headers-$RELEASE/$prog")"
		echo "  $prog: $kind"
		grep -q 'ARM aarch64' <<<"$kind" || fail "$prog in the headers package is not an arm64 program"
	done
	rm -rf "$tmp"

	# Each meta package depends on exactly the package and version this
	# build made, as that package's own control fields name it.
	for kind in image headers; do
		meta="$OUT/linux-$kind${KERNEL_LOCALVERSION}_${PKGVER}_arm64.deb"
		target="$OUT/linux-$kind-${RELEASE}_${PKGVER}_arm64.deb"
		log "Checking $(basename "$meta")"
		[ -f "$meta" ] || fail "missing $(basename "$meta")"
		depends="$(dpkg-deb -f "$meta" Depends)"
		[ "$depends" = "$(dpkg-deb -f "$target" Package) (= $(dpkg-deb -f "$target" Version))" ] ||
			fail "$(basename "$meta") depends on '$depends', not on $(basename "$target")"
		echo "  Depends: $depends"
		[ -z "$(dpkg-deb -f "$meta" Breaks)" ] ||
			fail "$(basename "$meta") has a Breaks field; the package it depends on carries it"
	done

	log "Checking the maintainer and the file dates of every package"
	expected="$(date -u -d "@$SOURCE_DATE_EPOCH" '+%Y-%m-%d %H:%M:%S')"
	for pkg in "$OUT"/*.deb; do
		maintainer="$(dpkg-deb -f "$pkg" Maintainer)"
		[ "$maintainer" = "$KERNEL_MAINTAINER" ] ||
			fail "$(basename "$pkg") has Maintainer '$maintainer', expected '$KERNEL_MAINTAINER' from source.env"
		# Every file is dated from the source commit, so the packages do not
		# depend on when the tree was checked out or the build ran.
		undated="$(dpkg-deb --fsys-tarfile "$pkg" | TZ=UTC tar -tv --full-time |
			awk -v date="$expected" '$4 " " $5 != date' | wc -l)"
		[ "$undated" -eq 0 ] ||
			fail "$(basename "$pkg") has $undated files not dated $expected, the source commit's date"
	done
	echo "  Maintainer: $KERNEL_MAINTAINER"
	echo "  Every file dated $expected"
}

# Patch 0002: building an external module warns about the compiler only
# when its GCC major version differs from the kernel's. Checked with Kali's
# native gcc (the cross compiler's release under another program name) and
# with stand-ins for GCC 16.9.9 and GCC 15.2.0, which answer the version
# query and scripts/cc-version.sh's preprocessor probe as those releases
# would. The make output stays out of the build log, whose warnings are
# reviewed.
verify_compiler_check() {
	local tmp version entry cc expected out got
	tmp="$(mktemp -d)"
	mkdir "$tmp/module"
	for version in 16.9.9 15.2.0; do
		cat >"$tmp/gcc-$version" <<-EOF
			#!/bin/sh
			case " \$* " in
			*" --version "*) echo "gcc (Test $version-1) $version" ;;
			*) echo "GCC ${version//./ }" ;;
			esac
		EOF
		chmod +x "$tmp/gcc-$version"
	done
	log "Checking which compilers an external module build objects to"
	for entry in "gcc silent" "$tmp/gcc-16.9.9 silent" "$tmp/gcc-15.2.0 objects"; do
		expected="${entry##* }"
		cc="${entry% *}"
		out="$(make -s -C "$TREE" O="$OBJ" M="$tmp/module" CC="$cc" prepare 2>&1)" ||
			fail "make prepare for an external module with CC=$cc failed"
		if grep -q 'the compiler differs' <<<"$out"; then got=objects; else got=silent; fi
		echo "  $("$cc" --version | head -n 1): $got"
		[ "$got" = "$expected" ] ||
			fail "an external module build with $cc is $got about the compiler; expected: $expected"
	done
	rm -rf "$tmp"
}

# Patch 0005: building an external module warns about pahole only where
# modules get BTF, which is all a module build runs pahole for. Checked
# without pahole, as on a uConsole, and with a stand-in that answers the
# version query as pahole 9.99, which built no kernel. This kernel's
# modules get no BTF; CONFIG_DEBUG_INFO_BTF_MODULES on make's command line
# stands for a kernel whose modules do: for it the build objects to
# pahole 9.99 and not to the pahole of this build. The make output stays
# out of the build log, whose warnings are reviewed.
verify_pahole_check() {
	local tmp label pahole btf expected out got
	tmp="$(mktemp -d)"
	mkdir "$tmp/module"
	printf '#!/bin/sh\necho v9.99\n' >"$tmp/pahole-9.99"
	chmod +x "$tmp/pahole-9.99"
	log "Checking which pahole an external module build objects to"
	while IFS='|' read -r label pahole btf expected; do
		out="$(make -s -C "$TREE" O="$OBJ" M="$tmp/module" PAHOLE="$pahole" \
			${btf:+CONFIG_DEBUG_INFO_BTF_MODULES=y} prepare 2>&1 </dev/null)" ||
			fail "make prepare for an external module with PAHOLE=$pahole failed"
		if grep -q 'pahole version differs' <<<"$out"; then got=objects; else got=silent; fi
		echo "  $label: $got"
		[ "$got" = "$expected" ] ||
			fail "an external module build with $label is $got about pahole; expected: $expected"
	done <<-EOF
		no pahole|$tmp/none||silent
		pahole 9.99|$tmp/pahole-9.99||silent
		pahole 9.99, for modules with BTF|$tmp/pahole-9.99|y|objects
		the build's pahole, for modules with BTF|pahole|y|silent
	EOF
	rm -rf "$tmp"
}

# The overlays merged into the device trees with Raspberry Pi's dtmerge:
# see check-overlays.sh and OVERLAY_CHECKS in source.env. dtmerge is built
# in the volume and reused.
verify_overlays() {
	log "Applying the overlays with dtmerge"
	RPI_UTILS_REPO="$RPI_UTILS_REPO" RPI_UTILS_COMMIT="$RPI_UTILS_COMMIT" OVERLAY_CHECKS="$OVERLAY_CHECKS" \
		bash <(tr -d '\r' <"$SRC/check-overlays.sh") \
		"$OUT/linux-image-${RELEASE}_${PKGVER}_arm64.deb" /build/overlay-check
}

write_buildinfo() {
	local p
	{
		echo "Kernel release: $RELEASE"
		echo "Package version: $PKGVER"
		echo "Source: $KERNEL_REPO $KERNEL_COMMIT"
		echo "Patches:"
		for p in $KERNEL_PATCHES; do
			echo "  $(sha256sum "$PATCH_DIR/$p" | cut -d' ' -f1)  $p"
		done
		echo "Configuration: $(sha256sum "$OBJ/.config.pinned" | cut -d' ' -f1)  $KERNEL_CONFIG"
		echo "Breaks: ${KERNEL_BREAKS:-(none)}"
		echo "Maintainer: $KERNEL_MAINTAINER"
		echo "Compiler: $("${CROSS_COMPILE}gcc" --version | head -n1)"
		echo "Overlays checked with dtmerge from: $RPI_UTILS_REPO $RPI_UTILS_COMMIT"
		echo "Built from: ${BUILD_COMMIT:-unknown}"
		echo "Built at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
		echo "Packages:"
		(cd "$OUT" && sha256sum -- *.deb | sed 's/^/  /')
	} >"$OUT/BUILDINFO"
	(cd "$OUT" && sha256sum -- *.deb >SHA256SUMS)
}

log "Kernel source $KERNEL_REPO at $KERNEL_COMMIT"
fetch_source
apply_patches

log "Configuring from config/$KERNEL_CONFIG with LOCALVERSION=$KERNEL_LOCALVERSION"
configure
tr -d '\r' <"$SRC/config/$KERNEL_CONFIG" >"$OBJ/.config.pinned"
check_config

# kernelrelease reads include/config/auto.conf, which syncconfig writes.
make -s -C "$TREE" O="$OBJ" LOCALVERSION= syncconfig
VERSION="$(make -s -C "$TREE" O="$OBJ" kernelversion)"
RELEASE="$(make -s -C "$TREE" O="$OBJ" LOCALVERSION= kernelrelease)"
PKGVER="$VERSION-$KERNEL_PKG_REVISION"
[ "$RELEASE" = "$VERSION$KERNEL_LOCALVERSION" ] ||
	fail "kernel release is $RELEASE, expected $VERSION$KERNEL_LOCALVERSION"

# One compiler job per CPU, but no more than the memory allows: about
# 350 MiB per job. Four jobs build this kernel within 1.3 GiB of available
# memory, so this leaves room for larger compilation units and the final
# link in a small Docker VM. JOBS from the environment overrides it.
MEM_AVAILABLE_MIB=$(($(awk '/^MemAvailable:/ {print $2}' /proc/meminfo) / 1024))
if [ -z "${JOBS:-}" ]; then
	JOBS=$((MEM_AVAILABLE_MIB / 350))
	[ "$JOBS" -ge 1 ] || JOBS=1
	[ "$JOBS" -le "$(nproc)" ] || JOBS="$(nproc)"
fi
log "Building $RELEASE, package version $PKGVER, with $JOBS jobs ($(nproc) CPUs, $MEM_AVAILABLE_MIB MiB memory available)"
build_packages

log "Collecting the packages"
rm -f "$OUT"/*.deb "$OUT/SHA256SUMS" "$OUT/BUILDINFO"
cp /build/*.deb "$OUT/"
build_meta_packages
ls -l "$OUT"/*.deb

verify_packages
verify_compiler_check
verify_pahole_check
verify_overlays
write_buildinfo

log "Done: $RELEASE"
cat "$OUT/BUILDINFO"

# Every warning or error line of the build, for review.
exec 1>&3 2>&4
wait "$TEE_PID" 2>/dev/null || true
grep -n -i -E '(warning|error)( \(|:)' "$LOG" >"$OUT/warnings.txt" || true
count="$(wc -l <"$OUT/warnings.txt")"
if [ "$count" -eq 0 ]; then
	echo "The build log has no warning or error lines."
else
	echo "The build log has $count warning or error lines, listed in warnings.txt. Review them:"
	head -n 50 "$OUT/warnings.txt"
fi
