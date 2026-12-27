#!/bin/bash
#
# Builds the uConsole's support packages: pinctrl from Raspberry Pi's
# utils at the commit that pinctrl/source.env pins, brcmfmac-nexmon-dkms
# from Kali's packaging of the nexmon Wi-Fi driver at the commit that
# brcmfmac-nexmon-dkms/source.env pins, with the patches there,
# uconsole-wifi-firmware from the vendor's Wi-Fi firmware and nexmon's
# changes at the commit that uconsole-wifi-firmware/source.env pins, and
# uconsole-audio, uconsole-check, uconsole-defaults and uconsole-encrypt
# from their folders here. Runs in the
# uconsole-packages-builder container,
# an arm64 Kali, started by build.ps1 or build.sh, with:
#   /src   this directory (packages/), read-only
#   /out   where the packages, their build info and the logs go
#
# Each package is built twice, in two folders, and both builds have to
# give the same package byte for byte. Then the packages are checked:
# their control fields and files, pinctrl run on the CPU it is built for,
# the nexmon driver built for the builder's Kali kernel headers, the Wi-Fi
# firmware against the vendor's files, with frames sent through it in an
# emulator, and with Kali's firmware-nexmon, uconsole-audio's switching
# script against a stand-in pinctrl, uconsole-check against the test
# systems of its tests, uconsole-defaults with xfconf's own settings
# service, and uconsole-encrypt's command against the test systems of its
# tests and its initramfs hook against stand-in hook functions. The
# encryption itself, and the unlocking with a security key, which need
# loop devices and device-mapper, are tested by the wrappers in a
# privileged container of their own (uconsole-encrypt/tests).
set -euo pipefail

SRC=/src
OUT=/out
WORK=/build
PACKAGES=(pinctrl brcmfmac-nexmon-dkms uconsole-audio uconsole-check uconsole-defaults uconsole-encrypt
	uconsole-wifi-firmware)
# Packages that apt users see carry this address, not a private one.
MAINTAINER="Gabor Somogyi <18561820+gaborgsomogyi@users.noreply.github.com>"

