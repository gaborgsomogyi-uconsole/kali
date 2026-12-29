#!/bin/bash
#
# Upgrades the kernel of a uConsole image from the apt repository, the way
# a uConsole does it, in a chroot of the image:
#  - the keyring package sets the image up for the repository, and apt
#    accepts the repository's signature;
#  - with the meta packages of an earlier release installed, apt upgrade
#    brings the new kernel, and with it the repository's version of every
#    package that the new kernel breaks (simulated). An image built from
#    the repository has those meta packages; stand-ins give them to an
#    image without;
#  - installing the meta packages brings the new kernel, which upgrades
#    them on an image built from the repository and moves another image
#    over to it (carried out). A new kernel version is installed next to
#    the old one, a new revision of the image's own takes its place, and an
#    image that has the repository's kernel has nothing to upgrade;
#  - apt autoremove leaves the old kernel installed, to go back to
#    (simulated);
#  - where uconsole-encrypt is installed, an initramfs with only the
#    modules that the hooks ask for (MODULES=list) lets each installed
#    kernel load what it needs for Adiantum, uconsole-encrypt's cipher;
#  - an old kernel of another version is purged, and raspi-firmware
#    reinstalled;
#  - the support packages install from the repository;
#  - the repository's candidates, where it has some: apt takes none by
#    itself with their list switched on, installs them when it is asked
#    for them by the list's name, without removing a package, goes back to
#    the released versions, and installs them again;
#  - apt keeps the repository's nexmon Wi-Fi driver package also when
#    Kali's archive has a higher version of it, which a stand-in archive
#    shows, and uconsole-check tells of that version;
#  - where uconsole-wifi-firmware is installed, the driver gets its file on
#    a CM4, and Kali's again once the package is removed;
#  - where uconsole-encrypt can unlock with a security key, the initramfs
#    that its hook builds for a system with one lets cryptsetup load
#    systemd's plugin for the key's token, and libfido2 through it, and
#    its script there finds both of two keys that are added.
# After each kernel step /boot/firmware has to hold the new kernel, and
# DKMS has to have built every module for it. The image stays as it is:
# it is attached read-only, and every change goes into an overlay on the
# build volume.
#
# Runs in a privileged uconsole-kali-builder container, started by repo.ps1
# or repo.sh, with:
#   /w                    the folder with the image (read-only)
#   /site                 the repository, served to apt from 127.0.0.1:8080;
#                         with --published, the copy of the repository that
#                         is published at REPO_URL, from where apt gets it
#   /src                  this directory (apt/), for repo.env
#   /s/kali-build-cm4.sh  the image build script, for its checks of
#                         /boot/firmware and of the cipher's modules
#   /build                the build volume, for the overlay
#
# Usage: upgrade-test.sh /w/<image file> [--published]
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
IMG="${1:?usage: upgrade-test.sh /w/<image file> [--published]}"
PUBLISHED=0
[ "${2:-}" != --published ] || PUBLISHED=1
T=/build/upgrade-test
R=/r
SERVER=http://127.0.0.1:8080
ROOT_LOOP=""
BOOT_LOOP=""
SERVER_PID=""

fail() {
	echo "FAIL: $*"
	exit 1
}
expect() { # <what> <expected lines> <actual lines>
	if [ "$2" != "$3" ]; then
		echo "FAIL: $1"
		echo "expected:"
		sed 's/^/  /' <<<"${2:-(none)}"
		echo "got:"
		sed 's/^/  /' <<<"${3:-(none)}"
		exit 1
	fi
	echo "$1:"
	sed 's/^/  /' <<<"${3:-(none)}"
}

# shellcheck source=repo.env
. <(tr -d '\r' </src/repo.env)
SOURCES_PATH="/etc/apt/sources.list.d/$REPO_ORIGIN.sources"
[ -f "$IMG" ] || fail "no image at $IMG"
[ -f "/site/$KEYRING_PACKAGE.deb" ] || fail "no repository at /site"

cleanup() {
	local m
	[ -z "$SERVER_PID" ] || kill "$SERVER_PID" 2>/dev/null || true
	for m in $(awk '$2 ~ "^(/r|/lower|/bootlower)(/|$)" {print $2}' /proc/mounts | sort -r); do umount "$m" || true; done
	[ -z "$ROOT_LOOP" ] || losetup -d "$ROOT_LOOP"
	[ -z "$BOOT_LOOP" ] || losetup -d "$BOOT_LOOP"
	rm -rf "$T"
}
trap cleanup EXIT

