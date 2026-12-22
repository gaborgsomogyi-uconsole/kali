#!/bin/bash
#
# Builds the uConsole's support packages: pinctrl from Raspberry Pi's
# utils at the commit that pinctrl/source.env pins, and uconsole-audio and
# uconsole-check from their folders here. Runs in the
# uconsole-packages-builder container,
# an arm64 Kali, started by build.ps1 or build.sh, with:
#   /src   this directory (packages/), read-only
#   /out   where the packages, their build info and the logs go
#
# Each package is built twice, in two folders, and both builds have to
# give the same package byte for byte. Then the packages are checked:
# their control fields and files, pinctrl run on the CPU it is built for,
# uconsole-audio's switching script against a stand-in pinctrl, and
# uconsole-check against the test systems of its tests.
set -euo pipefail

SRC=/src
OUT=/out
WORK=/build
PACKAGES=(pinctrl uconsole-audio uconsole-check)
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
if grep -r -l -I $'\r' "$SRC/pinctrl" "$SRC/uconsole-audio" "$SRC/uconsole-check"; then
	fail "the files above have CRLF line endings; check them out again with the repository's .gitattributes"
fi

# shellcheck source=pinctrl/source.env
. "$SRC/pinctrl/source.env"
[[ "${PINCTRL_REPO:-}" == https://* ]] || fail "PINCTRL_REPO in pinctrl/source.env is not an https URL"
[[ "${PINCTRL_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]] || fail "PINCTRL_COMMIT in pinctrl/source.env is not a full commit id"

version_of() { dpkg-parsechangelog -l "$SRC/$1/debian/changelog" -S Version; }
PINCTRL_VERSION="$(version_of pinctrl)"
AUDIO_VERSION="$(version_of uconsole-audio)"
CHECK_VERSION="$(version_of uconsole-check)"
# dpkg-buildpackage takes SOURCE_DATE_EPOCH from the changelog's date, and
# dpkg-deb sets every file dated later to it. Files dated earlier keep their
# date, so a changelog dated after the build leaves the build's own times
# in the package, and no two builds are the same.
for pkg in "${PACKAGES[@]}"; do
	[ "$(dpkg-parsechangelog -l "$SRC/$pkg/debian/changelog" -S Timestamp)" -le "$(date +%s)" ] ||
		fail "the debian/changelog entry of $pkg is dated in the future: $(dpkg-parsechangelog -l "$SRC/$pkg/debian/changelog" -S Date)"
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
	uconsole-audio | uconsole-check)
		copy_from_src "$SRC/$1" "$2"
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
EXPECTED_DEBS="$(printf '%s\n' "pinctrl_${PINCTRL_VERSION}_arm64.deb" "uconsole-audio_${AUDIO_VERSION}_all.deb" \
	"uconsole-check_${CHECK_VERSION}_all.deb")"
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
	echo "Maintainer: $MAINTAINER"
	echo "Builder: $(. /etc/os-release && echo "$PRETTY_NAME") $(dpkg --print-architecture)"
	echo "Compiler: $(gcc --version | head -n 1)"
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