log() { echo "== $* =="; }
fail() {
	echo "ERROR: $*" >&2
	exit 1
}
expect() { # <what> <expected> <actual>
	if [ "$2" != "$3" ]; then
		echo "FAIL: $1"
		echo "expected:"
		sed 's/^/  /' <<<"${2:-(none)}"
		echo "got:"
		sed 's/^/  /' <<<"${3:-(none)}"
		exit 1
	fi
	echo "$1: as expected"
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

# The packaging goes into the packages as it is, so line endings matter:
# .gitattributes keeps these files LF in every checkout.
if grep -r -l -I $'\r' "$SRC/pinctrl" "$SRC/uconsole-audio" "$SRC/uconsole-check" "$SRC/uconsole-defaults" \
	"$SRC/uconsole-encrypt" "$SRC/uconsole-wifi-firmware"; then
	fail "the files above have CRLF line endings; check them out again with the repository's .gitattributes"
fi

# shellcheck source=pinctrl/source.env
. "$SRC/pinctrl/source.env"
[[ "${PINCTRL_REPO:-}" == https://* ]] || fail "PINCTRL_REPO in pinctrl/source.env is not an https URL"
[[ "${PINCTRL_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]] || fail "PINCTRL_COMMIT in pinctrl/source.env is not a full commit id"

# shellcheck source=brcmfmac-nexmon-dkms/source.env
. "$SRC/brcmfmac-nexmon-dkms/source.env"
[[ "${NEXMON_REPO:-}" == https://* ]] || fail "NEXMON_REPO in brcmfmac-nexmon-dkms/source.env is not an https URL"
[[ "${NEXMON_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]] || fail "NEXMON_COMMIT in brcmfmac-nexmon-dkms/source.env is not a full commit id"

# shellcheck source=uconsole-wifi-firmware/source.env
. "$SRC/uconsole-wifi-firmware/source.env"
[[ "${WIFI_FIRMWARE_REPO:-}" == https://* ]] ||
	fail "WIFI_FIRMWARE_REPO in uconsole-wifi-firmware/source.env is not an https URL"
[[ "${WIFI_FIRMWARE_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]] ||
	fail "WIFI_FIRMWARE_COMMIT in uconsole-wifi-firmware/source.env is not a full commit id"

# Kali's packaging of the nexmon driver, with the patches on top. Its
# debian folder, with the changelog, comes from there.
log "brcmfmac-nexmon-dkms source: $NEXMON_REPO at $NEXMON_COMMIT"
rm -rf "$WORK/nexmon"
git init -q "$WORK/nexmon"
git -C "$WORK/nexmon" fetch -q --depth 1 "$NEXMON_REPO" "$NEXMON_COMMIT"
git -C "$WORK/nexmon" -c advice.detachedHead=false checkout -q FETCH_HEAD
expect "Checked-out commit" "$NEXMON_COMMIT" "$(git -C "$WORK/nexmon" rev-parse HEAD)"
for p in $NEXMON_PATCHES; do
	log "Applying $p"
	tr -d '\r' <"$SRC/brcmfmac-nexmon-dkms/patches/$p" | git -C "$WORK/nexmon" apply --whitespace=nowarn -
done

# The source of the Wi-Fi firmware. The repository holds the firmware of
# many chips, 1.4 GB: only the files of this one are fetched.
log "uconsole-wifi-firmware source: $WIFI_FIRMWARE_REPO at $WIFI_FIRMWARE_COMMIT"
rm -rf "$WORK/wifi"
git init -q "$WORK/wifi"
git -C "$WORK/wifi" remote add origin "$WIFI_FIRMWARE_REPO"
git -C "$WORK/wifi" fetch -q --depth 1 --filter=blob:none origin "$WIFI_FIRMWARE_COMMIT"
read -r -a WIFI_PATHS <<<"$WIFI_FIRMWARE_PATHS"
git -C "$WORK/wifi" sparse-checkout set --no-cone "${WIFI_PATHS[@]/#//}"
git -C "$WORK/wifi" -c advice.detachedHead=false checkout -q FETCH_HEAD
expect "Checked-out commit" "$WIFI_FIRMWARE_COMMIT" "$(git -C "$WORK/wifi" rev-parse HEAD)"
for p in $WIFI_FIRMWARE_PATCHES; do
	log "Applying $p"
	tr -d '\r' <"$SRC/uconsole-wifi-firmware/patches/$p" | git -C "$WORK/wifi" apply --whitespace=nowarn -
done

changelog_of() { # <package>: its debian/changelog
	if [ "$1" = brcmfmac-nexmon-dkms ]; then
		echo "$WORK/nexmon/debian/changelog"
	else
		echo "$SRC/$1/debian/changelog"
	fi
}
version_of() { dpkg-parsechangelog -l "$(changelog_of "$1")" -S Version; }
PINCTRL_VERSION="$(version_of pinctrl)"
NEXMON_VERSION="$(version_of brcmfmac-nexmon-dkms)"
AUDIO_VERSION="$(version_of uconsole-audio)"
CHECK_VERSION="$(version_of uconsole-check)"
DEFAULTS_VERSION="$(version_of uconsole-defaults)"
ENCRYPT_VERSION="$(version_of uconsole-encrypt)"
WIFI_VERSION="$(version_of uconsole-wifi-firmware)"
# dpkg-buildpackage takes SOURCE_DATE_EPOCH from the changelog's date, and
# dpkg-deb sets every file dated later to it. Files dated earlier keep their
# date, so a changelog dated after the build leaves the build's own times
# in the package, and no two builds are the same.
for pkg in "${PACKAGES[@]}"; do
	[ "$(dpkg-parsechangelog -l "$(changelog_of "$pkg")" -S Timestamp)" -le "$(date +%s)" ] ||
		fail "the debian/changelog entry of $pkg is dated in the future: $(dpkg-parsechangelog -l "$(changelog_of "$pkg")" -S Date)"
done

log "pinctrl source: $PINCTRL_REPO at $PINCTRL_COMMIT"
rm -rf "$WORK/utils"
git init -q "$WORK/utils"
git -C "$WORK/utils" fetch -q --depth 1 "$PINCTRL_REPO" "$PINCTRL_COMMIT"
git -C "$WORK/utils" -c advice.detachedHead=false checkout -q FETCH_HEAD
expect "Checked-out commit" "$PINCTRL_COMMIT" "$(git -C "$WORK/utils" rev-parse HEAD)"
COMMIT_DATE="$(TZ=UTC git -C "$WORK/utils" show -s --format=%cd --date=format-local:%Y%m%d HEAD)"
expect "pinctrl's upstream version, the date of its commit" "$COMMIT_DATE" "${PINCTRL_VERSION%-*}"
CHANGES="$(dpkg-parsechangelog -l "$SRC/pinctrl/debian/changelog" -S Changes | tr -d ' \n')"
[[ "$CHANGES" == *"$PINCTRL_COMMIT"* ]] || fail "debian/changelog of pinctrl names another commit than $PINCTRL_COMMIT"

CHANGES="$(dpkg-parsechangelog -l "$SRC/uconsole-wifi-firmware/debian/changelog" -S Changes | tr -d ' \n')"
[[ "$CHANGES" == *"$WIFI_FIRMWARE_COMMIT"* ]] ||
	fail "debian/changelog of uconsole-wifi-firmware names another commit than $WIFI_FIRMWARE_COMMIT"

# Files from a Windows checkout reach the container with every mode bit
# set, and debhelper runs a config file that is executable, so the files
# taken from /src get the modes a Linux checkout gives them.
copy_from_src() { # <folder in /src> <destination>
	cp -r "$1/." "$2/"
	find "$2" -type d -exec chmod 0755 {} +
	find "$2" -type f -exec chmod 0644 {} +
}

source_tree() { # <package> <folder>: the package's source with its packaging
	case "$1" in
	pinctrl)
		git -C "$WORK/utils" archive --format=tar HEAD | tar -x -C "$2"
		mkdir "$2/debian"
		copy_from_src "$SRC/pinctrl/debian" "$2/debian"
		;;
	brcmfmac-nexmon-dkms)
		tar -C "$WORK/nexmon" --exclude=.git -c . | tar -x -C "$2"
		find "$2" -type d -exec chmod 0755 {} +
		find "$2" -type f -exec chmod 0644 {} +
		;;
	uconsole-audio | uconsole-check | uconsole-defaults | uconsole-encrypt)
		copy_from_src "$SRC/$1" "$2"
		;;
	uconsole-wifi-firmware)
		tar -C "$WORK/wifi" --exclude=.git -c . | tar -x -C "$2"
		echo "$WIFI_FIRMWARE_COMMIT" >"$2/COMMIT"
		mkdir "$2/debian"
		copy_from_src "$SRC/uconsole-wifi-firmware/debian" "$2/debian"
		;;
	esac
	chmod 0755 "$2/debian/rules"
}

build_round() { # <folder>: builds every package in a folder of its own
	local pkg
	for pkg in "${PACKAGES[@]}"; do
		mkdir -p "$1/$pkg"
		source_tree "$pkg" "$1/$pkg"
		log "Building $pkg in $1"
		# noddebs: no separate debug symbol packages; the binaries are
		# stripped as usual.
		if ! (cd "$1/$pkg" && DEB_BUILD_OPTIONS=noddebs dpkg-buildpackage -b -us -uc); then
			fail "building $pkg failed"
		fi
	done
}

rm -rf "$WORK/a" "$WORK/b"
build_round "$WORK/a"
build_round "$WORK/b"

log "Comparing the two builds"
EXPECTED_DEBS="$(printf '%s\n' "brcmfmac-nexmon-dkms_${NEXMON_VERSION}_all.deb" \
	"pinctrl_${PINCTRL_VERSION}_arm64.deb" "uconsole-audio_${AUDIO_VERSION}_all.deb" \
	"uconsole-check_${CHECK_VERSION}_all.deb" "uconsole-defaults_${DEFAULTS_VERSION}_all.deb" \
	"uconsole-encrypt_${ENCRYPT_VERSION}_all.deb" "uconsole-wifi-firmware_${WIFI_VERSION}_all.deb")"
expect "Packages of the first build" "$EXPECTED_DEBS" "$(cd "$WORK/a" && ls -- *.deb)"
expect "Packages of the second build" "$EXPECTED_DEBS" "$(cd "$WORK/b" && ls -- *.deb)"
for deb in $EXPECTED_DEBS; do
	if ! cmp "$WORK/a/$deb" "$WORK/b/$deb"; then
		for r in a b; do
			echo "-- $deb of $WORK/$r:"
			dpkg-deb --ctrl-tarfile "$WORK/$r/$deb" | tar -tv --full-time
			dpkg-deb --fsys-tarfile "$WORK/$r/$deb" | tar -tv --full-time
		done
		fail "the two builds of $deb differ; their file lists are above"
	fi
done
echo "Both builds gave the same packages, byte for byte"

PINCTRL_DEB="$WORK/a/pinctrl_${PINCTRL_VERSION}_arm64.deb"
AUDIO_DEB="$WORK/a/uconsole-audio_${AUDIO_VERSION}_all.deb"
CHECK_DEB="$WORK/a/uconsole-check_${CHECK_VERSION}_all.deb"
DEFAULTS_DEB="$WORK/a/uconsole-defaults_${DEFAULTS_VERSION}_all.deb"
ENCRYPT_DEB="$WORK/a/uconsole-encrypt_${ENCRYPT_VERSION}_all.deb"
WIFI_DEB="$WORK/a/uconsole-wifi-firmware_${WIFI_VERSION}_all.deb"
contents() { # <package>: "<mode> <owner> <path>" of each file, by path
	dpkg-deb -c "$1" | awk '{print $1, $2, $6}' | LC_ALL=C sort -k3
}
dependencies() { # <package>: the names its Depends field names
	dpkg-deb -f "$1" Depends | tr ',' '\n' | sed -E 's/\(.*\)//; s/ //g' | sed '/^$/d' | sort
}

log "Checking pinctrl"
expect "pinctrl's control fields" \
	"$(printf '%s\n' "Package: pinctrl" "Version: $PINCTRL_VERSION" "Architecture: arm64" "Maintainer: $MAINTAINER")" \
	"$(dpkg-deb -f "$PINCTRL_DEB" Package Version Architecture Maintainer)"
expect "pinctrl's dependencies" "libc6" "$(dependencies "$PINCTRL_DEB")"
expect "pinctrl's files" "$(cat <<'EOF'
drwxr-xr-x root/root ./
drwxr-xr-x root/root ./usr/
drwxr-xr-x root/root ./usr/bin/
-rwxr-xr-x root/root ./usr/bin/pinctrl
drwxr-xr-x root/root ./usr/share/
drwxr-xr-x root/root ./usr/share/bash-completion/
drwxr-xr-x root/root ./usr/share/bash-completion/completions/
-rw-r--r-- root/root ./usr/share/bash-completion/completions/pinctrl
drwxr-xr-x root/root ./usr/share/doc/
drwxr-xr-x root/root ./usr/share/doc/pinctrl/
-rw-r--r-- root/root ./usr/share/doc/pinctrl/changelog.Debian.gz
-rw-r--r-- root/root ./usr/share/doc/pinctrl/copyright
EOF
)" "$(contents "$PINCTRL_DEB")"
X="$(mktemp -d)"
dpkg-deb -x "$PINCTRL_DEB" "$X"
expect "pinctrl's machine" "AArch64" "$(readelf -h "$X/usr/bin/pinctrl" | sed -n 's/^ *Machine: *//p')"
# Both libraries come from libc6. On arm64 the stack protector's guard
# value lives in the dynamic linker, so a binary built with the stack
# protector loads the dynamic linker by name too.
expect "Libraries pinctrl loads" "$(printf '%s\n' libc.so.6 ld-linux-aarch64.so.1)" \
	"$(readelf -d "$X/usr/bin/pinctrl" | sed -n 's/.*(NEEDED).*Shared library: \[\(.*\)\]/\1/p')"
# Debian's build flags with hardening=+all reach the binary: a position
# independent executable whose relocations are bound at start and then
# read-only, with the stack protector and the checked libc functions of
# _FORTIFY_SOURCE, which only an optimized build calls.
expect "pinctrl's ELF type" "DYN (Position-Independent Executable file)" \
	"$(readelf -h "$X/usr/bin/pinctrl" | sed -n 's/^ *Type: *//p')"
expect "pinctrl's dynamic flags" "$(printf '%s\n' "BIND_NOW" "Flags: NOW PIE")" \
	"$(readelf -d "$X/usr/bin/pinctrl" | sed -n -E 's/.*\((FLAGS|FLAGS_1)\) +//p')"
SEGMENTS="$(readelf -l -W "$X/usr/bin/pinctrl")"
grep -q -w GNU_RELRO <<<"$SEGMENTS" || fail "pinctrl has no GNU_RELRO segment"
echo "pinctrl has a GNU_RELRO segment"
expect "Hardening symbols pinctrl uses" "$(printf '%s\n' __printf_chk __stack_chk_fail __stack_chk_guard)" \
	"$(readelf --dyn-syms -W "$X/usr/bin/pinctrl" | awk '{sub(/@.*/, "", $8); print $8}' |
		grep -x -E '__printf_chk|__stack_chk_fail|__stack_chk_guard' | sort -u)"
# The alternate functions of a named chip come from pinctrl's own tables,
# without GPIO hardware: GPIO 10 and 11 switch the sound, 15 and 24 the 4G
# extension. The names are those of the BCM2711 datasheet's function
# table, as pinctrl spells them.
expect "pinctrl -c bcm2711 funcs 10,11,15,24, run on arm64" "$(cat <<'EOF'
10, GPIO10, SPI0_MOSI, SD2, DPI_D6, I2CSL_SDA_MOSI, CTS4, SDA5
11, GPIO11, SPI0_SCLK, SD3, DPI_D7, I2CSL_SCL_SCLK, RTS4, SCL5
15, GPIO15, RXD0, SD7, DPI_D11, SPI5_SCLK, RTS5, RXD1
24, GPIO24, SD0_DAT0, SD16, DPI_D20, SD1_DAT0, ARM_TDO, SPI3_CE1_N
EOF
)" "$("$X/usr/bin/pinctrl" -c bcm2711 funcs 10,11,15,24)"
rm -rf "$X"

log "Checking brcmfmac-nexmon-dkms"
NEXMON_DEB="$WORK/a/brcmfmac-nexmon-dkms_${NEXMON_VERSION}_all.deb"
expect "brcmfmac-nexmon-dkms's version" "6.12.5+uconsole2" "$NEXMON_VERSION"
expect "brcmfmac-nexmon-dkms's control fields" \
	"$(printf '%s\n' "Package: brcmfmac-nexmon-dkms" "Version: $NEXMON_VERSION" "Architecture: all" "Maintainer: $MAINTAINER")" \
	"$(dpkg-deb -f "$NEXMON_DEB" Package Version Architecture Maintainer)"
expect "brcmfmac-nexmon-dkms's dependencies" "dkms" "$(dependencies "$NEXMON_DEB")"
X="$(mktemp -d)"
dpkg-deb -x "$NEXMON_DEB" "$X"
NEXMON_SRC="$X/usr/src/brcmfmac-nexmon-$NEXMON_VERSION"
expect "The DKMS module's version" "PACKAGE_VERSION=\"$NEXMON_VERSION\"" "$(grep '^PACKAGE_VERSION=' "$NEXMON_SRC/dkms.conf")"
# The packaged source is the patched one, file by file.
(cd "$WORK/nexmon" && find . -path ./.git -prune -o -path ./debian -prune -o -type f \( -name '*.c' -o -name '*.h' -o -name Makefile -o -name Kconfig \) -print |
	LC_ALL=C sort | xargs sha256sum) >"$X/expected.sums"
(cd "$NEXMON_SRC" && sha256sum -c --quiet "$X/expected.sums") || fail "the packaged nexmon source differs from the patched one"
echo "The packaged source is the patched one: $(wc -l <"$X/expected.sums") files"
# The driver sets the Wi-Fi firmware up each time it has loaded it. The
# function that does it runs here against a stand-in for the firmware.
mkdir "$X/start-up"
{
	grep -hE '^#define[[:space:]]+BRCMF_(DCMD_SMLEN|RRM_CAP_LEN|C_GET_REVINFO|C_SET_SCAN_[A-Z_]+|DEFAULT_SCAN_[A-Z_]+)[[:space:]]' \
		"$NEXMON_SRC/core.h" "$NEXMON_SRC/fwil.h" "$NEXMON_SRC/common.c"
	sed -n '/^struct brcmf_rev_info {/,/^};/p' "$NEXMON_SRC/core.h"
	sed -n '/^struct brcmf_rev_info_le {/,/^};/p' "$NEXMON_SRC/fwil_types.h"
} >"$X/start-up/definitions.h"
sed -n '/^int brcmf_c_preinit_dcmds(/,/^}/p' "$NEXMON_SRC/common.c" >"$X/start-up/preinit.c"
gcc -Wall -Wno-pointer-sign -Werror -I "$X/start-up" -o "$X/start-up/start-up" \
	"$SRC/brcmfmac-nexmon-dkms/tests/start-up.c"
expect "The radio measurements that the Wi-Fi firmware offers once the driver has set it up" "$(cat <<'EOF'
with measurements: result 0, offers 00 00 00 00 00
without measurements: result 0
EOF
)" "$("$X/start-up/start-up")"
# The driver has to build for the builder's Kali kernel, Linux 7.3.
# Kali's 6.12.5 without the first patch does not compile there, which is
# not tried here. Unresolved symbols are reported as warnings only, as
# they depend on the kernel's configuration (the debug helpers come with
# CONFIG_BRCMDBG), not on the driver's code.
# On a non-arm64 host the compiler runs under emulation and needs up to
# about 380 MiB per job for this driver, so the build runs one job per
# 512 MiB of available memory, at most one per CPU.
HEADERS="$(ls -d /usr/src/linux-headers-*-arm64 | head -n 1)"
JOBS="$(awk '/^MemAvailable:/ {print int($2 / (512 * 1024))}' /proc/meminfo)"
[ "$JOBS" -ge 1 ] || JOBS=1
[ "$JOBS" -le "$(nproc)" ] || JOBS="$(nproc)"
log "Building the nexmon driver for $(basename "$HEADERS"), $JOBS compiler jobs"
cp -r "$NEXMON_SRC" "$X/build"
make -C "$HEADERS" M="$X/build" KBUILD_MODPOST_WARN=1 modules -j"$JOBS" >"$X/build.log" 2>&1 ||
	{ cat "$X/build.log"; fail "the nexmon driver does not build for $(basename "$HEADERS")"; }
grep -q 'error:' "$X/build.log" && { cat "$X/build.log"; fail "the nexmon driver's build reported errors"; }
[ -s "$X/build/brcmfmac.ko" ] || fail "the nexmon driver's build made no brcmfmac.ko"
expect "The module's vermagic release" "$(basename "$HEADERS" | sed 's/^linux-headers-//')" \
	"$(modinfo -F vermagic "$X/build/brcmfmac.ko" | cut -d' ' -f1)"
rm -rf "$X"

log "Checking uconsole-audio"
expect "uconsole-audio's control fields" \
	"$(printf '%s\n' "Package: uconsole-audio" "Version: $AUDIO_VERSION" "Architecture: all" "Maintainer: $MAINTAINER")" \
	"$(dpkg-deb -f "$AUDIO_DEB" Package Version Architecture Maintainer)"
expect "uconsole-audio's dependencies" "pinctrl" "$(dependencies "$AUDIO_DEB")"
expect "uconsole-audio's files" "$(cat <<'EOF'
drwxr-xr-x root/root ./
drwxr-xr-x root/root ./usr/
drwxr-xr-x root/root ./usr/lib/
drwxr-xr-x root/root ./usr/lib/systemd/
drwxr-xr-x root/root ./usr/lib/systemd/system-preset/
-rw-r--r-- root/root ./usr/lib/systemd/system-preset/50-uconsole-audio.preset
drwxr-xr-x root/root ./usr/lib/systemd/system/
-rw-r--r-- root/root ./usr/lib/systemd/system/uconsole-audio.service
drwxr-xr-x root/root ./usr/libexec/
drwxr-xr-x root/root ./usr/libexec/uconsole-audio/
-rwxr-xr-x root/root ./usr/libexec/uconsole-audio/uconsole-audio
drwxr-xr-x root/root ./usr/share/
drwxr-xr-x root/root ./usr/share/doc/
drwxr-xr-x root/root ./usr/share/doc/uconsole-audio/
-rw-r--r-- root/root ./usr/share/doc/uconsole-audio/changelog.gz
-rw-r--r-- root/root ./usr/share/doc/uconsole-audio/copyright
EOF
)" "$(contents "$AUDIO_DEB")"
X="$(mktemp -d)"
dpkg-deb -x "$AUDIO_DEB" "$X"
expect "The service in the package" "$(cat "$SRC/uconsole-audio/debian/uconsole-audio.service")" \
	"$(cat "$X/usr/lib/systemd/system/uconsole-audio.service")"
expect "The preset in the package" "$(cat "$SRC/uconsole-audio/50-uconsole-audio.preset")" \
	"$(cat "$X/usr/lib/systemd/system-preset/50-uconsole-audio.preset")"

# The switching script, run from the package with stand-ins for pinctrl
# and sleep: the stand-in pinctrl logs each call and answers "lev" with
# the next level of a list, and fails once the list is used up, which
# ends the script.
STUB="$(mktemp -d)"
cat >"$STUB/pinctrl" <<'EOF'
#!/bin/sh
echo "pinctrl $*" >>"$STUB_DIR/calls"
if [ "$1" = lev ]; then
	n=$(($(cat "$STUB_DIR/count") + 1))
	echo "$n" >"$STUB_DIR/count"
	level="$(sed -n "${n}p" "$STUB_DIR/levels")"
	[ -n "$level" ] || exit 7
	printf '%s' "$level"
fi
EOF
cat >"$STUB/sleep" <<'EOF'
#!/bin/sh
echo "sleep $*" >>"$STUB_DIR/calls"
EOF
chmod 0755 "$STUB/pinctrl" "$STUB/sleep"
run_script() { # <levels, one per line> <script arguments...>: prints "<exit code>" then the calls
	local levels="$1" rc=0
	shift
	printf '%s' "$levels" >"$STUB/levels"
	echo 0 >"$STUB/count"
	: >"$STUB/calls"
	PATH="$STUB:$PATH" STUB_DIR="$STUB" "$X/usr/libexec/uconsole-audio/uconsole-audio" "$@" 2>"$STUB/stderr" || rc=$?
	echo "exit $rc"
	cat "$STUB/calls"
}
expect "uconsole-audio run, with the jack reading 0 0 1 1 0" "$(cat <<'EOF'
exit 7
pinctrl set 10 ip pn
pinctrl lev 10
pinctrl set 11 op dh
sleep 1
pinctrl lev 10
sleep 1
pinctrl lev 10
pinctrl set 11 op dl
sleep 1
pinctrl lev 10
sleep 1
pinctrl lev 10
pinctrl set 11 op dh
sleep 1
pinctrl lev 10
EOF
)" "$(run_script $'0\n0\n1\n1\n0\n' run)"
expect "uconsole-audio off" "$(printf '%s\n' "exit 0" "pinctrl set 11 op dl")" "$(run_script '' off)"
expect "uconsole-audio run, with the jack reading something else than 0 or 1" \
	"$(printf '%s\n' "exit 1" "pinctrl set 10 ip pn" "pinctrl lev 10")" "$(run_script $'-\n' run)"
expect "Its message" "pinctrl lev 10 printed '-' instead of 0 or 1" "$(cat "$STUB/stderr")"
expect "uconsole-audio without a command" "exit 2" "$(run_script '')"
rm -rf "$X" "$STUB"

log "Checking uconsole-check"
expect "uconsole-check's control fields" \
	"$(printf '%s\n' "Package: uconsole-check" "Version: $CHECK_VERSION" "Architecture: all" "Maintainer: $MAINTAINER" \
		"Recommends: bluez, gnupg, iw, mesa-utils, network-manager, usbutils")" \
	"$(dpkg-deb -f "$CHECK_DEB" Package Version Architecture Maintainer Recommends)"
expect "uconsole-check's dependencies" "$(printf '%s\n' pinctrl python3)" "$(dependencies "$CHECK_DEB")"
expect "uconsole-check's files" "$(cat <<'EOF'
drwxr-xr-x root/root ./
drwxr-xr-x root/root ./etc/
drwxr-xr-x root/root ./etc/apt/
drwxr-xr-x root/root ./etc/apt/apt.conf.d/
-rw-r--r-- root/root ./etc/apt/apt.conf.d/90uconsole-check
drwxr-xr-x root/root ./usr/
drwxr-xr-x root/root ./usr/bin/
-rwxr-xr-x root/root ./usr/bin/uconsole-check
drwxr-xr-x root/root ./usr/share/
drwxr-xr-x root/root ./usr/share/doc/
drwxr-xr-x root/root ./usr/share/doc/uconsole-check/
-rw-r--r-- root/root ./usr/share/doc/uconsole-check/changelog.gz
-rw-r--r-- root/root ./usr/share/doc/uconsole-check/copyright
EOF
)" "$(contents "$CHECK_DEB")"
X="$(mktemp -d)"
dpkg-deb -x "$CHECK_DEB" "$X"
dpkg-deb -e "$CHECK_DEB" "$X/DEBIAN"
expect "uconsole-check's configuration files" "/etc/apt/apt.conf.d/90uconsole-check" "$(cat "$X/DEBIAN/conffiles")"
expect "The apt hook in the package" "$(cat "$SRC/uconsole-check/90uconsole-check")" \
	"$(cat "$X/etc/apt/apt.conf.d/90uconsole-check")"
# apt reads the hook: its configuration dump shows the one command.
expect "The command apt runs after dpkg" \
	'DPkg::Post-Invoke:: "if [ -x /usr/bin/uconsole-check ]; then /usr/bin/uconsole-check --after-apt || true; fi";' \
	"$(apt-config -c "$X/etc/apt/apt.conf.d/90uconsole-check" dump DPkg::Post-Invoke | grep -F 'uconsole-check')"
expect "uconsole-check --version, the package's version" "uconsole-check $CHECK_VERSION" \
	"$("$X/usr/bin/uconsole-check" --version)"
# Removing the package with purge takes its saved reports along.
grep -q -x -F '	rm -rf /var/log/uconsole-check' "$X/DEBIAN/postrm" ||
	fail "uconsole-check's postrm does not remove /var/log/uconsole-check"
echo "uconsole-check's postrm removes /var/log/uconsole-check on purge"
# apt reads its configuration before it unpacks the package, so on the
# first install the postinst says how to check at once; on an upgrade the
# hook is there already, and it says nothing.
expect "uconsole-check's postinst on the first install" \
	"$(printf '%s\n' "uconsole-check checks the uConsole after every apt run, from the next one on." \
		"To check it now: sudo uconsole-check")" \
	"$(sh "$X/DEBIAN/postinst" configure '' 2>&1)"
expect "uconsole-check's postinst on an upgrade" "" "$(sh "$X/DEBIAN/postinst" configure 1.0 2>&1)"
log "Running uconsole-check's tests on the packaged program"
python3 "$SRC/uconsole-check/tests/run-tests.py" "$X/usr/bin/uconsole-check" ||
	fail "uconsole-check's tests failed, listed above"
rm -rf "$X"

log "Checking uconsole-defaults"
XFCONF_FILES=xfce4/xfconf/xfce-perchannel-xml
expect "uconsole-defaults' control fields" \
	"$(printf '%s\n' "Package: uconsole-defaults" "Version: $DEFAULTS_VERSION" "Architecture: all" "Maintainer: $MAINTAINER")" \
	"$(dpkg-deb -f "$DEFAULTS_DEB" Package Version Architecture Maintainer)"
expect "uconsole-defaults' dependencies" "" "$(dependencies "$DEFAULTS_DEB")"
expect "What uconsole-defaults recommends" "uconsole-wifi-firmware" "$(dpkg-deb -f "$DEFAULTS_DEB" Recommends)"
expect "uconsole-defaults' files" "$(cat <<'EOF'
drwxr-xr-x root/root ./
drwxr-xr-x root/root ./etc/
drwxr-xr-x root/root ./etc/X11/
drwxr-xr-x root/root ./etc/X11/Xsession.d/
-rw-r--r-- root/root ./etc/X11/Xsession.d/45uconsole-defaults
drwxr-xr-x root/root ./etc/apt/
drwxr-xr-x root/root ./etc/apt/preferences.d/
-rw-r--r-- root/root ./etc/apt/preferences.d/uconsole-nexmon
drwxr-xr-x root/root ./etc/uconsole/
drwxr-xr-x root/root ./etc/uconsole/xdg/
drwxr-xr-x root/root ./etc/uconsole/xdg/xfce4/
drwxr-xr-x root/root ./etc/uconsole/xdg/xfce4/xfconf/
drwxr-xr-x root/root ./etc/uconsole/xdg/xfce4/xfconf/xfce-perchannel-xml/
-rw-r--r-- root/root ./etc/uconsole/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-power-manager.xml
-rw-r--r-- root/root ./etc/uconsole/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-screensaver.xml
-rw-r--r-- root/root ./etc/uconsole/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml
drwxr-xr-x root/root ./usr/
drwxr-xr-x root/root ./usr/lib/
drwxr-xr-x root/root ./usr/lib/udev/
drwxr-xr-x root/root ./usr/lib/udev/rules.d/
-rw-r--r-- root/root ./usr/lib/udev/rules.d/85-uconsole-usb-wifi.rules
drwxr-xr-x root/root ./usr/share/
drwxr-xr-x root/root ./usr/share/doc/
drwxr-xr-x root/root ./usr/share/doc/uconsole-defaults/
-rw-r--r-- root/root ./usr/share/doc/uconsole-defaults/changelog.gz
-rw-r--r-- root/root ./usr/share/doc/uconsole-defaults/copyright
EOF
)" "$(contents "$DEFAULTS_DEB")"
X="$(mktemp -d)"
dpkg-deb -x "$DEFAULTS_DEB" "$X"
dpkg-deb -e "$DEFAULTS_DEB" "$X/DEBIAN"
expect "uconsole-defaults' configuration files" "$(printf '%s\n' /etc/X11/Xsession.d/45uconsole-defaults \
	/etc/apt/preferences.d/uconsole-nexmon \
	"/etc/uconsole/xdg/$XFCONF_FILES/xfce4-power-manager.xml" "/etc/uconsole/xdg/$XFCONF_FILES/xfce4-screensaver.xml" \
	"/etc/uconsole/xdg/$XFCONF_FILES/xfwm4.xml")" "$(LC_ALL=C sort "$X/DEBIAN/conffiles")"
expect "The X session script in the package" "$(cat "$SRC/uconsole-defaults/45uconsole-defaults")" \
	"$(cat "$X/etc/X11/Xsession.d/45uconsole-defaults")"
# What the preference does to apt shows in an image, where apt knows
# Kali's archive: the apt repository's upgrade test tries it there.
expect "The apt preference in the package" "$(cat "$SRC/uconsole-defaults/uconsole-nexmon")" \
	"$(cat "$X/etc/apt/preferences.d/uconsole-nexmon")"
for f in xfce4-power-manager.xml xfce4-screensaver.xml xfwm4.xml; do
	expect "$f in the package" "$(cat "$SRC/uconsole-defaults/xdg/$XFCONF_FILES/$f")" \
		"$(cat "$X/etc/uconsole/xdg/$XFCONF_FILES/$f")"
done
RULE=/usr/lib/udev/rules.d/85-uconsole-usb-wifi.rules
expect "The udev rule in the package" "$(cat "$SRC/uconsole-defaults/85-uconsole-usb-wifi.rules")" "$(cat "$X$RULE")"
# udev reads the rule without complaint. Which devices it matches shows on a
# uConsole with a USB Wi-Fi adapter: NetworkManager lists it as unmanaged.
udevadm verify "$X$RULE" || fail "udevadm verify finds fault with $RULE"
echo "udevadm verify accepts $RULE"
# Without a running udev, as in a chroot, the postinst prints and changes
# nothing; with one, it sends Wi-Fi devices a change event.
expect "uconsole-defaults' postinst without udev running" "" "$(sh "$X/DEBIAN/postinst" configure '' 2>&1)"
grep -q -x -F '	udevadm trigger --action=change --subsystem-match=net --property-match=DEVTYPE=wlan || true' \
	"$X/DEBIAN/postinst" || fail "uconsole-defaults' postinst does not send Wi-Fi devices a change event"
echo "uconsole-defaults' postinst sends Wi-Fi devices a change event when udev runs"
# Xsession sources the script with sh, and the session's programs inherit
# what it exports: /etc/uconsole/xdg goes first, and /etc/xdg, the
# default when XDG_CONFIG_DIRS is unset or empty, stays.
cat >"$X/print-dirs" <<'EOF'
. "$1"
exec sh -c 'printf "%s" "${XDG_CONFIG_DIRS-(unset)}"'
EOF
session_dirs() { # <env arguments>: XDG_CONFIG_DIRS that a program of the session sees
	env "$@" sh "$X/print-dirs" "$X/etc/X11/Xsession.d/45uconsole-defaults"
}
expect "XDG_CONFIG_DIRS after the session script, when unset" "/etc/uconsole/xdg:/etc/xdg" \
	"$(session_dirs -u XDG_CONFIG_DIRS)"
expect "XDG_CONFIG_DIRS after the session script, when empty" "/etc/uconsole/xdg:/etc/xdg" \
	"$(session_dirs XDG_CONFIG_DIRS=)"
expect "XDG_CONFIG_DIRS after the session script, from /etc/xdg/xdg-kali:/etc/xdg" \
	"/etc/uconsole/xdg:/etc/xdg/xdg-kali:/etc/xdg" "$(session_dirs XDG_CONFIG_DIRS=/etc/xdg/xdg-kali:/etc/xdg)"
expect "XDG_CONFIG_DIRS after the session script, when it is there already" "/a:/etc/uconsole/xdg:/etc/xdg" \
	"$(session_dirs XDG_CONFIG_DIRS=/a:/etc/uconsole/xdg:/etc/xdg)"
rm -rf "$X"

# xfconfd, the desktop's settings service, with the package installed:
# with the session script's folders it gives the package's values, also
# over values that the distribution's files in /etc/xdg set; a value that
# only the distribution's file sets stays; the user's own file comes first;
# and without the script, the distribution's values come back.
dpkg -i "$DEFAULTS_DEB" >/dev/null
DISTRO="/etc/xdg/$XFCONF_FILES"
mkdir -p "$DISTRO"
cat >"$DISTRO/xfce4-screensaver.xml" <<'EOF'
<?xml version="1.1" encoding="UTF-8"?>

<channel name="xfce4-screensaver" version="1.0">
  <property name="saver" type="empty">
    <property name="idle-activation" type="empty">
      <property name="enabled" type="bool" value="true"/>
    </property>
  </property>
  <property name="lock" type="empty">
    <property name="embedded-keyboard" type="empty">
      <property name="command" type="string" value="onboard -e"/>
    </property>
  </property>
</channel>
EOF
USER_HOME="$(mktemp -d)"
mkdir -p "$USER_HOME/.config/$XFCONF_FILES"
cat >"$USER_HOME/.config/$XFCONF_FILES/xfce4-power-manager.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-power-manager" version="1.0">
  <property name="xfce4-power-manager" type="empty">
    <property name="brightness-on-battery" type="uint" value="120"/>
  </property>
</channel>
EOF
cat >"$USER_HOME/queries" <<'EOF'
for q in "xfwm4 /general/vblank_mode" "xfce4-screensaver /saver/idle-activation/enabled" \
	"xfce4-screensaver /lock/embedded-keyboard/command" "xfce4-power-manager /xfce4-power-manager/dpms-enabled" \
	"xfce4-power-manager /xfce4-power-manager/brightness-on-battery"; do
	set -- $q
	printf '%s %s: %s\n' "$1" "$2" "$(xfconf-query -c "$1" -p "$2" 2>/dev/null || echo "(not set)")"
done
EOF
cat >"$USER_HOME/session" <<'EOF'
[ "$1" = with-script ] && . /etc/X11/Xsession.d/45uconsole-defaults
exec dbus-run-session -- sh "$HOME/queries"
EOF
# The session's own messages, dbus-daemon's about starting xfconfd and
# xfconfd's when the bus ends, are shown only when a value is not the
# expected one.
xfconf_values() { # <with-script or without> <expected>: what xfconfd gives in a session started so
	local got
	got="$(env -u XDG_CONFIG_DIRS HOME="$USER_HOME" XDG_CONFIG_HOME="$USER_HOME/.config" \
		sh "$USER_HOME/session" "$1" 2>"$USER_HOME/messages")"
	[ "$got" = "$2" ] || cat "$USER_HOME/messages"
	printf '%s\n' "$got"
}
WANT="$(cat <<'EOF'
xfwm4 /general/vblank_mode: xpresent
xfce4-screensaver /saver/idle-activation/enabled: false
xfce4-screensaver /lock/embedded-keyboard/command: onboard -e
xfce4-power-manager /xfce4-power-manager/dpms-enabled: false
xfce4-power-manager /xfce4-power-manager/brightness-on-battery: 120
EOF
)"
expect "The settings xfconfd gives in a session with the script" "$WANT" "$(xfconf_values with-script "$WANT")"
WANT="$(cat <<'EOF'
xfwm4 /general/vblank_mode: (not set)
xfce4-screensaver /saver/idle-activation/enabled: true
xfce4-screensaver /lock/embedded-keyboard/command: onboard -e
xfce4-power-manager /xfce4-power-manager/dpms-enabled: (not set)
xfce4-power-manager /xfce4-power-manager/brightness-on-battery: 120
EOF
)"
expect "The settings xfconfd gives without the script" "$WANT" "$(xfconf_values without "$WANT")"
# Purging the package takes its files along.
dpkg --purge uconsole-defaults >/dev/null
for f in /etc/X11/Xsession.d/45uconsole-defaults /etc/uconsole; do
	[ ! -e "$f" ] || fail "$f is still there after dpkg --purge uconsole-defaults"