attach() { # <partition index>: attaches it read-only, prints the loop device
	local off size dev attempt
	read -r off size < <(sfdisk -J "$IMG" | python3 -c 'import json, sys
t = json.load(sys.stdin)["partitiontable"]; p = t["partitions"][int(sys.argv[1])]; s = t.get("sectorsize", 512)
print(p["start"] * s, p["size"] * s)' "$1")
	for attempt in 1 2 3 4 5; do
		dev="$(losetup -f)"
		[ -b "$dev" ] || mknod "$dev" b 7 "${dev#/dev/loop}" 2>/dev/null || true
		if losetup -r -o "$off" --sizelimit "$size" "$dev" "$IMG"; then
			echo "$dev"
			return 0
		fi
	done
	return 1
}

ROOT_LOOP="$(attach 1)"
BOOT_LOOP="$(attach 0)"
mkdir -p /lower /bootlower "$R"
mount -o ro,noload "$ROOT_LOOP" /lower
mount -o ro "$BOOT_LOOP" /bootlower
rm -rf "$T"
mkdir -p "$T/up" "$T/wk" "$T/firmware"
mount -t overlay overlay -o "lowerdir=/lower,upperdir=$T/up,workdir=$T/wk" "$R"
cp -a /bootlower/. "$T/firmware/"
mount --bind "$T/firmware" "$R/boot/firmware"
mount --bind /dev "$R/dev"
mount --bind /dev/pts "$R/dev/pts"
mount --bind /proc "$R/proc"
mount --bind /sys "$R/sys"
rm -f "$R/etc/resolv.conf"
cp -L /etc/resolv.conf "$R/etc/resolv.conf"
printf '#!/bin/sh\nexit 101\n' >"$R/usr/sbin/policy-rc.d"
chmod +x "$R/usr/sbin/policy-rc.d"

# The image build's checks of /boot/firmware and of the cipher's modules in
# an initramfs, as they are in kali-build-cm4.sh.
sed -n -e '/^check_boot_firmware() {/,/^}/p' -e '/^check_cipher_modules() {/,/^}/p' /s/kali-build-cm4.sh >/tmp/image-checks.sh
grep -q '^check_boot_firmware() {' /tmp/image-checks.sh && grep -q '^check_cipher_modules() {' /tmp/image-checks.sh ||
	fail "kali-build-cm4.sh lacks one of its checks, check_boot_firmware and check_cipher_modules"
# shellcheck source=/dev/null
. /tmp/image-checks.sh
MNT="$R"

# The newest kernel in the repository.
NEW_DEB=""
for deb in "/site/pool/$REPO_COMPONENT"/linux-image-[0-9]*.deb; do
	if [ -z "$NEW_DEB" ] || dpkg --compare-versions "$(dpkg-deb -f "$deb" Version)" gt "$(dpkg-deb -f "$NEW_DEB" Version)"; then
		NEW_DEB="$deb"
	fi
done
[ -n "$NEW_DEB" ] || fail "no kernel package in the repository"
NEW_KREL="$(dpkg-deb -f "$NEW_DEB" Package)"
NEW_KREL="${NEW_KREL#linux-image-}"
NEW_VERSION="$(dpkg-deb -f "$NEW_DEB" Version)"
FLAVOUR="${NEW_KREL#*-}"
OLD_KREL="$(cd "$R/boot" && ls vmlinuz-*)"
OLD_KREL="${OLD_KREL#vmlinuz-}"
echo "The image runs $OLD_KREL; the repository offers $NEW_KREL, version $NEW_VERSION"

kernel_packages() { # installed kernel and header packages: "<package> <version>" lines
	{ chroot "$R" dpkg-query -W -f '${db:Status-Abbrev} ${Package} ${Version}\n' 'linux-image-*' 'linux-headers-*' 2>/dev/null || true; } |
		awk '$1 ~ /^.i/ {print $2 " " $3}' | sort
}
apt_get() { # apt-get in the image; a changed conffile keeps its local version
	chroot "$R" env LC_ALL=C apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}
simulate() { # <apt command and arguments>: a simulated run, its output into SIM
	SIM="$(chroot "$R" env LC_ALL=C "$@" 2>&1)" || fail "$* exited with an error: $SIM"
}
kernel_actions() { # what the last simulated run does to kernel and header packages
	sed -n -E -e 's/^Inst (linux-(image|headers)-[^ ]+) (\[[^]]*\] )?\(([^ ]+) .*/Inst \1 \4/p' \
		-e 's/^Remv (linux-(image|headers)-[^ ]+) .*/Remv \1/p' <<<"$SIM" | sort
}
meta_versions() { # "<package> <installed version> <candidate version>" of the meta packages
	local p
	for p in "linux-headers-$FLAVOUR" "linux-image-$FLAVOUR"; do
		echo "$p $(chroot "$R" env LC_ALL=C apt-cache policy "$p" | awk '$1 == "Installed:" {i = $2} $1 == "Candidate:" {c = $2} END {print i " " c}')"
	done
}
auto_kernel_packages() { # kernel and header packages apt marks as installed automatically
	chroot "$R" apt-mark showauto | grep -E '^linux-(image|headers)-' | sort || true
}
dkms_modules() { # <kernel release>: "<module>/<version>" of each DKMS module installed for it
	chroot "$R" dkms status -k "$1" | sed -n -E "s#^([^,]+), $1, [^:]+: installed.*#\\1#p" | sort
}
breaks_entries() { # "<package> <relation> <version>" of each entry in the new kernel package's Breaks
	dpkg-deb -f "$NEW_DEB" Breaks | tr ',' '\n' |
		sed -n -E 's/^ *([^ ]+) *\((<<|<=|=|>=|>>) *([^ )]+)\).*/\1 \2 \3/p'
}
# "Inst <package> <the repository's version>" for each installed package that
# the new kernel's Breaks names and the repository has newer. A package that
# the kernel breaks has to be among them.
breaks_upgrades() {
	local pkg op ver installed deb newest
	while read -r pkg op ver; do
		installed="$(chroot "$R" dpkg-query -W -f '${db:Status-Abbrev} ${Version}\n' "$pkg" 2>/dev/null | awk '$1 ~ /^.i/ {print $2}' || true)"
		[ -n "$installed" ] || continue
		deb="$(ls "/site/pool/$REPO_COMPONENT/${pkg}"_*.deb 2>/dev/null | head -n 1 || true)"
		newest="$([ -z "$deb" ] || dpkg-deb -f "$deb" Version)"
		if [ -n "$newest" ] && dpkg --compare-versions "$newest" gt "$installed"; then
			echo "Inst $pkg $newest"
		elif dpkg --compare-versions "$installed" "$op" "$ver"; then
			fail "the new kernel breaks $pkg $installed, and the repository has no newer $pkg" >&2
		fi
	done < <(breaks_entries) | sort
}
breaks_actions() { # what the last simulated run does to the packages that the new kernel's Breaks names
	local names
	names="$(breaks_entries | cut -d' ' -f1 | sort -u)"
	[ -n "$names" ] || return 0
	sed -n -E -e 's/^Inst ([^ ]+) (\[[^]]*\] )?\(([^ ]+) .*/Inst \1 \3/p' -e 's/^Remv ([^ ]+) .*/Remv \1/p' <<<"$SIM" |
		awk 'NR == FNR {b[$1]; next} $2 in b' <(echo "$names") - | sort
}
breaks_check() { # no installed package may be in a range the new kernel package breaks
	local field entry pkg op ver installed
	local -a entries
	field="$(dpkg-deb -f "$NEW_DEB" Breaks)"
	[ -n "$field" ] || return 0
	IFS=',' read -ra entries <<<"$field"
	for entry in "${entries[@]}"; do
		read -r pkg op ver < <(sed -E 's/^ *([^ ]+) *\((<<|<=|=|>=|>>) *([^ )]+)\).*/\1 \2 \3/' <<<"$entry")
		installed="$(chroot "$R" dpkg-query -W -f '${db:Status-Abbrev} ${Version}\n' "$pkg" 2>/dev/null | awk '$1 ~ /^.i/ {print $2}' || true)"
		if [ -z "$installed" ]; then
			echo "Breaks $pkg ($op $ver): not installed"
		elif dpkg --compare-versions "$installed" "$op" "$ver"; then
			fail "$pkg $installed is installed, which the kernel package breaks ($op $ver)"
		else
			echo "Breaks $pkg ($op $ver): $installed is installed"
		fi
	done
}
compiler_check() { # <kernel release>: no DKMS make.log of it may object to the compiler or to pahole
	local make_log n=0
	for make_log in "$R/var/lib/dkms/"*/*/"$1"/*/log/make.log; do
		[ -f "$make_log" ] || continue
		if grep -q 'the compiler differs' "$make_log"; then
			grep -A2 'the compiler differs' "$make_log"
			fail "DKMS built ${make_log#"$R"} with a compiler of another GCC major version than the kernel's"
		fi
		if grep -q 'pahole version differs' "$make_log"; then
			grep -A2 'pahole version differs' "$make_log"
			fail "DKMS built ${make_log#"$R"} with a warning about pahole, which its build does not run"
		fi
		n=$((n + 1))
	done
	[ "$n" -gt 0 ] || fail "no DKMS make.log for $1"
	echo "$n DKMS make.log files for $1, none objects to the compiler or to pahole"
}

echo "== The image as it is =="
OLD_PACKAGES="$(kernel_packages)"
OLD_IMAGE_VERSION="$(chroot "$R" dpkg-query -W -f '${Version}' "linux-image-$OLD_KREL")"
OLD_HEADERS_VERSION="$(chroot "$R" dpkg-query -W -f '${Version}' "linux-headers-$OLD_KREL")"
OLD_KERNEL_PACKAGES="$(printf '%s\n' "linux-headers-$OLD_KREL $OLD_HEADERS_VERSION" "linux-image-$OLD_KREL $OLD_IMAGE_VERSION" | sort)"
# An image built from the repository has the meta packages of its release,
# in the version of its kernel packages.
if awk -v p="linux-image-$FLAVOUR" '$1 == p {f = 1} END {exit !f}' <<<"$OLD_PACKAGES"; then
	HAS_META=1
	expect "Kernel packages, with the meta packages of the image's release" \
		"$(printf '%s\n' "$OLD_KERNEL_PACKAGES" "linux-headers-$FLAVOUR $OLD_HEADERS_VERSION" "linux-image-$FLAVOUR $OLD_IMAGE_VERSION" | sort)" "$OLD_PACKAGES"
else
	HAS_META=0
	expect "Kernel packages, without meta packages" "$OLD_KERNEL_PACKAGES" "$OLD_PACKAGES"
fi
OLD_AUTO="$(auto_kernel_packages)"
echo "Installed automatically: $(tr '\n' ' ' <<<"${OLD_AUTO:-(none)}")"
KREL="$OLD_KREL" check_boot_firmware || fail "/boot/firmware does not hold $OLD_KREL"
OLD_DKMS="$(dkms_modules "$OLD_KREL")"
[ -n "$OLD_DKMS" ] || fail "no DKMS module is installed for $OLD_KREL"
OLD_DKMS_NAMES="$(sed 's#/.*##' <<<"$OLD_DKMS" | sort -u)"
echo "DKMS modules installed for $OLD_KREL: $(tr '\n' ' ' <<<"$OLD_DKMS")"
echo "Versions in the image: $(chroot "$R" dpkg-query -W -f '${Package} ${Version}, ' apt dkms gcc initramfs-tools raspi-firmware sqv)"

echo "== Setting the image up for the repository =="
if [ "$PUBLISHED" = 1 ]; then
	REPO="$REPO_URL"
	# As on a uConsole, the keyring package comes from the published repository.
	python3 -c 'import sys, urllib.request; urllib.request.urlretrieve(sys.argv[1], sys.argv[2])' \
		"$REPO_URL/$KEYRING_PACKAGE.deb" "$R/tmp/$KEYRING_PACKAGE.deb"
	expect "The published keyring package against the repository's copy" \
		"$(sha256sum <"/site/$KEYRING_PACKAGE.deb")" "$(sha256sum <"$R/tmp/$KEYRING_PACKAGE.deb")"
else
	REPO="$SERVER"
	python3 -m http.server 8080 --bind 127.0.0.1 --directory /site >/dev/null 2>&1 &
	SERVER_PID=$!
	for _ in $(seq 50); do
		python3 -c "import urllib.request; urllib.request.urlopen('$SERVER/')" 2>/dev/null && break
		sleep 0.2
	done
	cp "/site/$KEYRING_PACKAGE.deb" "$R/tmp/"
fi
chroot "$R" dpkg -i "/tmp/$KEYRING_PACKAGE.deb"
expect "The apt source entry the keyring package installs" \
	"$(printf '%s\n' "Types: deb" "URIs: $REPO_URL" "Suites: $REPO_SUITE" "Components: $REPO_COMPONENT" \
		"Architectures: $REPO_ARCHITECTURES" "Signed-By: /usr/share/keyrings/$KEYRING_PACKAGE.gpg")" \
	"$(cat "$R$SOURCES_PATH")"
if [ "$PUBLISHED" = 0 ]; then
	# The local server stands in for the published repository.
	sed -i "s#^URIs: .*#URIs: $SERVER#" "$R$SOURCES_PATH"
fi
out="$(apt_get update 2>&1)" || { echo "$out"; fail "apt-get update failed"; }
if grep -E '^(E|Err):' <<<"$out" || grep -E '^W:' <<<"$out" | grep -F "${REPO#*://}"; then
	fail "apt-get update reported the lines above"
fi
echo "apt-get update: the repository and its signature are accepted"
chroot "$R" env LC_ALL=C apt-cache policy "linux-image-$FLAVOUR" "linux-headers-$FLAVOUR"
expect "Where the meta packages come from" \
	"$(printf '%s\n' "linux-headers-$FLAVOUR $REPO $REPO_SUITE/$REPO_COMPONENT" "linux-image-$FLAVOUR $REPO $REPO_SUITE/$REPO_COMPONENT")" \
	"$(for p in "linux-headers-$FLAVOUR" "linux-image-$FLAVOUR"; do
		echo "$p $(chroot "$R" env LC_ALL=C apt-cache policy "$p" | awk '$1 == 500 && $2 ~ /^http/ {print $2, $3; exit}')"
	done)"
