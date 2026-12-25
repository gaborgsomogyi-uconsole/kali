#!/bin/bash
#
# The uConsole apt repository's tool. Runs inside the uconsole-apt-tool
# container, started by repo.ps1 or repo.sh:
#
#   keygen          makes the signing key, once
#   build           assembles the repository from the kernel packages and
#                   the support packages, and signs it
#   test            runs keygen and build with a throwaway key and checks
#                   the result, with apt among others
#   test --site     checks a built repository against keyring/signing-key.asc,
#                   and against the published repository when /previous
#                   holds the one that build kept kernels of
#   upgrade-test    upgrades a uConsole image's kernel from a repository
#                   and installs the support packages (upgrade-test.sh; the
#                   container runs privileged)
#
# The wrappers mount:
#   /src        this directory (apt/), read-only
#   /key        the signing key's GnuPG home: keygen writes it, build reads it
#   /packages   the kernel packages to publish (kernel/out), read-only
#   /support-packages
#               the support packages to publish (packages/out), read-only
#   /previous   the published repository, whose kernels are kept (optional)
#   /site       the repository that test --site and upgrade-test use
#   /out        where the repository, the public key and the test repository go
#   /w, /build  the image and the build volume of upgrade-test
#
# The folders can be set through these variables, which the test uses to
# run keygen and build on throwaway folders.
set -euo pipefail

SELF="$(readlink -f "$0")"
SRC=${SRC:-/src}
KEY_DIR=${KEY_DIR:-/key}
PACKAGES_DIR=${PACKAGES_DIR:-/packages}
SUPPORT_DIR=${SUPPORT_DIR:-/support-packages}
PREVIOUS_DIR=${PREVIOUS_DIR:-/previous}
OUT_DIR=${OUT_DIR:-/out}
PUBLIC_KEY=${PUBLIC_KEY:-$SRC/keyring/signing-key.asc}

log() { echo "== $* =="; }
fail() {
	echo "ERROR: $*" >&2
	exit 1
}

# OUTPUT_OWNER (uid:gid) hands what the container wrote to the calling user
# on Linux hosts instead of leaving it root-owned.
hand_over() {
	local rc=$?
	if [ -n "${OUTPUT_OWNER:-}" ]; then
		chown -R "$OUTPUT_OWNER" "$OUT_DIR" 2>/dev/null || true
		[ "${1:-}" != keygen ] || chown -R "$OUTPUT_OWNER" "$KEY_DIR" 2>/dev/null || true
	fi
	return "$rc"
}

# repo.env may have CRLF line endings in a Windows checkout.
# shellcheck source=repo.env
. <(tr -d '\r' <"$SRC/repo.env")
for var in REPO_URL REPO_ORIGIN REPO_LABEL REPO_SUITE REPO_CODENAME REPO_COMPONENT \
	REPO_ARCHITECTURES REPO_DESCRIPTION REPO_HOMEPAGE REPO_KEEP_KERNELS REPO_KERNEL_PACKAGES REPO_SUPPORT_PACKAGES KEY_UID KEY_EXPIRE \
	KEYRING_PACKAGE KEYRING_VERSION MAINTAINER; do
	[ -n "${!var:-}" ] || fail "$var is not set in repo.env"
done

# Where the keyring package puts the public key and the apt source entry
# on a device, and where the repository keeps its files.
KEYRING_PATH="/usr/share/keyrings/$KEYRING_PACKAGE.gpg"
SOURCES_PATH="/etc/apt/sources.list.d/$REPO_ORIGIN.sources"
DIST="dists/$REPO_CODENAME"
INDEX_DIR="$DIST/$REPO_COMPONENT/binary-$REPO_ARCHITECTURES"
POOL_DIR="pool/$REPO_COMPONENT"

key_fingerprint() { # <public key file>: the fingerprint of its primary key
	GNUPGHOME="$(mktemp -d)" gpg --batch --with-colons --show-keys "$1" 2>/dev/null |
		awk -F: '$1 == "fpr" {print $10; exit}'
}

# gpg needs a home folder that only its owner can read. The key folder is
# shared from the host, where gpg may not get those permissions, so gpg
# works on a copy of it.
use_key_dir() {
	[ -d "$KEY_DIR" ] || fail "no key folder at $KEY_DIR"
	export GNUPGHOME=/tmp/gnupg
	rm -rf "$GNUPGHOME"
	mkdir -m 0700 "$GNUPGHOME"
	(cd "$KEY_DIR" && tar --exclude='./S.*' -cf - .) | tar -C "$GNUPGHOME" -xf -
	chmod -R go-rwx "$GNUPGHOME"
}

cmd_keygen() {
	local pass pass2 fpr
	[ -t 0 ] || fail "keygen asks for the key's passphrase: run it in a terminal"
	[ -d "$KEY_DIR" ] || fail "no key folder at $KEY_DIR"
	[ -z "$(ls -A "$KEY_DIR")" ] || fail "the key folder $KEY_DIR is not empty; keygen never replaces a key"
	export GNUPGHOME=/tmp/gnupg-new
	rm -rf "$GNUPGHOME"
	mkdir -m 0700 "$GNUPGHOME"
	log "Making the signing key: $KEY_UID"
	echo "The passphrase protects the secret key. Keep it apart from the key folder's backup."
	read -r -s -p "Passphrase: " pass
	echo
	read -r -s -p "Passphrase again: " pass2
	echo
	[ -n "$pass" ] || fail "the passphrase is empty"
	[ "$pass" = "$pass2" ] || fail "the two passphrases differ"
	gpg --batch --pinentry-mode loopback --passphrase-fd 3 \
		--quick-generate-key "$KEY_UID" ed25519 cert "$KEY_EXPIRE" 3<<<"$pass"
	fpr="$(gpg --batch --with-colons --list-secret-keys | awk -F: '$1 == "fpr" {print $10; exit}')"
	gpg --batch --pinentry-mode loopback --passphrase-fd 3 \
		--quick-add-key "$fpr" ed25519 sign "$KEY_EXPIRE" 3<<<"$pass"
	unset pass pass2
	mkdir -p "$OUT_DIR"
	gpg --batch --armor --export "$fpr" >"$OUT_DIR/signing-key.asc"
	gpgconf --kill all
	(cd "$GNUPGHOME" && tar --exclude='./S.*' -cf - .) | tar -C "$KEY_DIR" -xf -
	gpg --batch --list-keys --with-subkey-fingerprints "$fpr"
	echo "The key folder holds the secret key, and openpgp-revocs.d/$fpr.rev, which revokes it."
	echo "The public key is signing-key.asc in the output folder."
}