done
echo "dpkg --purge uconsole-defaults removes its files"
rm -rf "$USER_HOME" "$DISTRO/xfce4-screensaver.xml"

log "Checking uconsole-encrypt"
expect "uconsole-encrypt's control fields" \
	"$(printf '%s\n' "Package: uconsole-encrypt" "Version: $ENCRYPT_VERSION" "Architecture: all" "Maintainer: $MAINTAINER")" \
	"$(dpkg-deb -f "$ENCRYPT_DEB" Package Version Architecture Maintainer)"
expect "uconsole-encrypt's dependencies" \
	"$(printf '%s\n' cryptsetup-bin cryptsetup-initramfs e2fsprogs initramfs-tools python3)" \
	"$(dependencies "$ENCRYPT_DEB")"
# What a security key needs is recommended, not required: apt installs it
# with the package, and the encryption itself works without it, whatever
# version of systemd the system has, which systemd-cryptsetup is tied to.
expect "The packages uconsole-encrypt recommends" "fido2-tools, systemd-cryptsetup" "$(dpkg-deb -f "$ENCRYPT_DEB" Recommends)"
# uconsole-check before 1.14 takes every warning of uconsole-encrypt for an
# unfinished setup, and this version warns of a second thing.
expect "The packages uconsole-encrypt breaks" "uconsole-check (<< 1.14)" "$(dpkg-deb -f "$ENCRYPT_DEB" Breaks)"
expect "uconsole-encrypt's files" "$(cat <<'EOF'
drwxr-xr-x root/root ./
drwxr-xr-x root/root ./etc/
drwxr-xr-x root/root ./etc/initramfs/
drwxr-xr-x root/root ./etc/initramfs/post-update.d/
-rwxr-xr-x root/root ./etc/initramfs/post-update.d/uconsole-encrypt
drwxr-xr-x root/root ./usr/
drwxr-xr-x root/root ./usr/lib/
drwxr-xr-x root/root ./usr/lib/systemd/
drwxr-xr-x root/root ./usr/lib/systemd/system-preset/
-rw-r--r-- root/root ./usr/lib/systemd/system-preset/50-uconsole-encrypt.preset
drwxr-xr-x root/root ./usr/lib/systemd/system/
-rw-r--r-- root/root ./usr/lib/systemd/system/uconsole-encrypt.service
drwxr-xr-x root/root ./usr/sbin/
-rwxr-xr-x root/root ./usr/sbin/uconsole-encrypt
drwxr-xr-x root/root ./usr/share/
drwxr-xr-x root/root ./usr/share/doc/
drwxr-xr-x root/root ./usr/share/doc/uconsole-encrypt/
-rw-r--r-- root/root ./usr/share/doc/uconsole-encrypt/changelog.gz
-rw-r--r-- root/root ./usr/share/doc/uconsole-encrypt/copyright
drwxr-xr-x root/root ./usr/share/initramfs-tools/
drwxr-xr-x root/root ./usr/share/initramfs-tools/hooks/
-rwxr-xr-x root/root ./usr/share/initramfs-tools/hooks/uconsole-encrypt
drwxr-xr-x root/root ./usr/share/initramfs-tools/scripts/
drwxr-xr-x root/root ./usr/share/initramfs-tools/scripts/local-top/
-rwxr-xr-x root/root ./usr/share/initramfs-tools/scripts/local-top/uconsole-encrypt
EOF
)" "$(contents "$ENCRYPT_DEB")"
X="$(mktemp -d)"
dpkg-deb -x "$ENCRYPT_DEB" "$X"
dpkg-deb -e "$ENCRYPT_DEB" "$X/DEBIAN"
HOOK=usr/share/initramfs-tools/hooks/uconsole-encrypt
LOCAL_TOP=usr/share/initramfs-tools/scripts/local-top/uconsole-encrypt
for f in "uconsole-encrypt usr/sbin/uconsole-encrypt" "initramfs/hook $HOOK" "initramfs/local-top $LOCAL_TOP" \
	"initramfs/post-update etc/initramfs/post-update.d/uconsole-encrypt" \
	"50-uconsole-encrypt.preset usr/lib/systemd/system-preset/50-uconsole-encrypt.preset" \
	"debian/uconsole-encrypt.service usr/lib/systemd/system/uconsole-encrypt.service"; do
	set -- $f
	cmp "$SRC/uconsole-encrypt/$1" "$X/$2" || fail "/$2 in the package differs from $1"
	echo "/$2 in the package is $1"