NEW_ACTIONS="$(printf 'Inst %s %s\n' \
	"linux-headers-$NEW_KREL" "$NEW_VERSION" "linux-headers-$FLAVOUR" "$NEW_VERSION" \
	"linux-image-$NEW_KREL" "$NEW_VERSION" "linux-image-$FLAVOUR" "$NEW_VERSION" | sort)"
[ "$OLD_KREL $OLD_IMAGE_VERSION" != "$NEW_KREL $NEW_VERSION" ] || NEW_ACTIONS=""
if [ "$OLD_KREL" = "$NEW_KREL" ]; then
	# The packages of the same names: apt-get upgrade upgrades them, and
	# they take the place of the old ones.
	NEW_ACTIONS_UPGRADE="$NEW_ACTIONS"
	KEPT_PACKAGES=""
else
	# Packages of new names: apt-get upgrade installs none, and the old
	# ones stay.
	NEW_ACTIONS_UPGRADE=""
	KEPT_PACKAGES="$OLD_KERNEL_PACKAGES"
fi

echo "== Upgrading from an earlier release's meta packages (simulated) =="
# Stand-ins for the meta packages of an earlier release, for an image
# without them: the same names at the old kernel's version, each depending
# on the old kernel package.
stand_in() { # <image|headers> <version>: builds the stand-in into $R/tmp
	local d
	d="$(mktemp -d)"
	mkdir "$d/DEBIAN"
	printf '%s\n' "Package: linux-$1-$FLAVOUR" "Version: $2" "Architecture: arm64" \
		"Maintainer: Test <test@localhost>" "Depends: linux-$1-$OLD_KREL (= $2)" \
		"Description: stand-in for the meta package of an earlier release" >"$d/DEBIAN/control"
	chmod 0755 "$d"
	dpkg-deb --root-owner-group --build "$d" "$R/tmp/linux-$1-${FLAVOUR}_${2}_arm64.deb" >/dev/null
	rm -rf "$d"
}
if [ "$HAS_META" = 0 ]; then
	stand_in image "$OLD_IMAGE_VERSION"
	stand_in headers "$OLD_HEADERS_VERSION"
	chroot "$R" dpkg -i "/tmp/linux-image-${FLAVOUR}_${OLD_IMAGE_VERSION}_arm64.deb" "/tmp/linux-headers-${FLAVOUR}_${OLD_HEADERS_VERSION}_arm64.deb"