cmd_build() {
	local fpr
	[ -t 0 ] || fail "build asks for the key's passphrase: run it in a terminal"
	[ -f "$PUBLIC_KEY" ] || fail "no public key at $PUBLIC_KEY: make the key first (keygen)"
	fpr="$(key_fingerprint "$PUBLIC_KEY")"
	[ -n "$fpr" ] || fail "$PUBLIC_KEY holds no key"
	use_key_dir
	gpg --batch --list-secret-keys "$fpr" >/dev/null 2>&1 ||
		fail "the key folder has no secret key for $fpr, the key in $PUBLIC_KEY"
	build_site "$OUT_DIR/site" "$PUBLIC_KEY"
	log "Signing with $fpr"
	sign_site "$OUT_DIR/site" "$fpr"
	log "Repository in the output folder: site"
	(cd "$OUT_DIR/site/$POOL_DIR" && sha256sum -- *.deb)
}

# Assembles the repository: the packages, the indexes, the public key, the
# keyring package under a name without version for the first download, and
# a web page. Signing comes after.
build_site() { # <site folder> <public key>
	local site="$1" pub="$2" work deb n=0 pkg names
	log "Assembling the repository"
	work="$(mktemp -d)"
	mkdir "$work/candidates"
	build_keyring_package "$pub" "$work/candidates"
	for deb in "$PACKAGES_DIR"/*.deb; do
		[ -f "$deb" ] || continue
		# linux-libc-dev would compete with Kali's own package of that name.
		[ "$(dpkg-deb -f "$deb" Package)" != linux-libc-dev ] || continue
		n=$((n + 1))
		cp "$deb" "$work/candidates/new-$n.deb"
	done
	[ "$n" -gt 0 ] || fail "no kernel packages in $PACKAGES_DIR"
	# The support packages: exactly those of REPO_SUPPORT_PACKAGES.
	for deb in "$SUPPORT_DIR"/*.deb; do
		[ -f "$deb" ] || continue
		pkg="$(dpkg-deb -f "$deb" Package)"
		[[ " $REPO_SUPPORT_PACKAGES " == *" $pkg "* ]] ||
			fail "$SUPPORT_DIR holds $pkg, which REPO_SUPPORT_PACKAGES does not name"
		n=$((n + 1))
		cp "$deb" "$work/candidates/new-$n.deb"
	done
	names="$(for deb in "$work"/candidates/new-*.deb; do dpkg-deb -f "$deb" Package; done)"
	for pkg in $REPO_SUPPORT_PACKAGES; do
		grep -q -x -F "$pkg" <<<"$names" || fail "no $pkg package in $SUPPORT_DIR"
	done
	if [ -d "$PREVIOUS_DIR/pool" ]; then
		while IFS= read -r -d '' deb; do
			n=$((n + 1))
			cp "$deb" "$work/candidates/previous-$n.deb"
		done < <(find "$PREVIOUS_DIR/pool" -name '*.deb' -print0)
	fi
	rm -rf "$site"
	mkdir -p "$site/$POOL_DIR" "$site/$INDEX_DIR"
	select_packages "$work/candidates" "$site/$POOL_DIR"
	write_indexes "$site"
	cp "$site/$POOL_DIR/${KEYRING_PACKAGE}_${KEYRING_VERSION}_all.deb" "$site/$KEYRING_PACKAGE.deb"
	cp "$pub" "$site/signing-key.asc"
	# GitHub Pages serves the files as they are, without a Jekyll build.
	: >"$site/.nojekyll"
	write_web_page "$site" "$(key_fingerprint "$pub")"
	rm -rf "$work"
}

# The keyring package installs the public key where the apt source entry
# names it, and that entry, so that one package sets a uConsole up to use
# the repository. Its files carry the date of KEYRING_VERSION, so the same
# key and entry always give the same package.
build_keyring_package() { # <public key> <output folder>
	local root epoch
	epoch="$(date -u -d "${KEYRING_VERSION//./-}" +%s 2>/dev/null)" ||
		fail "KEYRING_VERSION must be a date such as 2026.12.21 (got $KEYRING_VERSION)"
	root="$(mktemp -d)"
	# The package root becomes "/" on install; mktemp makes it 0700.
	chmod 0755 "$root"
	mkdir -p "$root/DEBIAN" "$root$(dirname "$KEYRING_PATH")" "$root$(dirname "$SOURCES_PATH")"
	GNUPGHOME="$(mktemp -d)" gpg --batch --dearmor <"$1" >"$root$KEYRING_PATH"
	sources_entry >"$root$SOURCES_PATH"
	echo "$SOURCES_PATH" >"$root/DEBIAN/conffiles"
	cat >"$root/DEBIAN/control" <<EOF
Package: $KEYRING_PACKAGE
Version: $KEYRING_VERSION
Architecture: all
Maintainer: $MAINTAINER
Section: misc
Priority: optional
Description: OpenPGP key and apt source of the uConsole kernel repository
 Installs the key that signs $REPO_URL and the apt
 source entry for that repository, from which apt then installs and
 upgrades the uConsole kernel.
EOF
	chmod 0644 "$root$KEYRING_PATH" "$root$SOURCES_PATH" "$root/DEBIAN/control" "$root/DEBIAN/conffiles"
	find "$root" -exec touch -h -d "@$epoch" {} +
	SOURCE_DATE_EPOCH="$epoch" dpkg-deb --root-owner-group -Zxz --build "$root" \
		"$2/${KEYRING_PACKAGE}_${KEYRING_VERSION}_all.deb" >/dev/null
	rm -rf "$root"
}

sources_entry() {
	cat <<EOF
Types: deb
URIs: $REPO_URL
Suites: $REPO_SUITE
Components: $REPO_COMPONENT
Architectures: $REPO_ARCHITECTURES
Signed-By: $KEYRING_PATH
EOF
}

# The repository keeps the kernel and headers packages of the newest
# REPO_KEEP_KERNELS kernel versions, and of every other package (the meta
# packages, the support packages, the keyring package) only the newest
# version. A package name and version stand for one file: the same pair
# with other content is a rebuild that needs a new package revision.
select_packages() { # <candidates folder> <pool folder>
	local deb name version sha key v i start keep
	local -A file_of=() sha_of=() newest_of=()
	local -a kernel_versions=() sorted=()
	for deb in "$1"/*.deb; do
		name="$(dpkg-deb -f "$deb" Package)"
		version="$(dpkg-deb -f "$deb" Version)"
		sha="$(sha256sum "$deb" | cut -d' ' -f1)"
		key="$name $version"
		if [ -n "${sha_of[$key]:-}" ]; then
			[ "${sha_of[$key]}" = "$sha" ] ||
				fail "$name $version comes twice with different content: a rebuild needs a new package revision"
			continue
		fi
		sha_of[$key]="$sha"
		file_of[$key]="$deb"
		if [[ "$name" =~ ^linux-image-[0-9] ]]; then
			kernel_versions+=("$version")
		fi
		if [ -z "${newest_of[$name]:-}" ] || dpkg --compare-versions "$version" gt "${newest_of[$name]}"; then
			newest_of[$name]="$version"
		fi
	done
	# The kernel versions, oldest first.
	for v in "${kernel_versions[@]}"; do
		i=${#sorted[@]}
		sorted+=("$v")
		while [ "$i" -gt 0 ] && dpkg --compare-versions "${sorted[$((i - 1))]}" gt "$v"; do
			sorted[$i]="${sorted[$((i - 1))]}"
			i=$((i - 1))
		done
		sorted[$i]="$v"
	done
	start=$((${#sorted[@]} > REPO_KEEP_KERNELS ? ${#sorted[@]} - REPO_KEEP_KERNELS : 0))
	keep=" ${sorted[*]:$start} "
	for key in "${!file_of[@]}"; do
		name="${key% *}"
		version="${key#* }"
		if [[ "$name" =~ ^linux-(image|headers)-[0-9] ]]; then
			[[ "$keep" == *" $version "* ]] || continue
		else
			[ "$version" = "${newest_of[$name]}" ] || continue
		fi
		cp "${file_of[$key]}" "$2/${name}_${version#*:}_$(dpkg-deb -f "${file_of[$key]}" Architecture).deb"
	done
}

write_indexes() { # <site folder>
	local site="$1" release
	(cd "$site" && apt-ftparchive packages "$POOL_DIR") >"$site/$INDEX_DIR/Packages"
	gzip -9 -n -k "$site/$INDEX_DIR/Packages"
	xz -k "$site/$INDEX_DIR/Packages"
	release="$(mktemp)"
	apt-ftparchive \
		-o APT::FTPArchive::Release::Origin="$REPO_ORIGIN" \
		-o APT::FTPArchive::Release::Label="$REPO_LABEL" \
		-o APT::FTPArchive::Release::Suite="$REPO_SUITE" \
		-o APT::FTPArchive::Release::Codename="$REPO_CODENAME" \
		-o APT::FTPArchive::Release::Architectures="$REPO_ARCHITECTURES" \
		-o APT::FTPArchive::Release::Components="$REPO_COMPONENT" \
		-o APT::FTPArchive::Release::Description="$REPO_DESCRIPTION" \
		release "$site/$DIST" >"$release"
	mv "$release" "$site/$DIST/Release"
	chmod 0644 "$site/$DIST/Release"
}

sign_site() { # <site folder> <key fingerprint> [gpg options]
	local dist="$1/$DIST" fpr="$2"
	shift 2
	gpg "$@" --pinentry-mode loopback --local-user "$fpr" --digest-algo SHA512 \
		--clearsign --output "$dist/InRelease" "$dist/Release"
	gpg "$@" --pinentry-mode loopback --local-user "$fpr" --digest-algo SHA512 \
		--armor --detach-sign --output "$dist/Release.gpg" "$dist/Release"
}

write_web_page() { # <site folder> <key fingerprint>
	local fpr metas
	fpr="$(sed -E 's/(.{4})/\1 /g; s/ $//' <<<"$2")"
	metas="$(cd "$1/$POOL_DIR" && ls | sed -n -E 's/^(linux-(image|headers)-[^0-9_][^_]*)_.*/\1/p' | sort -u | tr '\n' ' ')"
	cat >"$1/index.html" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>uConsole apt repository</title>
</head>
<body>
<h1>uConsole apt repository</h1>
<p>$REPO_DESCRIPTION, built by <a href="$REPO_HOMEPAGE">$REPO_HOMEPAGE</a>.</p>
<h2>Using it on a uConsole</h2>
<pre>curl -fLO $REPO_URL/$KEYRING_PACKAGE.deb
sudo apt install ./$KEYRING_PACKAGE.deb
sudo apt update
sudo apt install ${metas% } $REPO_SUPPORT_PACKAGES</pre>
<p>The first package installs the key that signs this repository and the
repository's apt source entry. Key fingerprint: <code>$fpr</code></p>
</body>
</html>
EOF
}