done
# Installing the package rebuilds the initramfs, which then holds the
# script and what it needs (debhelper's dh_installinitramfs, which also
# writes a comment naming its own version).
expect "uconsole-encrypt's triggers" "activate-noawait update-initramfs" "$(grep -v '^#' "$X/DEBIAN/triggers")"
expect "uconsole-encrypt's configuration files" "/etc/initramfs/post-update.d/uconsole-encrypt" \
	"$(cat "$X/DEBIAN/conffiles" 2>/dev/null)"
# The postinst brings an encrypted system's entry in /etc/crypttab to what
# this version writes; in the build container, whose system is not
# encrypted, that step changes nothing and says nothing.
expect "The postinst's own step" \
	"$(printf '%s\n' 'if [ "$1" = configure ]; then' '	/usr/sbin/uconsole-encrypt --upgrade || true' 'fi')" \
	"$(sed -n '/^if \[ "\$1" = configure \]; then$/,/^fi$/p' "$X/DEBIAN/postinst")"
BEFORE="$(sha256sum /etc/crypttab 2>/dev/null || echo none)"
expect "The upgrade step on a system that is not encrypted" "exit 0" \
	"$(python3 "$X/usr/sbin/uconsole-encrypt" --upgrade 2>&1; echo "exit $?")"