fi
BREAKS_UPGRADES="$(breaks_upgrades)"
expect "The meta packages: installed version, candidate version" \
	"$(printf '%s\n' "linux-headers-$FLAVOUR $OLD_HEADERS_VERSION $NEW_VERSION" "linux-image-$FLAVOUR $OLD_IMAGE_VERSION $NEW_VERSION")" \
	"$(meta_versions)"
simulate apt-get -s upgrade
expect "What apt-get upgrade, which installs no new package, does to the kernel packages" \
	"$NEW_ACTIONS_UPGRADE" "$(kernel_actions)"
simulate apt -s upgrade
expect "What apt upgrade does to the kernel packages" "$NEW_ACTIONS" "$(kernel_actions)"
expect "apt upgrade, to the installed packages that the new kernel's Breaks names" "$BREAKS_UPGRADES" "$(breaks_actions)"
simulate apt-get -s full-upgrade
expect "What apt full-upgrade does to the kernel packages" "$NEW_ACTIONS" "$(kernel_actions)"
expect "apt full-upgrade, to the installed packages that the new kernel's Breaks names" "$BREAKS_UPGRADES" "$(breaks_actions)"
if [ "$HAS_META" = 0 ]; then
	chroot "$R" dpkg --purge "linux-image-$FLAVOUR" "linux-headers-$FLAVOUR"
	expect "Kernel packages, as in the image again" "$OLD_PACKAGES" "$(kernel_packages)"
fi

echo "== Installing the meta packages =="
# DKMS gets one compiler job per 512 MiB of memory, as in the image build:
# under emulation the nexmon module needs about 380 MiB per job.
jobs="$(awk '/^MemAvailable:/ {print int($2 / (512 * 1024))}' /proc/meminfo)"
[ "$jobs" -ge 1 ] || jobs=1
mkdir -p "$R/etc/dkms/framework.conf.d"
echo "parallel_jobs=$jobs" >"$R/etc/dkms/framework.conf.d/zz-test-jobs.conf"
simulate apt-get -s install "linux-image-$FLAVOUR" "linux-headers-$FLAVOUR"
expect "What installing the meta packages does to the kernel packages" "$NEW_ACTIONS" "$(kernel_actions)"
echo "Other packages it installs or upgrades:"
grep -E '^Inst ' <<<"$SIM" | grep -v -E '^Inst linux-(image|headers)-' | sed 's/^/  /' || echo "  (none)"
expect "Packages it removes" "" "$(grep -E '^(Purg|Remv) ' <<<"$SIM" || true)"
apt_get install -y "linux-image-$FLAVOUR" "linux-headers-$FLAVOUR"
NEW_PACKAGES="$(printf '%s %s\n' \
	"linux-headers-$NEW_KREL" "$NEW_VERSION" "linux-headers-$FLAVOUR" "$NEW_VERSION" \
	"linux-image-$NEW_KREL" "$NEW_VERSION" "linux-image-$FLAVOUR" "$NEW_VERSION" | sort)"
expect "Kernel packages" "$(printf '%s\n' "$KEPT_PACKAGES" "$NEW_PACKAGES" | sed '/^$/d' | sort)" "$(kernel_packages)"
expect "Installed automatically: the new kernel, as a dependency of the meta packages, and what was before" \
	"$(printf '%s\n' "$OLD_AUTO" "linux-headers-$NEW_KREL" "linux-image-$NEW_KREL" | sed '/^$/d' | sort -u)" "$(auto_kernel_packages)"
echo "/boot: $(cd "$R/boot" && ls | tr '\n' ' ')"
KREL="$NEW_KREL" check_boot_firmware || fail "/boot/firmware does not hold $NEW_KREL"
breaks_check
NEW_DKMS="$(dkms_modules "$NEW_KREL")"
expect "DKMS modules installed for $NEW_KREL, by name the same as for $OLD_KREL" "$OLD_DKMS_NAMES" "$(sed 's#/.*##' <<<"$NEW_DKMS" | sort -u)"
echo "DKMS module versions for $NEW_KREL: $(tr '\n' ' ' <<<"$NEW_DKMS")"
echo "DKMS module versions for $OLD_KREL: $(dkms_modules "$OLD_KREL" | tr '\n' ' ')"
compiler_check "$NEW_KREL"
# apt keeps the two newest kernels from autoremove, so the old kernel stays
# to go back to.
simulate apt-get -s autoremove
expect "What apt autoremove does to the kernel packages" "" "$(kernel_actions)"

echo "== The disk encryption's cipher in an initramfs of the hooks alone =="
# With MODULES=list an initramfs holds the modules that the hooks ask for,
# as with MODULES=dep, and none of the crypto modules that MODULES=most
# adds wholesale: uconsole-encrypt's hook then has to bring what each
# installed kernel loads for Adiantum, its cipher.
ENCRYPT_VERSION="$(chroot "$R" dpkg-query -W -f '${db:Status-Abbrev} ${Version}' uconsole-encrypt 2>/dev/null | sed -n 's/^ii  *//p' || true)"
if [ -n "$ENCRYPT_VERSION" ]; then
	cp -a "$R/etc/initramfs-tools" "$R/tmp/initramfs-list"
	mkdir -p "$R/tmp/initramfs-list/conf.d"
	echo MODULES=list >"$R/tmp/initramfs-list/conf.d/zz-modules-list"
	for krel in $(printf '%s\n' "$OLD_KREL" "$NEW_KREL" | sort -u); do
		chroot "$R" mkinitramfs -d /tmp/initramfs-list -o "/tmp/initramfs-list-$krel.img" "$krel" ||
			fail "mkinitramfs failed for $krel with MODULES=list"
		echo "With uconsole-encrypt $ENCRYPT_VERSION, what modprobe finds in the initramfs of $krel:"
		KREL="$krel" check_cipher_modules "/tmp/initramfs-list-$krel.img" ||
			fail "with only the modules the hooks ask for, the initramfs of $krel cannot open a system encrypted with Adiantum"
	done
	rm -rf "$R/tmp/initramfs-list" "$R/tmp"/initramfs-list-*.img