# ---------------------------------------------------------------------------
# Tests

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

release_field() { # <Release file> <field>
	sed -n "s/^$2: //p" "$1"
}

# The kernel and headers packages that build keeps from the earlier
# repository, as "<package> <version> <SHA256>" lines. A kernel version
# stays when fewer than REPO_KEEP_KERNELS kernel versions are newer, among
# those given to build and those of the earlier repository.
earlier_kernel_packages() {
	local deb name version other newer known
	local -a debs=() versions=()
	[ -d "$PREVIOUS_DIR/pool" ] || return 0
	while IFS= read -r -d '' deb; do
		debs+=("$deb")
	done < <(find "$PREVIOUS_DIR/pool" -name '*.deb' -print0)
	for deb in "$PACKAGES_DIR"/*.deb "${debs[@]}"; do
		[ -f "$deb" ] || continue
		[[ "$(dpkg-deb -f "$deb" Package)" =~ ^linux-image-[0-9] ]] || continue
		versions+=("$(dpkg-deb -f "$deb" Version)")
	done
	for deb in "${debs[@]}"; do
		name="$(dpkg-deb -f "$deb" Package)"
		[[ "$name" =~ ^linux-(image|headers)-[0-9] ]] || continue
		version="$(dpkg-deb -f "$deb" Version)"
		newer=0
		known=0
		while IFS= read -r other; do
			if [ "$other" = "$version" ]; then
				known=1
			elif [ -n "$other" ] && dpkg --compare-versions "$other" gt "$version"; then
				newer=$((newer + 1))
			fi
		done < <(printf '%s\n' "${versions[@]}" | sort -u)
		[ "$known" = 1 ] && [ "$newer" -lt "$REPO_KEEP_KERNELS" ] || continue
		echo "$name $version $(sha256sum "$deb" | cut -d' ' -f1)"
	done | sort
}

# The repository's files against each other and against the input: the
# Release fields, the indexes the Release lists, every package the index
# lists, the packages against the kernel packages, the support packages
# and the kernel packages kept from the earlier repository, the keyring
# package, and the signatures, verified by gpg with the public key.
check_site() { # <site folder> <public key>
	local site="$1" pub="$2" release fields expected actual tmp fpr kept f key
	release="$site/$DIST/Release"
	log "Checking the repository's files"
	fields="$(printf '%s\n' Origin Label Suite Codename Architectures Components Description |
		while read -r f; do echo "$f: $(release_field "$release" "$f")"; done)"
	expected="$(printf '%s\n' "Origin: $REPO_ORIGIN" "Label: $REPO_LABEL" "Suite: $REPO_SUITE" \
		"Codename: $REPO_CODENAME" "Architectures: $REPO_ARCHITECTURES" "Components: $REPO_COMPONENT" \
		"Description: $REPO_DESCRIPTION")"
	expect "Release fields" "$expected" "$fields"

	# Each index file listed under SHA256 has that size and checksum.
	expected="$(cd "$site/$DIST" && for f in "$REPO_COMPONENT/binary-$REPO_ARCHITECTURES"/Packages*; do
		echo "$(sha256sum "$f" | cut -d' ' -f1) $(stat -c %s "$f") $f"
	done | sort -k3)"
	actual="$(awk '/^SHA256:/ {s = 1; next} /^[^ ]/ {s = 0} s {print $1, $2, $3}' "$release" | sort -k3)"
	expect "Index files and their checksums in the Release" "$expected" "$actual"

	# Each package file in the pool is in the index once, with its size
	# and checksum, and the index names no other file.
	expected="$(cd "$site" && for f in "$POOL_DIR"/*.deb; do
		echo "$f $(stat -c %s "$f") $(sha256sum "$f" | cut -d' ' -f1)"
	done | sort)"
	actual="$(awk '/^Filename: / {f = $2} /^Size: / {s = $2} /^SHA256: / {h = $2} /^$/ {print f, s, h}' \
		"$site/$INDEX_DIR/Packages" | sort)"
	expect "Package files in the index, with size and SHA256" "$expected" "$actual"
	expected="$(sha256sum <"$site/$INDEX_DIR/Packages" | cut -d' ' -f1)"
	expect "Packages.gz and Packages.xz hold the index" "$expected $expected" \
		"$(gzip -dc "$site/$INDEX_DIR/Packages.gz" | sha256sum | cut -d' ' -f1) $(xz -dc "$site/$INDEX_DIR/Packages.xz" | sha256sum | cut -d' ' -f1)"

	# The packages: the kernel packages given to build, without
	# linux-libc-dev, the support packages, the keyring package, and the
	# kernel packages kept from the earlier repository, which are that
	# repository's files.
	kept="$(earlier_kernel_packages)"
	expected="$(for f in "$PACKAGES_DIR"/*.deb "$SUPPORT_DIR"/*.deb; do
		[ "$(dpkg-deb -f "$f" Package)" = linux-libc-dev ] || echo "$(dpkg-deb -f "$f" Package) $(dpkg-deb -f "$f" Version)"
	done; echo "$KEYRING_PACKAGE $KEYRING_VERSION"; cut -s -d' ' -f1,2 <<<"$kept")"
	actual="$(awk '/^Package: / {p = $2} /^Version: / {print p, $2}' "$site/$INDEX_DIR/Packages")"
	expect "Packages in the repository" "$(sort -u <<<"$expected")" "$(sort <<<"$actual")"
	if [ -n "$kept" ]; then
		expect "Kernel packages kept from the earlier repository, with SHA256" "$kept" \
			"$(for f in "$site/$POOL_DIR"/*.deb; do
				key="$(dpkg-deb -f "$f" Package) $(dpkg-deb -f "$f" Version)"
				! cut -d' ' -f1,2 <<<"$kept" | grep -q -x -F "$key" || echo "$key $(sha256sum "$f" | cut -d' ' -f1)"
			done | sort)"
	fi
	expected="$(tr ' ' '\n' <<<"$REPO_KERNEL_PACKAGES" | sort)"
	expect "The meta packages of REPO_KERNEL_PACKAGES in the repository" "$expected" \
		"$(awk '/^Package: / {print $2}' "$site/$INDEX_DIR/Packages" | grep -x -F "$expected" | sort -u)"
	expected="$(tr ' ' '\n' <<<"$REPO_SUPPORT_PACKAGES" | sort)"
	expect "The support packages of REPO_SUPPORT_PACKAGES in the repository" "$expected" \
		"$(awk '/^Package: / {print $2}' "$site/$INDEX_DIR/Packages" | grep -x -F "$expected" | sort -u)"

	# The keyring package: the public key and the source entry, nothing else.
	tmp="$(mktemp -d)"
	actual="$(dpkg-deb -c "$site/$KEYRING_PACKAGE.deb" | awk '$1 !~ /^d/ {print $1, $2, $6}')"
	expected="$(printf '%s\n' "-rw-r--r-- root/root .$SOURCES_PATH" "-rw-r--r-- root/root .$KEYRING_PATH")"
	expect "Files of the keyring package" "$expected" "$actual"
	expect "The keyring package under its download name is the one in the pool" \
		"$(sha256sum <"$site/$POOL_DIR/${KEYRING_PACKAGE}_${KEYRING_VERSION}_all.deb")" \
		"$(sha256sum <"$site/$KEYRING_PACKAGE.deb")"
	dpkg-deb -x "$site/$KEYRING_PACKAGE.deb" "$tmp/root"
	dpkg-deb -e "$site/$KEYRING_PACKAGE.deb" "$tmp/control"
	expect "Conffiles of the keyring package" "$SOURCES_PATH" "$(cat "$tmp/control/conffiles")"
	fpr="$(key_fingerprint "$pub")"
	expect "Key in the keyring package" "$fpr" \
		"$(GNUPGHOME="$(mktemp -d)" gpg --batch --with-colons --show-keys "$tmp/root$KEYRING_PATH" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')"
	expected="$(printf '%s\n' "Types: deb" "URIs: $REPO_URL" "Suites: $REPO_SUITE" "Components: $REPO_COMPONENT" \
		"Architectures: $REPO_ARCHITECTURES" "Signed-By: /usr/share/keyrings/$KEYRING_PACKAGE.gpg")"
	expect "Source entry of the keyring package" "$expected" "$(cat "$tmp/root$SOURCES_PATH")"

	# Both signatures of the Release verify with the public key.
	export GNUPGHOME="$tmp/gnupg"
	mkdir -m 0700 "$GNUPGHOME"
	gpg --batch --quiet --import "$pub" 2>/dev/null
	gpg --batch --status-fd 1 --verify "$site/$DIST/InRelease" 2>/dev/null | grep -q "^\[GNUPG:\] VALIDSIG .* $fpr$" ||
		fail "InRelease does not carry a valid signature of $fpr"
	gpg --batch --status-fd 1 --verify "$site/$DIST/Release.gpg" "$site/$DIST/Release" 2>/dev/null |
		grep -q "^\[GNUPG:\] VALIDSIG .* $fpr$" ||
		fail "Release.gpg is not a valid signature of $fpr over Release"
	expect "Release signed in InRelease" "$(cat "$site/$DIST/Release")" \
		"$(gpg --batch --decrypt "$site/$DIST/InRelease" 2>/dev/null)"
	echo "InRelease and Release.gpg: valid signatures of $fpr"
	unset GNUPGHOME
	rm -rf "$tmp"
}

# apt, the repository's real consumer, from a web server as a uConsole
# reaches it: it accepts the repository with the keyring package's key and
# gets packages from it, and it refuses the repository or a package once
# either is tampered with.
APT_TEST=/tmp/apt-test
SERVED=/tmp/served

apt_test() { # apt-get with only the test source and state of its own
	apt-get -o Dir::Etc::SourceList=/dev/null -o Dir::Etc::SourceParts="$APT_TEST/sources" \
		-o Dir::State::Lists="$APT_TEST/lists" -o Dir::Cache="$APT_TEST/cache" \
		-o Debug::NoLocking=true "$@"
}

apt_cache_test() { # apt-cache on the same source and state
	apt-cache -o Dir::Etc::SourceList=/dev/null -o Dir::Etc::SourceParts="$APT_TEST/sources" \
		-o Dir::State::Lists="$APT_TEST/lists" -o Dir::Cache="$APT_TEST/cache" "$@"
}

serve() { # <site folder>: a fresh copy of it, served, and fresh apt state
	rm -rf "$SERVED" "$APT_TEST/lists" "$APT_TEST/cache"
	cp -a "$1" "$SERVED"
	mkdir -p "$APT_TEST/lists/partial" "$APT_TEST/cache/archives/partial"
	chown -R _apt "$APT_TEST/lists" "$APT_TEST/cache"
}

expect_refusal() { # <what> <message pattern> <apt-get arguments>
	local out rc=0
	out="$(apt_test "${@:3}" 2>&1)" || rc=$?
	if [ "$rc" -eq 0 ] || ! grep -q -E "$2" <<<"$out"; then
		echo "FAIL: $1: apt-get ${*:3} exited with $rc, expected a failure with: $2"
		sed 's/^/  /' <<<"$out"
		exit 1
	fi
	echo "$1: apt refuses it: $(grep -m 1 -E "$2" <<<"$out")"
}

resign_with_other_key() { # signs the served Release with a key of its own
	local fpr
	export GNUPGHOME="$APT_TEST/other-key"
	rm -rf "$GNUPGHOME"
	mkdir -m 0700 "$GNUPGHOME"
	gpg --batch --quiet --pinentry-mode loopback --passphrase '' \
		--quick-generate-key "someone else <other@example.org>" ed25519 sign 1d 2>/dev/null
	fpr="$(gpg --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')"
	rm -f "$SERVED/$DIST/InRelease" "$SERVED/$DIST/Release.gpg"
	sign_site "$SERVED" "$fpr" --batch --quiet --passphrase '' 2>/dev/null
	unset GNUPGHOME
}

check_apt() { # <site folder> <public key>
	local site="$1" pub="$2" server meta out deb pkg target
	local -a targets names
	log "Checking the repository with apt"
	dpkg --add-architecture "$REPO_ARCHITECTURES"
	mkdir -p "$APT_TEST/sources" "$APT_TEST/keyring" "$APT_TEST/download"
	chown _apt "$APT_TEST/download"
	dpkg-deb -x "$site/$KEYRING_PACKAGE.deb" "$APT_TEST/keyring"
	sed -e "s#^URIs: .*#URIs: http://127.0.0.1:8080#" \
		-e "s#^Signed-By: .*#Signed-By: $APT_TEST/keyring$KEYRING_PATH#" \
		"$APT_TEST/keyring$SOURCES_PATH" >"$APT_TEST/sources/test.sources"
	serve "$site"
	# The server ends with the container if a check fails.
	python3 -m http.server 8080 --bind 127.0.0.1 --directory "$SERVED" >/dev/null 2>&1 &
	server=$!
	for _ in $(seq 50); do
		python3 -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:8080/")' 2>/dev/null && break
		sleep 0.2
	done

	out="$(apt_test update 2>&1)" || { echo "$out"; fail "apt-get update failed on the repository"; }
	if grep -E '^(W|E|Err):' <<<"$out"; then
		fail "apt-get update reported the lines above"
	fi
	echo "apt-get update: the repository and its signature are accepted"
	# apt's candidate for a meta package and for each support package is the
	# version in the pool, and what apt downloads is the pool's file. A
	# package of architecture all goes by its plain name.
	deb="$(ls "$site/$POOL_DIR"/linux-image-[!0-9]*.deb | head -n 1)"
	meta="$(dpkg-deb -f "$deb" Package)"
	targets=("$KEYRING_PACKAGE")
	names=("$KEYRING_PACKAGE")
	for pkg in "$meta" $REPO_SUPPORT_PACKAGES; do
		deb="$(ls "$site/$POOL_DIR/${pkg}"_*.deb)"
		target="$pkg"
		[ "$(dpkg-deb -f "$deb" Architecture)" = all ] || target="$pkg:$REPO_ARCHITECTURES"
		expect "apt's candidate for $target" "$(dpkg-deb -f "$deb" Version)" \
			"$(apt_cache_test policy "$target" | awk '$1 == "Candidate:" {print $2}')"
		targets+=("$target")
		names+=("$pkg")
	done
	for target in "${targets[@]}"; do
		(cd "$APT_TEST/download" && apt_test download "$target" >/dev/null 2>&1) ||
			fail "apt-get download $target failed"
	done
	expect "Downloaded packages, identical to the pool's" \
		"$(cd "$site/$POOL_DIR" && for pkg in "${names[@]}"; do sha256sum "${pkg}"_*.deb; done)" \
		"$(cd "$APT_TEST/download" && for pkg in "${names[@]}"; do sha256sum "${pkg}"_*.deb; done)"

	serve "$site"
	sed -i 's/uConsole/uConsoIe/' "$SERVED/$INDEX_DIR/Packages"
	gzip -9 -n -c "$SERVED/$INDEX_DIR/Packages" >"$SERVED/$INDEX_DIR/Packages.gz"
	xz -c "$SERVED/$INDEX_DIR/Packages" >"$SERVED/$INDEX_DIR/Packages.xz"
	expect_refusal "An index changed after signing" "Hash Sum mismatch|unexpected size" update

	serve "$site"
	resign_with_other_key
	expect_refusal "A Release signed by another key" "is not signed" update

	serve "$site"
	rm -f "$SERVED/$DIST/InRelease" "$SERVED/$DIST/Release.gpg"
	expect_refusal "A Release without signature" "is not signed" update

	serve "$site"
	apt_test update >/dev/null 2>&1 || fail "apt-get update failed on the repository"
	deb="$(ls "$SERVED/$POOL_DIR/${meta}"_*.deb | head -n 1)"
	# Inverts the last byte: the file keeps its size, but not its checksum.
	python3 -c 'import sys; b = bytearray(open(sys.argv[1], "rb").read()); b[-1] ^= 0xff; open(sys.argv[1], "wb").write(b)' "$deb"
	expect_refusal "A package changed after signing" "Hash Sum mismatch" download "$meta:$REPO_ARCHITECTURES"

	kill "$server" 2>/dev/null || true
}

# A stand-in package for an earlier repository.
standin() { # <package> <version> <folder> [content]
	local root
	root="$(mktemp -d)"
	mkdir "$root/DEBIAN"
	printf 'Package: %s\nVersion: %s\nArchitecture: arm64\nMaintainer: Test <test@example.org>\nDescription: stand-in %s\n' \
		"$1" "$2" "${4:-}" >"$root/DEBIAN/control"
	dpkg-deb --root-owner-group --build "$root" "$3/${1}_${2}_arm64.deb" >/dev/null
	rm -rf "$root"
}

# Which packages build keeps, with stand-ins for an earlier repository
# holding two older kernel versions and an older version of the first
# support package: the newest REPO_KEEP_KERNELS kernel versions stay, the
# meta and support packages only at the newest version, and the same
# package version with other content stops the build.
check_selection() {
	local tmp image_deb flavour new expected v kind meta support f
	log "Checking which packages the repository keeps"
	tmp="$(mktemp -d)"
	image_deb="$(ls "$PACKAGES_DIR"/linux-image-[0-9]*.deb | head -n 1)"
	flavour="$(dpkg-deb -f "$image_deb" Package)"
	flavour="${flavour#linux-image-*-}"
	new="$(dpkg-deb -f "$image_deb" Version)"
	mkdir -p "$tmp/previous/pool/main"
	for v in 6.12.100-1 6.12.110-1; do
		for kind in image headers; do
			standin "linux-$kind-${v%-*}-$flavour" "$v" "$tmp/previous/pool/main"
			standin "linux-$kind-$flavour" "$v" "$tmp/previous/pool/main"
		done
	done
	read -r support _ <<<"$REPO_SUPPORT_PACKAGES"
	standin "$support" 0.1-1 "$tmp/previous/pool/main"
	PREVIOUS_DIR="$tmp/previous" build_site "$tmp/site" "$PUBLIC_KEY" >/dev/null
	expected="$(
		for v in 6.12.110-1 "$new"; do
			for kind in image headers; do echo "linux-$kind-${v%-*}-$flavour $v"; done
		done
		for kind in image headers; do echo "linux-$kind-$flavour $new"; done
		for f in "$SUPPORT_DIR"/*.deb; do echo "$(dpkg-deb -f "$f" Package) $(dpkg-deb -f "$f" Version)"; done
		echo "$KEYRING_PACKAGE $KEYRING_VERSION"
	)"
	expect "Packages kept with two older kernel versions and an older $support in the repository" "$(sort <<<"$expected")" \
		"$(for f in "$tmp/site/$POOL_DIR"/*.deb; do echo "$(dpkg-deb -f "$f" Package) $(dpkg-deb -f "$f" Version)"; done | sort)"

	meta="linux-image-${new%-*}-$flavour"
	standin "$meta" "$new" "$tmp/previous/pool/main" "with other content"
	if (PREVIOUS_DIR="$tmp/previous" build_site "$tmp/site2" "$PUBLIC_KEY") >"$tmp/out" 2>&1; then
		fail "build accepted $meta $new twice with different content"
	fi
	grep -q "comes twice with different content" "$tmp/out" ||
		{ cat "$tmp/out"; fail "build stopped for another reason than the conflict"; }
	echo "The same package version with other content: build stops"
	rm -rf "$tmp"
}

# From the output of a site check that stopped: what it stopped at, and
# the lines it got without expecting them.
stopped_at() { # <output file>
	sed -n 's/^FAIL: //p' "$1"
}
unexpected() { # <output file>
	comm -13 <(sed -n '/^expected:$/,/^got:$/s/^  //p' "$1" | sort) <(sed -n '/^got:$/,$s/^  //p' "$1" | sort)
}
package_versions() { # <package files>: "<package> <version>" of each, sorted
	local f
	for f in "$@"; do
		echo "$(dpkg-deb -f "$f" Package) $(dpkg-deb -f "$f" Version)"
	done | sort
}

# The site check on a signed repository that keeps a kernel of an earlier
# repository. Stand-ins make the earlier repository: two older kernel
# versions with their meta packages, and a headers package of a version
# that no kernel has. The check passes with the earlier repository named,
# also once that repository holds the kernel packages given to build, as
# the published one does when only a support package changes. It stops
# when the repository is not named, as the kept packages then come from
# nowhere, and when a kept package is not the earlier repository's file.
check_kept_kernels() { # <public key> <key folder> <passphrase>
	local pub="$1" key_dir="$2" pass="$3" tmp image_deb flavour site kept v kind f
	log "Checking the site check on a repository that keeps an earlier kernel"
	tmp="$(mktemp -d)"
	image_deb="$(ls "$PACKAGES_DIR"/linux-image-[0-9]*.deb | head -n 1)"
	flavour="$(dpkg-deb -f "$image_deb" Package)"
	flavour="${flavour#linux-image-*-}"
	mkdir -p "$tmp/previous/pool/main" "$tmp/out"
	for v in 6.12.100-1 6.12.110-1; do
		for kind in image headers; do
			standin "linux-$kind-${v%-*}-$flavour" "$v" "$tmp/previous/pool/main"
			standin "linux-$kind-$flavour" "$v" "$tmp/previous/pool/main"
		done
	done
	standin "linux-headers-6.12.120-$flavour" 6.12.120-1 "$tmp/previous/pool/main"
	KEY_DIR="$key_dir" OUT_DIR="$tmp/out" PUBLIC_KEY="$pub" PREVIOUS_DIR="$tmp/previous" \
		in_terminal "$pass" bash "$SELF" build >"$tmp/build.log" 2>&1 ||
		{ cat "$tmp/build.log"; fail "build with an earlier repository failed"; }
	site="$tmp/out/site"
	kept="$(printf '%s\n' "linux-headers-6.12.110-$flavour 6.12.110-1" "linux-image-6.12.110-$flavour 6.12.110-1")"
	expect "Packages in the repository that only the earlier repository gave" "$kept" \
		"$(comm -23 <(package_versions "$site/$POOL_DIR"/*.deb) \
			<({ package_versions "$PACKAGES_DIR"/*.deb "$SUPPORT_DIR"/*.deb; echo "$KEYRING_PACKAGE $KEYRING_VERSION"; } | sort))"

	(PREVIOUS_DIR="$tmp/previous" check_site "$site" "$pub") >"$tmp/check.log" 2>&1 ||
		{ cat "$tmp/check.log"; fail "the site check stopped on a repository that keeps a kernel of the earlier repository it was given"; }
	grep -q -x -F "Kernel packages kept from the earlier repository, with SHA256: as expected" "$tmp/check.log" ||
		{ cat "$tmp/check.log"; fail "the site check did not compare the kept kernel packages"; }
	echo "With the earlier repository named: the site check passes, and compares the kept packages"

	for f in "$PACKAGES_DIR"/*.deb; do
		[ "$(dpkg-deb -f "$f" Package)" = linux-libc-dev ] || cp "$f" "$tmp/previous/pool/main/"
	done
	(PREVIOUS_DIR="$tmp/previous" check_site "$site" "$pub") >"$tmp/check.log" 2>&1 ||
		{ cat "$tmp/check.log"; fail "the site check stopped once the earlier repository held the kernel packages given to build"; }
	echo "With the kernel packages given to build in the earlier repository as well: the site check passes"

	if (PREVIOUS_DIR="$tmp/none" check_site "$site" "$pub") >"$tmp/check.log" 2>&1; then
		fail "the site check passed packages that neither build nor an earlier repository gave"
	fi
	expect "Without the earlier repository named, the site check stops at" "Packages in the repository" "$(stopped_at "$tmp/check.log")"
	expect "The packages it did not expect" "$kept" "$(unexpected "$tmp/check.log")"

	f="linux-image-6.12.110-${flavour}_6.12.110-1_arm64.deb"
	standin "linux-image-6.12.110-$flavour" 6.12.110-1 "$tmp/previous/pool/main" "with other content"
	if (PREVIOUS_DIR="$tmp/previous" check_site "$site" "$pub") >"$tmp/check.log" 2>&1; then
		fail "the site check passed a kept package that is not the earlier repository's file"
	fi
	expect "With another file of a kept package in the earlier repository, the site check stops at" \
		"Kernel packages kept from the earlier repository, with SHA256" "$(stopped_at "$tmp/check.log")"
	expect "The file it did not expect" \
		"linux-image-6.12.110-$flavour 6.12.110-1 $(sha256sum "$site/$POOL_DIR/$f" | cut -d' ' -f1)" "$(unexpected "$tmp/check.log")"
	rm -rf "$tmp"
}

# Runs a command in a terminal of its own and types the passphrase at each
# prompt for one, as a person would: once the prompt is shown and the
# terminal no longer echoes. gpg discards what was typed before that.
in_terminal() { # <passphrase> <command...>
	python3 - "$@" <<'PYTHON'
import os, pty, re, select, sys, termios
answer = sys.argv[1].encode() + b"\n"
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[2], sys.argv[2:])
seen = b""
while True:
    if select.select([fd], [], [], 0.05)[0]:
        try:
            data = os.read(fd, 4096)
        except OSError:
            break
        if not data:
            break
        sys.stdout.buffer.write(data)
        sys.stdout.buffer.flush()
        seen = (seen + data)[-200:]
    if re.search(rb"[Pp]assphrase( again)?: *$", seen):
        try:
            echo = termios.tcgetattr(fd)[3] & termios.ECHO
        except termios.error:
            break
        if not echo:
            os.write(fd, answer)
            seen = b""
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PYTHON
}

cmd_test() {
	local site pub pass=throwaway-test-passphrase
	if [ "${1:-}" = --site ]; then
		[ -f /site/$DIST/InRelease ] || fail "no signed repository at /site"
		pub="$PUBLIC_KEY"
		[ -f "$pub" ] || fail "no public key at $pub"
		site=/tmp/site
		rm -rf "$site"
		cp -a /site "$site"
		log "Checking the repository in the site folder"
	else
		log "Running keygen and build in a terminal, with a throwaway key"
		rm -rf /tmp/t
		mkdir -p /tmp/t/key /tmp/t/out
		KEY_DIR=/tmp/t/key OUT_DIR=/tmp/t/out in_terminal "$pass" bash "$SELF" keygen >/tmp/t/keygen.log 2>&1 ||
			{ cat /tmp/t/keygen.log; fail "keygen failed"; }
		KEY_DIR=/tmp/t/key OUT_DIR=/tmp/t/out PUBLIC_KEY=/tmp/t/out/signing-key.asc \
			in_terminal "$pass" bash "$SELF" build >/tmp/t/build.log 2>&1 ||
			{ cat /tmp/t/build.log; fail "build failed"; }
		pub=/tmp/t/out/signing-key.asc
		site=/tmp/t/out/site
		[ -f "/tmp/t/key/openpgp-revocs.d/$(key_fingerprint "$pub").rev" ] ||
			fail "keygen left no revocation certificate in the key folder"
		echo "keygen and build: done, the key folder holds the revocation certificate"
		# keygen leaves a key folder that holds a key as it is.
		if KEY_DIR=/tmp/t/key OUT_DIR=/tmp/t/out2 in_terminal "$pass" bash "$SELF" keygen >/tmp/t/keygen2.log 2>&1; then
			fail "keygen ran on a key folder that holds a key"
		fi
		grep -q "is not empty; keygen never replaces a key" /tmp/t/keygen2.log ||
			{ cat /tmp/t/keygen2.log; fail "keygen stopped for another reason than the key folder holding a key"; }
		echo "keygen on a key folder that holds a key: refused"
		# build signs only with the key whose public key it publishes.
		GNUPGHOME="$(mktemp -d)" bash -c 'gpg --batch --quiet --pinentry-mode loopback --passphrase "" \
			--quick-generate-key "other <other@example.org>" ed25519 sign 1d 2>/dev/null &&
			gpg --batch --armor --export 2>/dev/null' >/tmp/t/other-key.asc
		if KEY_DIR=/tmp/t/key OUT_DIR=/tmp/t/out2 PUBLIC_KEY=/tmp/t/other-key.asc \
			in_terminal "$pass" bash "$SELF" build >/tmp/t/build2.log 2>&1; then
			fail "build signed with a key folder that lacks the published key"
		fi
		grep -q "the key folder has no secret key for" /tmp/t/build2.log ||
			{ cat /tmp/t/build2.log; fail "build stopped for another reason than the missing secret key"; }
		echo "build with a public key whose secret key is not in the key folder: refused"
		# upgrade-test installs the kernel from this repository.
		rm -rf "$OUT_DIR/test-site"
		mkdir -p "$OUT_DIR"
		cp -a "$site" "$OUT_DIR/test-site"
	fi
	check_site "$site" "$pub"
	check_apt "$site" "$pub"
	if [ "${1:-}" != --site ]; then
		PUBLIC_KEY="$pub" check_selection
		check_kept_kernels "$pub" /tmp/t/key "$pass"
	fi
	echo "PASS"
}

trap 'hand_over "${1:-}"' EXIT
case "${1:-}" in
keygen) cmd_keygen ;;
build) cmd_build ;;
test) cmd_test "${2:-}" ;;
upgrade-test)
	shift
	tr -d '\r' <"$SRC/upgrade-test.sh" >/tmp/upgrade-test.sh
	bash /tmp/upgrade-test.sh "$@" </dev/null
	;;
*) fail "usage: repo-tool.sh keygen | build | test [--site] | upgrade-test <image>" ;;
esac