expect "/etc/crypttab after it" "$BEFORE" "$(sha256sum /etc/crypttab 2>/dev/null || echo none)"
# A purge takes the names of the security keys, and the folder with them
# when nothing else is in it; an upgrade or a removal leaves them.
expect "The postrm's own step" \
	"$(printf '%s\n' 'if [ "$1" = purge ]; then' '	rm -f /etc/uconsole-encrypt/key-names' \
		'	rmdir /etc/uconsole-encrypt 2>/dev/null || true' 'fi')" \
	"$(sed -n '/^if \[ "\$1" = purge \]; then$/,/^fi$/p' "$X/DEBIAN/postrm")"
PURGE_STEP="$(mktemp)"
sed -n '/^if \[ "\$1" = purge \]; then$/,/^fi$/p' "$X/DEBIAN/postrm" >"$PURGE_STEP"
[ ! -e /etc/uconsole-encrypt ] || fail "/etc/uconsole-encrypt exists in the build container"
mkdir /etc/uconsole-encrypt
printf 'a credential\ta name\n' >/etc/uconsole-encrypt/key-names
for step in upgrade remove; do
	sh "$PURGE_STEP" "$step" || fail "the postrm's step failed at: $step"
	expect "The names of the security keys after the postrm's step at: $step" "a credential	a name" \
		"$(cat /etc/uconsole-encrypt/key-names 2>&1)"