else
	echo "uconsole-encrypt is not installed: nothing to check"
fi

echo "== Removing the old kernel =="
if [ -n "$KEPT_PACKAGES" ]; then
	apt_get purge -y "linux-image-$OLD_KREL" "linux-headers-$OLD_KREL"
	expect "Kernel packages" "$NEW_PACKAGES" "$(kernel_packages)"
	echo "/boot: $(cd "$R/boot" && ls | tr '\n' ' ')"
	echo "Left of $OLD_KREL: $(cd "$R" && ls -d boot/*"$OLD_KREL"* lib/modules/"$OLD_KREL" usr/lib/linux-image-"$OLD_KREL" var/lib/dkms/*/*/"$OLD_KREL" 2>/dev/null | tr '\n' ' ')"
	KREL="$NEW_KREL" check_boot_firmware || fail "/boot/firmware does not hold $NEW_KREL"
else
	echo "The image has no kernel of another version: nothing to remove"
fi

echo "== Reinstalling raspi-firmware =="
configured() { grep -c ' configure raspi-firmware:' "$R/var/log/dpkg.log" || true; }
before="$(configured)"
apt_get install --reinstall -y raspi-firmware
[ "$(configured)" -gt "$before" ] || fail "raspi-firmware was not configured again"
echo "raspi-firmware $(chroot "$R" dpkg-query -W -f '${Version}' raspi-firmware) was configured again"
KREL="$NEW_KREL" check_boot_firmware || fail "/boot/firmware does not hold $NEW_KREL"

echo "== Installing the support packages =="
# As on a uConsole that moves over to the repository: apt installs them
# from it and removes nothing, uconsole-audio's service is enabled, which
# on Kali takes the package's systemd preset (policy-rc.d keeps it from
# starting in the chroot), and the pinctrl that uconsole-audio and the 4G
# extension's helper call is the package's.
# A support package that is new is not released yet: it comes with the
# candidates below.
SUPPORT=()
for p in $REPO_SUPPORT_PACKAGES; do
	[ -z "$(compgen -G "/site/pool/$REPO_COMPONENT/${p}_*.deb")" ] || SUPPORT+=("$p")
done
simulate apt-get -s install "${SUPPORT[@]}"
expect "Packages installing them removes" "" "$(grep -E '^(Purg|Remv) ' <<<"$SIM" || true)"
apt_get install -y "${SUPPORT[@]}"
expect "Each support package: installed version, candidate version, where it comes from" \
	"$(for p in "${SUPPORT[@]}"; do
		v="$(dpkg-deb -f "$(ls "/site/pool/$REPO_COMPONENT/${p}"_*.deb)" Version)"
		echo "$p $v $v $REPO"
	done)" \
	"$(for p in "${SUPPORT[@]}"; do
		echo "$p $(chroot "$R" env LC_ALL=C apt-cache policy "$p" |
			awk '$1 == "Installed:" {i = $2} $1 == "Candidate:" {c = $2} $1 == 500 && $2 ~ /^http/ && !u {u = $2} END {print i, c, u}')"
	done)"
expect "The package of /usr/bin/pinctrl" "pinctrl: /usr/bin/pinctrl" "$(chroot "$R" dpkg -S /usr/bin/pinctrl)"
expect "uconsole-audio.service, as systemctl sees it" "enabled" \
	"$(chroot "$R" systemctl --root=/ is-enabled uconsole-audio.service 2>&1 || true)"