done
: >/etc/uconsole-encrypt/request
sh "$PURGE_STEP" purge || fail "the postrm's step failed at a purge"
expect "/etc/uconsole-encrypt after a purge with a request in it" "request" "$(ls -A /etc/uconsole-encrypt 2>&1)"
rm /etc/uconsole-encrypt/request
printf 'a credential\ta name\n' >/etc/uconsole-encrypt/key-names
sh "$PURGE_STEP" purge || fail "the postrm's step failed at a purge"
expect "/etc/uconsole-encrypt after a purge" "gone" "$([ -e /etc/uconsole-encrypt ] && echo there || echo gone)"
sh "$PURGE_STEP" purge || fail "the postrm's step failed at a second purge"
rm -f "$PURGE_STEP"
# dpkg runs the scripts that the package brings at its installation, at an
# upgrade and at its removal: sh reads each of them, and the postrm as a
# whole, with what debhelper added to it, does nothing and does not fail
# when a later version replaces this one.
for script in preinst postinst prerm postrm; do
	sh -n "$X/DEBIAN/$script" || fail "sh finds a syntax error in the package's $script"
done
expect "The postrm at an upgrade" "exit 0" "$(sh "$X/DEBIAN/postrm" upgrade 1.8 2>&1; echo "exit $?")"
# The check after update-initramfs, left behind without its program, does
# nothing and does not fail.
expect "The post-update check without uconsole-encrypt" "exit 0" \
	"$(sh "$X/etc/initramfs/post-update.d/uconsole-encrypt" 6.12.123-uconsole-rpi-v8 /boot/initrd.img 2>&1; echo "exit $?")"
sh -n "$X/$LOCAL_TOP" || fail "sh finds a syntax error in /$LOCAL_TOP"
expect "The local-top script's prerequisites" "" "$("$X/$LOCAL_TOP" prereqs)"
expect "The hook's prerequisites" "" "$("$X/$HOOK" prereqs)"
# The hook, run with stand-in hook functions that log each call: it adds
# the tools and modules, the request of --start only when there is one,
# and what a start with a security key needs only where uconsole-encrypt
# tells of one.
STUB="$(mktemp -d)"
cat >"$STUB/hook-functions" <<'EOF'
copy_exec() { echo "copy_exec $*" >>"$STUB_DIR/calls"; }
manual_add_modules() { echo "manual_add_modules $*" >>"$STUB_DIR/calls"; }
EOF
sed "s|/usr/share/initramfs-tools/hook-functions|$STUB/hook-functions|" "$X/$HOOK" >"$STUB/hook"
run_hook() { # prints the calls of the hook, then the files it put into the initramfs
	rm -rf "$STUB/initramfs" "$STUB/calls"
	mkdir "$STUB/initramfs"
	# The hook runs with a umask that would keep its files to root, so
	# that the modes below are the ones it sets.
	(umask 077 && STUB_DIR="$STUB" DESTDIR="$STUB/initramfs" UCONSOLE_ENCRYPT_COMMAND="$STUB/uconsole-encrypt" \
		PATH="$STUB/bin:$PATH" sh "$STUB/hook") || fail "the hook failed"
	cat "$STUB/calls"
	(cd "$STUB/initramfs" && find . -type f -printf '%m %p\n' | sort)
}
HOOK_CALLS="$(cat <<'EOF'
copy_exec /usr/sbin/e2fsck
copy_exec /usr/sbin/resize2fs
copy_exec /usr/sbin/dumpe2fs
copy_exec /usr/sbin/blkid
manual_add_modules dm_crypt adiantum algif_skcipher
manual_add_modules vc4 panel_cwu50 ocp8178_bl
manual_add_modules crypto-xchacha12
manual_add_modules crypto-aes
manual_add_modules crypto-nhpoly1305
EOF
)"
[ ! -e /etc/uconsole-encrypt ] || fail "/etc/uconsole-encrypt exists in the build container"
expect "The hook without a request" "$HOOK_CALLS" "$(run_hook)"
mkdir /etc/uconsole-encrypt
printf 'SOURCE=PARTUUID=31a490c7-02\n' >/etc/uconsole-encrypt/request
chmod 0600 /etc/uconsole-encrypt/request
# The names of the security keys are next to the request, and stay out of
# the initramfs, which anybody who holds the card can read.
printf 'a credential\ta name\n' >/etc/uconsole-encrypt/key-names
chmod 0600 /etc/uconsole-encrypt/key-names
expect "The hook with a request, and with the names of security keys next to it" "$HOOK_CALLS
600 ./etc/uconsole-encrypt/request" "$(run_hook)"
expect "The request in the initramfs" "SOURCE=PARTUUID=31a490c7-02" "$(cat "$STUB/initramfs/etc/uconsole-encrypt/request")"
rm -rf /etc/uconsole-encrypt
# A security key. Stand-ins answer the hook's questions: uconsole-encrypt
# tells of a key on the encrypted system, cryptsetup names its plugin
# folder as cryptsetup 2.8.9 does, and the plugin carries the notes of
# systemd 262's for the libraries that it loads by itself.
mkdir -p "$STUB/bin" "$STUB/lib/cryptsetup"
KEY_SETUP="$(printf '%s\n' DEVICE=/dev/mmcblk0p2 SOURCE=PARTUUID=31a490c7-02 NAME=root_crypt)"
cat >"$STUB/uconsole-encrypt" <<EOF
#!/bin/sh
[ "\$*" = --key-setup ] || exit 1
[ ! -e "$STUB/no-key" ] || exit 0
cat <<SETUP
$KEY_SETUP
SETUP
EOF
cat >"$STUB/bin/cryptsetup" <<EOF
#!/bin/sh
[ "\$*" = --help ] && [ "\$LC_ALL" = C ] || exit 1
printf '%s\n' 'cryptsetup 2.8.9 flags: UDEV BLKID KEYRING KERNEL_CAPI HW_OPAL' '' \
	'Default compiled-in metadata format is LUKS2 (for luksFormat action).' '' \
	'LUKS2 external token plugin support is enabled.' 'LUKS2 external token plugin path: $STUB/lib/cryptsetup.' ''
EOF
chmod +x "$STUB/uconsole-encrypt" "$STUB/bin/cryptsetup"
PLUGIN="$STUB/lib/cryptsetup/libcryptsetup-token-systemd-fido2.so"
printf '%s\0|@FDO\0%s\0' \
	'[{"feature":"cryptsetup","description":"Support for disk encryption, integrity, and authentication","priority":"required","soname":["libcryptsetup.so.12"]}]' \
	'[{"feature":"fido2","description":"Support fido2 for encryption and authentication","priority":"suggested","soname":["libfido2.so.1"]}]' >"$PLUGIN"