echo "== The repository's candidates =="
# Packages that are published and not released, in a list of their own
# that apt takes nothing from by itself. The package that switches the
# list on comes from the released list. Then, for the candidates of the
# packages that are installed: apt full-upgrade leaves them alone; asked
# for them by the list's name, apt installs them and removes no package;
# going back to the released versions works, and so does installing the
# candidates once more, which then stay for the checks that follow. After
# each step /boot/firmware has to hold the installed kernel, as apt rebuilds
# the initramfs when a package with an initramfs hook changes, and DKMS has
# to have every module for it. A kernel among the candidates is a new
# revision of the released one: its packages have the same names.
PROPOSED_SOURCES_PATH="/etc/apt/sources.list.d/$REPO_ORIGIN-proposed.sources"
installed_version() { # <package>: its version when it is installed
	chroot "$R" dpkg-query -W -f '${db:Status-Abbrev} ${Version}\n' "$1" 2>/dev/null | awk '$1 == "ii" {print $2}' || true
}
installed_packages() {
	chroot "$R" dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' | awk '$1 == "ii" {print $2}' | sort
}
CANDIDATES="" # "<package> <installed version> <candidate's version>" lines
NEW_NAMES=()   # the candidates that are new support packages
NEW_VERSIONS="" # "<package> <candidate's version>" lines of them
for deb in /site/pool/proposed/*.deb; do
	[ -f "$deb" ] || continue
	p="$(dpkg-deb -f "$deb" Package)"
	v="$(installed_version "$p")"
	if [ -n "$v" ]; then
		CANDIDATES+="$p $v $(dpkg-deb -f "$deb" Version)"$'\n'
	elif [[ " $REPO_SUPPORT_PACKAGES " == *" $p "* ]]; then
		NEW_NAMES+=("$p")
		NEW_VERSIONS+="$p $(dpkg-deb -f "$deb" Version)"$'\n'
	fi
done
NEW_VERSIONS="$(sort <<<"${NEW_VERSIONS%$'\n'}")"
CANDIDATES="$(sort <<<"${CANDIDATES%$'\n'}")"
if [ -z "$CANDIDATES" ]; then
	echo "The repository has no candidate of an installed package: nothing to check"
else
	echo "Candidates of installed packages (package, installed version, candidate):"
	sed 's/^/  /' <<<"$CANDIDATES"
	mapfile -t NAMES < <(cut -d' ' -f1 <<<"$CANDIDATES")
	mapfile -t RELEASED < <(awk '{print $1 "=" $2}' <<<"$CANDIDATES")
	if [ -n "$NEW_VERSIONS" ]; then
		echo "Candidates that are new support packages:"
		sed 's/^/  /' <<<"$NEW_VERSIONS"
	fi
	candidate_versions() { # "<package> <installed version>" of each package that has a candidate
		local p
		for p in "${NAMES[@]}"; do
			echo "$p $(installed_version "$p")"
		done
	}
	candidate_actions() { # what the last simulated run does to those packages
		local p
		for p in "${NAMES[@]}"; do
			sed -n -E -e "s/^Inst ($p) (\\[[^]]*\\] )?\\(([^ ]+) .*/Inst \\1 \\3/p" -e "s/^(Remv|Purg) ($p) .*/\\1 \\2/p" <<<"$SIM"
		done
	}
	check_kernel() { # <after what>: /boot/firmware and the DKMS modules of the installed kernel
		KREL="$NEW_KREL" check_boot_firmware || fail "/boot/firmware does not hold $NEW_KREL $1"
		expect "DKMS modules installed for $NEW_KREL $1, by name" "$OLD_DKMS_NAMES" \
			"$(dkms_modules "$NEW_KREL" | sed 's#/.*##' | sort -u)"
		compiler_check "$NEW_KREL"
	}
	apt_get install -y "$PROPOSED_PACKAGE"
	expect "The apt source entry of the candidates' list" \
		"$(printf '%s\n' "Types: deb" "URIs: $REPO_URL" "Suites: $REPO_PROPOSED_SUITE" "Components: $REPO_COMPONENT" \
			"Architectures: $REPO_ARCHITECTURES" "Signed-By: /usr/share/keyrings/$KEYRING_PACKAGE.gpg")" \
		"$(cat "$R$PROPOSED_SOURCES_PATH")"
	if [ "$PUBLISHED" = 0 ]; then
		sed -i "s#^URIs: .*#URIs: $SERVER#" "$R$PROPOSED_SOURCES_PATH"
	fi
	out="$(apt_get update 2>&1)" || { echo "$out"; fail "apt-get update failed with the candidates' list"; }
	if grep -E '^(E|Err):' <<<"$out" || grep -E '^W:' <<<"$out" | grep -F "${REPO#*://}"; then
		fail "apt-get update reported the lines above with the candidates' list"
	fi
	echo "apt-get update: the candidates' list and its signature are accepted"
	expect "apt's choice for each package that has a candidate: the released version, which is installed" \
		"$(cut -d' ' -f1,2 <<<"$CANDIDATES")" \
		"$(for p in "${NAMES[@]}"; do
			echo "$p $(chroot "$R" env LC_ALL=C apt-cache policy "$p" | awk '$1 == "Candidate:" {print $2}')"
		done)"
	simulate apt-get -s full-upgrade
	expect "What apt full-upgrade does to those packages, with the candidates' list switched on" "" "$(candidate_actions)"
	if grep -q "^linux-image-$FLAVOUR " <<<"$CANDIDATES"; then
		simulate apt-get -s install -t "$REPO_PROPOSED_SUITE" "linux-image-$FLAVOUR" "linux-headers-$FLAVOUR"
		expect "What asking for the kernel's two meta packages alone does to the kernel packages" \
			"$(awk '/^linux-(image|headers)-/ {print "Inst " $1 " " $3}' <<<"$CANDIDATES")" "$(kernel_actions)"
	fi

	BEFORE="$(installed_packages)"
	simulate apt-get -s install -t "$REPO_PROPOSED_SUITE" "${NAMES[@]}" "${NEW_NAMES[@]}"
	expect "Packages that installing the candidates removes" "" "$(grep -E '^(Purg|Remv) ' <<<"$SIM" || true)"
	expect "What installing the candidates does to their packages" \
		"$(awk '{print "Inst " $1 " " $3}' <<<"$CANDIDATES")" "$(candidate_actions)"
	apt_get install -y -t "$REPO_PROPOSED_SUITE" "${NAMES[@]}" "${NEW_NAMES[@]}"
	expect "Installed versions with the candidates" "$(cut -d' ' -f1,3 <<<"$CANDIDATES")" "$(candidate_versions)"
	expect "Installed versions of the new support packages" "$NEW_VERSIONS" \
		"$(for p in "${NEW_NAMES[@]}"; do echo "$p $(installed_version "$p")"; done | sort)"
	expect "Packages that are no longer installed" "" "$(comm -23 <(echo "$BEFORE") <(installed_packages))"
	check_kernel "with the candidates installed"

	simulate apt-get -s install --allow-downgrades "${RELEASED[@]}"
	expect "Packages that going back to the released versions removes" "" "$(grep -E '^(Purg|Remv) ' <<<"$SIM" || true)"
	apt_get install -y --allow-downgrades "${RELEASED[@]}"
	expect "Installed versions after going back" "$(cut -d' ' -f1,2 <<<"$CANDIDATES")" "$(candidate_versions)"
	expect "Packages that are no longer installed" "" "$(comm -23 <(echo "$BEFORE") <(installed_packages))"
	check_kernel "after going back"

	apt_get install -y -t "$REPO_PROPOSED_SUITE" "${NAMES[@]}"
	expect "Installed versions with the candidates, installed once more" "$(cut -d' ' -f1,3 <<<"$CANDIDATES")" \
		"$(candidate_versions)"
	check_kernel "with the candidates installed once more"
	simulate apt-get -s full-upgrade
	expect "What apt full-upgrade does to those packages with the candidates installed" "" "$(candidate_actions)"
fi