: >"$STUB/lib/libfido2.so.1"
KEY_CALLS="$(cat <<EOF
manual_add_modules usbhid hid_generic
copy_exec /usr/bin/fido2-token
copy_exec $PLUGIN
EOF
)"
expect "The hook where the system has a security key" "$HOOK_CALLS
$KEY_CALLS
copy_exec $STUB/lib/libfido2.so.1
644 ./etc/uconsole-encrypt/key" "$(run_hook)"
expect "The security key's setup in the initramfs" "$KEY_SETUP" "$(cat "$STUB/initramfs/etc/uconsole-encrypt/key")"
# The library goes in by the name in the plugin's note, where it is there
# under that name.
sed -i 's/libfido2\.so\.1/libfido2.so.2/' "$PLUGIN"
expect "The hook with a plugin that names a library that is not there" "$HOOK_CALLS
$KEY_CALLS
644 ./etc/uconsole-encrypt/key" "$(run_hook)"
: >"$STUB/lib/libfido2.so.2"
expect "The hook with a plugin that names another library" "$HOOK_CALLS
$KEY_CALLS
copy_exec $STUB/lib/libfido2.so.2
644 ./etc/uconsole-encrypt/key" "$(run_hook)"
: >"$STUB/no-key"
expect "The hook where uconsole-encrypt tells of no security key" "$HOOK_CALLS" "$(run_hook)"
# A part of a key that cannot be added does not fail the hook, as the
# passphrase unlocks the system without it.
rm "$STUB/no-key"
cat >>"$STUB/hook-functions" <<'EOF'
copy_exec() { echo "copy_exec $*" >>"$STUB_DIR/calls"; return 1; }
EOF
expect "The hook where nothing of a security key can be copied" "$HOOK_CALLS
$KEY_CALLS
copy_exec $STUB/lib/libfido2.so.2
644 ./etc/uconsole-encrypt/key" "$(run_hook)"
rm -rf "$STUB"
log "Running uconsole-encrypt's tests on the packaged program"
python3 "$SRC/uconsole-encrypt/tests/run-tests.py" "$X/usr/sbin/uconsole-encrypt" ||
	fail "uconsole-encrypt's tests failed, listed above"
rm -rf "$X"

log "Checking uconsole-wifi-firmware"
expect "uconsole-wifi-firmware's control fields" \
	"$(printf '%s\n' "Package: uconsole-wifi-firmware" "Version: $WIFI_VERSION" "Architecture: all" "Maintainer: $MAINTAINER")" \
	"$(dpkg-deb -f "$WIFI_DEB" Package Version Architecture Maintainer)"
expect "uconsole-wifi-firmware's dependencies" "firmware-nexmon" "$(dependencies "$WIFI_DEB")"
expect "uconsole-wifi-firmware's files" "$(cat <<'EOF'
drwxr-xr-x root/root ./
drwxr-xr-x root/root ./usr/
drwxr-xr-x root/root ./usr/lib/
drwxr-xr-x root/root ./usr/lib/firmware/
drwxr-xr-x root/root ./usr/lib/firmware/cypress/
-rw-r--r-- root/root ./usr/lib/firmware/cypress/cyfmac43455-sdio-nexmon.bin
drwxr-xr-x root/root ./usr/share/
drwxr-xr-x root/root ./usr/share/doc/
drwxr-xr-x root/root ./usr/share/doc/uconsole-wifi-firmware/
-rw-r--r-- root/root ./usr/share/doc/uconsole-wifi-firmware/changelog.gz
-rw-r--r-- root/root ./usr/share/doc/uconsole-wifi-firmware/copyright
EOF
)" "$(contents "$WIFI_DEB")"
X="$(mktemp -d)"
dpkg-deb -x "$WIFI_DEB" "$X"
NEXMON_FILE=/usr/lib/firmware/cypress/cyfmac43455-sdio-nexmon.bin
log "Checking the Wi-Fi firmware against the vendor's files"
python3 -I "$SRC/uconsole-wifi-firmware/tests/check-firmware.py" "$WORK/wifi/firmwares/bcm43455c0" "$X$NEXMON_FILE" \
	"$WIFI_FIRMWARE_COMMIT" || fail "the Wi-Fi firmware is not as it should be, see above"
log "Sending frames through the Wi-Fi firmware in an emulator"
python3 -I "$SRC/uconsole-wifi-firmware/tests/check-injection.py" "$X$NEXMON_FILE" ||
	fail "the Wi-Fi firmware does not send the frames as it should, see above"
FILE_SUM="$(sha256sum <"$X$NEXMON_FILE")"
rm -rf "$X"
# With Kali's firmware-nexmon, as on a uConsole. On a CM4 the driver asks
# for the firmware by the board's name, which firmware-nexmon links to the
# file that update-alternatives chooses.
CYPRESS=/usr/lib/firmware/cypress
driver_gets() { readlink -f "/lib/firmware/brcm/brcmfmac43455-sdio.raspberrypi,4-compute-module.bin"; }
expect "The firmware of a CM4 with firmware-nexmon alone" "$CYPRESS/cyfmac43455-sdio-standard.bin" "$(driver_gets)"
dpkg -i "$WIFI_DEB" >/dev/null
expect "The firmware of a CM4 with uconsole-wifi-firmware" "$NEXMON_FILE" "$(driver_gets)"
expect "That file, against the one in the package" "$FILE_SUM" "$(sha256sum <"$(driver_gets)")"
update-alternatives --quiet --set cyfmac43455-sdio.bin /lib/firmware/cypress/cyfmac43455-sdio-minimal.bin
dpkg -i "$WIFI_DEB" >/dev/null
expect "The firmware of a CM4 after a choice made by hand and an upgrade" "$CYPRESS/cyfmac43455-sdio-minimal.bin" \
	"$(driver_gets)"
update-alternatives --quiet --auto cyfmac43455-sdio.bin
expect "The firmware of a CM4 once the choice is left to the packages again" "$NEXMON_FILE" "$(driver_gets)"
dpkg --remove uconsole-wifi-firmware >/dev/null
expect "The firmware of a CM4 without uconsole-wifi-firmware" "$CYPRESS/cyfmac43455-sdio-standard.bin" "$(driver_gets)"
expect "The files to choose from without uconsole-wifi-firmware" \
	"$(printf '/lib/firmware/cypress/cyfmac43455-sdio-%s.bin\n' minimal standard)" \
	"$(update-alternatives --list cyfmac43455-sdio.bin | sort)"

log "Writing the packages to the output folder"
rm -f "$OUT"/*.deb "$OUT"/*.buildinfo "$OUT/SHA256SUMS" "$OUT/BUILDINFO"
for deb in $EXPECTED_DEBS; do
	cp "$WORK/a/$deb" "$OUT/"
done
# dpkg-buildpackage's own record of each build: its environment and the
# checksums of what it built.
cp "$WORK"/a/*.buildinfo "$OUT/"
(cd "$OUT" && sha256sum -- *.deb >SHA256SUMS)
{
	echo "pinctrl source: $PINCTRL_REPO $PINCTRL_COMMIT"
	echo "brcmfmac-nexmon-dkms source: $NEXMON_REPO $NEXMON_COMMIT, patches: $NEXMON_PATCHES"
	echo "uconsole-wifi-firmware source: $WIFI_FIRMWARE_REPO $WIFI_FIRMWARE_COMMIT, patches: $WIFI_FIRMWARE_PATCHES"
	echo "Maintainer: $MAINTAINER"
	echo "Builder: $(. /etc/os-release && echo "$PRETTY_NAME") $(dpkg --print-architecture)"
	echo "Compiler: $(gcc --version | head -n 1)"
	echo "Compiler of the Wi-Fi firmware: $(arm-none-eabi-gcc --version | head -n 1)"
	echo "debhelper: $(dpkg-query -W -f '${Version}' debhelper), cmake: $(dpkg-query -W -f '${Version}' cmake)"
	echo "Built from: ${BUILD_COMMIT:-unknown}"
	echo "Built at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	echo "Built twice, with identical packages."
	echo "Packages:"
	(cd "$OUT" && sha256sum -- *.deb | sed 's/^/  /')
} >"$OUT/BUILDINFO"
log "Done"
cat "$OUT/BUILDINFO"

# Every warning, error or deprecation line of the build, for review.
exec 1>&3 2>&4
wait "$TEE_PID" 2>/dev/null || true
grep -n -i -E '(warning|error)( \(|:)|deprecated' "$LOG" >"$OUT/warnings.txt" || true
count="$(wc -l <"$OUT/warnings.txt")"
if [ "$count" -eq 0 ]; then
	echo "The build log has no warning, error or deprecation lines."
else
	echo "The build log has $count warning, error or deprecation lines, listed in warnings.txt. Review them:"
	head -n 50 "$OUT/warnings.txt"
fi