echo "== A higher version of the Wi-Fi driver's package in Kali's archive =="
# Kali has a package of the nexmon Wi-Fi driver of its own, for its own
# kernel. uconsole-defaults' apt preference keeps it away, so that a
# higher version of it does not take the place of the repository's. A
# local archive with the Release fields of Kali's holds a stand-in for
# such a version. With the preference, apt refuses that version and those
# of the real archive, and nothing else, and full-upgrade leaves the
# package alone; without it, full-upgrade installs the stand-in.
# uconsole-check, as installed, has to tell the one from the other.
DRIVER=brcmfmac-nexmon-dkms
DRIVER_RULE=/etc/apt/preferences.d/uconsole-nexmon
DRIVER_VERSION="$(installed_version "$DRIVER")"
DEFAULTS_VERSION="$(installed_version uconsole-defaults)"
if dpkg --compare-versions "$DEFAULTS_VERSION" ge 1.2; then
	HIGHER=99
	ARCHIVE=/tmp/kali-archive
	d="$(mktemp -d)"
	mkdir -p "$d/DEBIAN" "$R$ARCHIVE/pool" "$R$ARCHIVE/dists/kali-rolling/contrib/binary-arm64"
	printf '%s\n' "Package: $DRIVER" "Version: $HIGHER" "Architecture: all" "Maintainer: Test <test@localhost>" \
		"Description: stand-in for a later version of Kali's package" >"$d/DEBIAN/control"
	chmod 0755 "$d"
	dpkg-deb --root-owner-group --build "$d" "$R$ARCHIVE/pool/${DRIVER}_${HIGHER}_all.deb" >/dev/null
	(cd "$R$ARCHIVE" && apt-ftparchive packages pool) >"$R$ARCHIVE/dists/kali-rolling/contrib/binary-arm64/Packages"
	apt-ftparchive -o APT::FTPArchive::Release::Origin=Kali -o APT::FTPArchive::Release::Suite=kali-rolling \
		-o APT::FTPArchive::Release::Codename=kali-rolling -o APT::FTPArchive::Release::Architectures=arm64 \
		-o APT::FTPArchive::Release::Components=contrib release "$R$ARCHIVE/dists/kali-rolling" >"$d/Release"
	mv "$d/Release" "$R$ARCHIVE/dists/kali-rolling/Release"
	rm -rf "$d"
	printf '%s\n' "Types: deb" "URIs: file:$ARCHIVE" "Suites: kali-rolling" "Components: contrib" \
		"Architectures: arm64" "Trusted: yes" >"$R/etc/apt/sources.list.d/kali-archive.sources"
	out="$(apt_get update 2>&1)" || { echo "$out"; fail "apt-get update failed with the stand-in archive"; }

	driver_actions() { # what the last simulated run does to the driver's package
		sed -n -E -e "s/^Inst ($DRIVER) (\\[[^]]*\\] )?\\(([^ ]+) .*/Inst \\1 \\3/p" -e "s/^(Remv|Purg) ($DRIVER) .*/\\1 \\2/p" <<<"$SIM"
	}
	# uconsole-check knows the repository by its address, which here is the
	# local server's unless the test runs on the published repository.
	sed "s#$REPO_URL#$REPO#" "$R/usr/bin/uconsole-check" >"$R/tmp/uconsole-check"
	driver_check() { # uconsole-check's line about the driver's package
		chroot "$R" python3 /tmp/uconsole-check --no-report |
			sed -n -E 's/^  (.*[^ ]) +wifi\.driver-package +(.*)$/\1 \2/p' || true
	}
	priorities() { # of every archive, and of every version that a preference names
		chroot "$R" env LC_ALL=C apt-cache policy | sed 's/^ *//'
	}
	chroot "$R" env LC_ALL=C apt-cache policy "$DRIVER"
	# apt-cache madison lists a package's versions whatever the preferences say.
	KALI_VERSIONS="$(chroot "$R" env LC_ALL=C apt-cache madison "$DRIVER" |
		awk -F ' *[|] *' -v repo="$REPO " 'index($3, repo) != 1 {split($3, s, " "); print $2, s[1]}' | sort -u)"
	grep -q -x -F "$HIGHER file:$ARCHIVE" <<<"$KALI_VERSIONS" && grep -q 'kali\.org' <<<"$KALI_VERSIONS" ||
		fail "apt does not know both the stand-in and a version in Kali's own archive: $KALI_VERSIONS"
	WITH="$(priorities)"
	simulate apt-get -s full-upgrade
	expect "What apt full-upgrade does to $DRIVER $DRIVER_VERSION" "" "$(driver_actions)"
	expect "What uconsole-check says" "WARNING Kali has $HIGHER, the uConsole repository $DRIVER_VERSION" "$(driver_check)"
	mv "$R$DRIVER_RULE" "$R/tmp/driver-rule"
	expect "What the preference changes in apt's priorities" \
		"$(awk -v p="$DRIVER" '{print "> " p " -> " $1 " with priority -1"}' <<<"$KALI_VERSIONS" | sort -u)" \
		"$(diff <(priorities) <(echo "$WITH") | grep '^[<>]' | sort -u)"
	simulate apt-get -s full-upgrade
	expect "What apt full-upgrade does to it without the preference" "Inst $DRIVER $HIGHER" "$(driver_actions)"
	expect "What uconsole-check says without the preference" \
		"WARNING apt would install $HIGHER, not the uConsole repository's $DRIVER_VERSION" "$(driver_check)"
	mv "$R/tmp/driver-rule" "$R$DRIVER_RULE"
	rm -rf "$R/etc/apt/sources.list.d/kali-archive.sources" "${R:?}$ARCHIVE" "$R/tmp/uconsole-check"
	apt_get update >/dev/null 2>&1 || fail "apt-get update failed without the stand-in archive"
else
	echo "uconsole-defaults $DEFAULTS_VERSION does not keep Kali's package away: nothing to check"
fi

echo "== The Wi-Fi firmware of a CM4 =="
# On a CM4 the driver asks for the firmware by the board's name, which
# firmware-nexmon links to the file that update-alternatives chooses.
# uconsole-wifi-firmware's goes before firmware-nexmon's own two.
FIRMWARE=uconsole-wifi-firmware
CM4_FIRMWARE="/lib/firmware/brcm/brcmfmac43455-sdio.raspberrypi,4-compute-module.bin"
FIRMWARE_VERSION="$(installed_version "$FIRMWARE")"
if [ -n "$FIRMWARE_VERSION" ]; then
	expect "The file that the driver gets with $FIRMWARE $FIRMWARE_VERSION" \
		"/usr/lib/firmware/cypress/cyfmac43455-sdio-nexmon.bin" "$(chroot "$R" readlink -f "$CM4_FIRMWARE")"
	expect "Files of $FIRMWARE that are not as in the package" "" "$(chroot "$R" dpkg --verify "$FIRMWARE" || true)"
	apt_get remove -y "$FIRMWARE" >/dev/null
	expect "The file that the driver gets without the package: firmware-nexmon's" \
		"/usr/lib/firmware/cypress/cyfmac43455-sdio-standard.bin" "$(chroot "$R" readlink -f "$CM4_FIRMWARE")"
	apt_get install -y "$FIRMWARE=$FIRMWARE_VERSION" >/dev/null
	expect "The file that the driver gets with the package installed again" \
		"/usr/lib/firmware/cypress/cyfmac43455-sdio-nexmon.bin" "$(chroot "$R" readlink -f "$CM4_FIRMWARE")"
else
	echo "$FIRMWARE is not installed: nothing to check"
fi

echo "== A security key's parts in an initramfs =="
# Where an encrypted system has a security key, uconsole-encrypt's hook
# adds what a start needs to unlock with one: fido2-token, systemd's
# cryptsetup plugin for the key's token, and libfido2, which the plugin
# loads by itself, so that ldd does not show it. No system here is
# encrypted: a stand-in for uconsole-encrypt tells the hook of a key. The
# hook, mkinitramfs, cryptsetup, the plugin and the libraries are the
# image's, in Kali's versions of the day. In the unpacked initramfs
# fido2-token has to run, and cryptsetup, asked to open a LUKS2 volume
# with a security key's token, has to get as far as finding no key
# plugged in. uconsole-encrypt's script lists the keys that are added from
# what cryptsetup prints of the volume's header, where the plugin has a
# part: of two keys it has to list both.
ENCRYPT_VERSION="$(chroot "$R" dpkg-query -W -f '${db:Status-Abbrev} ${Version}' uconsole-encrypt 2>/dev/null | sed -n 's/^ii  *//p' || true)"
if [ -n "$ENCRYPT_VERSION" ] && dpkg --compare-versions "$ENCRYPT_VERSION" ge 1.8; then
	# uconsole-encrypt recommends the packages of a security key, which
	# apt installs with it unless it is told not to.
	expect "The packages of a security key, installed with uconsole-encrypt" \
		"$(printf '%s\n' "ii fido2-tools" "ii systemd-cryptsetup")" \
		"$(chroot "$R" dpkg-query -W -f '${db:Status-Abbrev}${Package}\n' fido2-tools systemd-cryptsetup 2>&1 | sort)"
	KEY_SETUP="$(printf '%s\n' DEVICE=/dev/mmcblk0p2 SOURCE=PARTUUID=31a490c7-02 NAME=root_crypt)"
	printf '#!/bin/sh\n[ "$*" = --key-setup ] || exit 1\ncat <<SETUP\n%s\nSETUP\n' "$KEY_SETUP" >"$R/tmp/key-setup"
	chmod +x "$R/tmp/key-setup"
	chroot "$R" env UCONSOLE_ENCRYPT_COMMAND=/tmp/key-setup mkinitramfs -o /tmp/initramfs-key.img "$NEW_KREL" ||
		fail "mkinitramfs failed for $NEW_KREL with a security key"
	chroot "$R" unmkinitramfs /tmp/initramfs-key.img /tmp/initramfs-key
	I="$R/tmp/initramfs-key"
	[ ! -d "$I/main" ] || I="$I/main"
	expect "With uconsole-encrypt $ENCRYPT_VERSION, the security key's setup in the initramfs of $NEW_KREL" \
		"$KEY_SETUP" "$(cat "$I/etc/uconsole-encrypt/key")"
	# A LUKS2 volume with a key slot and a token as systemd-cryptenroll
	# writes them for a security key whose PIN and touch open the slot.
	truncate -s 32M "$I/volume"
	printf 'the passphrase' >"$R/tmp/key-volume-passphrase"
	printf 'd2hhdCBhIHNlY3VyaXR5IGtleSB3b3VsZCBnaXZl' >"$R/tmp/key-volume-secret"
	chroot "$R" cryptsetup luksFormat --batch-mode --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
		--key-file /tmp/key-volume-passphrase "${I#"$R"}/volume"
	chroot "$R" cryptsetup luksAddKey --batch-mode --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
		--key-file /tmp/key-volume-passphrase --new-key-slot 1 "${I#"$R"}/volume" /tmp/key-volume-secret
	TOKEN='{"type":"systemd-fido2","keyslots":["1"],"fido2-credential":"dGhlIGNyZWRlbnRpYWwgb2YgYSBzZWN1cml0eSBrZXkgdGhhdCBpcyBub3QgcGx1Z2dlZCBpbg==","fido2-salt":"MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=","fido2-rp":"io.systemd.cryptsetup","fido2-clientPin-required":true,"fido2-up-required":true,"fido2-uv-required":false}'
	printf '%s' "$TOKEN" | chroot "$R" cryptsetup token import --json-file - "${I#"$R"}/volume"
	for d in dev proc sys; do
		mkdir -p "$I/$d"
		mount --bind "/$d" "$I/$d"
	done
	expect "fido2-token in the initramfs, listing the security keys that are plugged in" "exit 0" \
		"$(chroot "$I" /usr/bin/fido2-token -L 2>&1; echo "exit $?")"
	# The PIN goes nowhere: no key is plugged in.
	expect "cryptsetup in the initramfs, opening the volume with a security key and a PIN" \
		"$(printf '%s\n' "Token (type systemd-fido2) requires PIN." \
			"Token (type systemd-fido2) requires additional missing resource." \
			"Command failed with code -1 (wrong or missing parameters)." "exit 1")" \
		"$(printf '000000' | chroot "$I" /usr/sbin/cryptsetup open --test-passphrase --token-only \
			--token-type systemd-fido2 /volume 2>&1; echo "exit $?")"
	expect "cryptsetup in the initramfs, opening the volume with its passphrase" "exit 0" \
		"$(chroot "$I" /usr/sbin/cryptsetup open --test-passphrase --key-file=- /volume \
			<"$R/tmp/key-volume-passphrase" >/dev/null 2>&1; echo "exit $?")"
	printf '%s' "$TOKEN" | chroot "$R" cryptsetup token import --json-file - "${I#"$R"}/volume"
	expect "The tokens of two security keys, listed by uconsole-encrypt's script in the initramfs" \
		"$(printf '%s\n' 0 1)" \
		"$(chroot "$I" /bin/sh -c 'DEV=/volume
			eval "$(sed -n "/^key_tokens() {/,/^}/p" /scripts/local-top/uconsole-encrypt)"
			key_tokens' 2>&1)"
	for d in sys proc dev; do
		umount "$I/$d"
	done
	rm -rf "$R/tmp/initramfs-key" "$R/tmp/initramfs-key.img" "$R/tmp/key-setup" "$R/tmp"/key-volume-*
elif [ -n "$ENCRYPT_VERSION" ]; then
	echo "uconsole-encrypt $ENCRYPT_VERSION does not unlock with a security key: nothing to check"
else
	echo "uconsole-encrypt is not installed: nothing to check"
fi

echo "== Nothing left to do for the kernel and the support packages =="
simulate apt-get -s full-upgrade
expect "What apt full-upgrade does to the kernel packages" "" "$(kernel_actions)"
expect "What apt full-upgrade does to the support packages" "" \
	"$(for p in "${SUPPORT[@]}"; do grep -E "^(Inst|Remv|Purg) $p " <<<"$SIM" || true; done)"

echo "== Size of /boot/firmware against its partition =="
echo "files: $(du -sb "$T/firmware" | cut -f1) bytes; partition: $(df -B1 --output=size /bootlower | tail -n 1 | tr -d ' ') bytes"
echo "PASS"
