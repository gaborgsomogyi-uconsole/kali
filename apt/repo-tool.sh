#!/bin/bash
#
# The uConsole apt repository's tool. Runs inside the uconsole-apt-tool
# container, started by repo.ps1 or repo.sh:
#
#   keygen          makes the signing key, once
#   build           makes a repository from the kernel packages and the
#                   support packages, and signs it: the first one, where
#                   none is published yet
#   propose         puts the packages given that are not released into the
#                   candidates' list of the published repository, and signs
#                   that list
#   release         releases the candidates of the published repository:
#                   its files move from the candidates' list to the
#                   released one
#   withdraw        empties the candidates' list of the published repository
#   test            runs keygen and the four commands above with a
#                   throwaway key and checks what they make, with apt among
#                   others
#   test --site <step>
#                   checks a repository that the step (build, propose,
#                   release or withdraw) made, against keyring/signing-key.asc,
#                   the packages given and the published repository
#   upgrade-test    upgrades a uConsole image's kernel from a repository
#                   and installs the support packages (upgrade-test.sh; the
#                   container runs privileged)
#
# The wrappers mount:
#   /src        this directory (apt/), read-only
#   /key        the signing key's GnuPG home: keygen writes it, the
#               commands that sign read it
#   /packages   the kernel packages to publish (kernel/out), read-only
#   /support-packages
#               the support packages to publish (packages/out), read-only
#   /previous   the published repository: what propose, release and
#               withdraw work on
#   /site       the repository that test --site and upgrade-test use
#   /out        where the repository, the public key and the test repository go
#   /w, /build  the image and the build volume of upgrade-test
#
# The folders can be set through these variables, which the test uses to
# run keygen and the commands that sign on throwaway folders.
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
	REPO_ARCHITECTURES REPO_DESCRIPTION REPO_PROPOSED_SUITE REPO_PROPOSED_DESCRIPTION REPO_HOMEPAGE \
	REPO_KEEP_KERNELS REPO_KERNEL_PACKAGES REPO_SUPPORT_PACKAGES KEY_UID KEY_EXPIRE \
	KEYRING_PACKAGE KEYRING_VERSION PROPOSED_PACKAGE PROPOSED_VERSION MAINTAINER; do
	[ -n "${!var:-}" ] || fail "$var is not set in repo.env"
done

# Where the keyring package puts the public key and the apt source entry
# on a device, and where the repository keeps its files.
KEYRING_PATH="/usr/share/keyrings/$KEYRING_PACKAGE.gpg"
SOURCES_PATH="/etc/apt/sources.list.d/$REPO_ORIGIN.sources"
DIST="dists/$REPO_CODENAME"
INDEX_DIR="$DIST/$REPO_COMPONENT/binary-$REPO_ARCHITECTURES"
POOL_DIR="pool/$REPO_COMPONENT"
# The repository has two lists. The released one, above, is what a
# uConsole installs and upgrades from. The candidates' list holds packages
# that are built and not released yet, in a folder of their own, and apt
# takes a package from it only when it is asked to
# (apt install -t $REPO_PROPOSED_SUITE <package>). A package gets into the
# released list as the file that was published as a candidate, and in no
# other way; the tool's own two packages, which it makes itself, are the
# exception.
PROPOSED_SOURCES_PATH="/etc/apt/sources.list.d/$REPO_ORIGIN-proposed.sources"
PROPOSED_DIST="dists/$REPO_PROPOSED_SUITE"
PROPOSED_INDEX_DIR="$PROPOSED_DIST/$REPO_COMPONENT/binary-$REPO_ARCHITECTURES"
PROPOSED_POOL_DIR="pool/proposed"
# Every package file that the repository ever held, with its SHA256, a
# line a file, as sha256sum writes it. apt tells packages apart by name
# and version alone, so a version that was published once never comes
# again with other content.
LEDGER=published.sha256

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

# What a command that signs needs: a terminal for the passphrase, and the
# secret key of the public key that the repository publishes. Sets SIGNER
# to the key's fingerprint.
signing_key() { # <command>
	[ -t 0 ] || fail "$1 asks for the key's passphrase: run it in a terminal"
	[ -f "$PUBLIC_KEY" ] || fail "no public key at $PUBLIC_KEY: make the key first (keygen)"
	SIGNER="$(key_fingerprint "$PUBLIC_KEY")"
	[ -n "$SIGNER" ] || fail "$PUBLIC_KEY holds no key"
	use_key_dir
	gpg --batch --list-secret-keys "$SIGNER" >/dev/null 2>&1 ||
		fail "the key folder has no secret key for $SIGNER, the key in $PUBLIC_KEY"
}

has_previous() {
	[ -f "$PREVIOUS_DIR/$DIST/Release" ]
}

need_previous() { # <command>
	has_previous || fail "$1 works on the published repository: name a copy of it (--previous)"
	published_intact
}

# The copy of the published repository has to be what is published, as
# the commands take its files as they are: each list's Release carries the
# key's signature, in Release.gpg and in InRelease, and names the checksums
# of the list's index files, and the index those of the package files. A
# git checkout that converts line endings, for one, leaves a copy that is
# not.
published_intact() {
	local dist pool list sum f home fpr not
	not="the copy of the published repository is not as it is published (a git checkout that converts line endings does that: clone with -c core.autocrlf=false)"
	fpr="$(key_fingerprint "$PUBLIC_KEY")"
	home="$(mktemp -d)"
	GNUPGHOME="$home" gpg --batch --quiet --import "$PUBLIC_KEY" 2>/dev/null
	for dist in "$DIST" "$PROPOSED_DIST"; do
		# A repository from before the candidates' list has the released list alone.
		[ -f "$PREVIOUS_DIR/$dist/Release" ] || continue
		list="${dist#dists/}"
		pool="$POOL_DIR"
		[ "$dist" = "$DIST" ] || pool="$PROPOSED_POOL_DIR"
		GNUPGHOME="$home" gpg --batch --status-fd 1 --verify "$PREVIOUS_DIR/$dist/Release.gpg" \
			"$PREVIOUS_DIR/$dist/Release" 2>/dev/null | grep -q "^\[GNUPG:\] VALIDSIG .* $fpr$" ||
			fail "$not: the Release of $list does not carry the signature of $fpr"
		GNUPGHOME="$home" gpg --batch --status-fd 1 --verify "$PREVIOUS_DIR/$dist/InRelease" 2>/dev/null |
			grep -q "^\[GNUPG:\] VALIDSIG .* $fpr$" ||
			fail "$not: the InRelease of $list does not carry the signature of $fpr"
		[ "$(GNUPGHOME="$home" gpg --batch --decrypt "$PREVIOUS_DIR/$dist/InRelease" 2>/dev/null)" = \
			"$(cat "$PREVIOUS_DIR/$dist/Release")" ] ||
			fail "$not: the InRelease of $list is not its Release, signed"
		while read -r sum _ f; do
			[ "$(sha256sum <"$PREVIOUS_DIR/$dist/$f" | cut -d' ' -f1)" = "$sum" ] ||
				fail "$not: $f of $list does not have the checksum that the Release names"
		done < <(awk '/^SHA256:/ {s = 1; next} /^[^ ]/ {s = 0} s {print $1, $2, $3}' "$PREVIOUS_DIR/$dist/Release")
		[ "$(awk '/^Filename: / {f = $2} /^SHA256: / {h = $2} /^$/ {print h "  " f}' \
			"$PREVIOUS_DIR/$dist/$REPO_COMPONENT/binary-$REPO_ARCHITECTURES/Packages" | sed 's#  .*/#  #' | sort)" = \
			"$(sums_of "$PREVIOUS_DIR/$pool" | sort)" ] ||
			fail "$not: the package files of $list are not the ones that its index names"
	done
	rm -rf "$home"
}

package_files() { # <folder>: the package files in it
	local f
	for f in "$1"/*.deb; do
		if [ -f "$f" ]; then
			echo "$f"
		fi
	done
}

pool_name() { # <package file>: the name it has in the repository
	local version
	version="$(dpkg-deb -f "$1" Version)"
	echo "$(dpkg-deb -f "$1" Package)_${version#*:}_$(dpkg-deb -f "$1" Architecture).deb"
}

sums_of() { # <folder>...: "<SHA256>  <file name>" of the package files in them
	local dir f
	for dir in "$@"; do
		while IFS= read -r f; do
			echo "$(sha256sum "$f" | cut -d' ' -f1)  ${f##*/}"
		done < <(package_files "$dir")
	done
}

newest_version() { # <folder> <package>: the newest version of the package among the files there
	local f version newest=""
	for f in "$1/$2"_*.deb; do
		[ -f "$f" ] && [ "$(dpkg-deb -f "$f" Package)" = "$2" ] || continue
		version="$(dpkg-deb -f "$f" Version)"
		if [ -z "$newest" ] || dpkg --compare-versions "$version" gt "$newest"; then
			newest="$version"
		fi
	done
	echo "$newest"
}

# The packages given to build and to propose: the kernel packages, without
# linux-libc-dev, which would compete with Kali's own package of that
# name, and the support packages, which are exactly those of
# REPO_SUPPORT_PACKAGES.
gather_given() { # <folder>: copies them there, as new-<n>.deb
	local to="$1" deb n=0 pkg names
	while IFS= read -r deb; do
		[ "$(dpkg-deb -f "$deb" Package)" != linux-libc-dev ] || continue
		n=$((n + 1))
		cp "$deb" "$to/new-$n.deb"
	done < <(package_files "$PACKAGES_DIR")
	[ "$n" -gt 0 ] || fail "no kernel packages in $PACKAGES_DIR"
	while IFS= read -r deb; do
		pkg="$(dpkg-deb -f "$deb" Package)"
		[[ " $REPO_SUPPORT_PACKAGES " == *" $pkg "* ]] ||
			fail "$SUPPORT_DIR holds $pkg, which REPO_SUPPORT_PACKAGES does not name"
		n=$((n + 1))
		cp "$deb" "$to/new-$n.deb"
	done < <(package_files "$SUPPORT_DIR")
	names="$(for deb in "$to"/new-*.deb; do dpkg-deb -f "$deb" Package; done)"
	for pkg in $REPO_SUPPORT_PACKAGES; do
		grep -q -x -F "$pkg" <<<"$names" || fail "no $pkg package in $SUPPORT_DIR"
	done
}

# The tool's own packages: the keyring package, and the package that
# switches the candidates' list on. Where the published repository has one
# in the version of repo.env, that file stays; otherwise the tool makes
# it, and it takes the place of an older version.
own_packages() { # <public key> <folder>: puts both there, by their names in the repository
	local pub="$1" to="$2" name version file
	while read -r name version; do
		file="${name}_${version}_all.deb"
		[ ! -f "$to/$file" ] || continue
		rm -f "$to/$name"_*_all.deb
		if [ -f "$PREVIOUS_DIR/$POOL_DIR/$file" ]; then
			cp "$PREVIOUS_DIR/$POOL_DIR/$file" "$to/$file"
		elif [ "$name" = "$KEYRING_PACKAGE" ]; then
			build_keyring_package "$pub" "$to"
		else
			build_proposed_package "$to"
		fi
	done <<EOF
$KEYRING_PACKAGE $KEYRING_VERSION
$PROPOSED_PACKAGE $PROPOSED_VERSION
EOF
}

# What the published repository ever held. One from before the ledger
# has none: its files are the first lines of the new one, as they stay in
# the released list.
previous_ledger() {
	if [ -f "$PREVIOUS_DIR/$LEDGER" ]; then
		cat "$PREVIOUS_DIR/$LEDGER"
	fi
}

write_ledger() { # <site folder>
	local site="$1" twice
	{
		if has_previous; then
			previous_ledger
		fi
		sums_of "$site/$POOL_DIR" "$site/$PROPOSED_POOL_DIR"
	} | sort -u -k2,2 -k1,1 >"$site/$LEDGER"
	twice="$(awk '{print $2}' "$site/$LEDGER" | uniq -d | head -n 1)"
	[ -z "$twice" ] ||
		fail "$twice was published once with other content: a changed package needs a new version"
}

# A list whose package files are those of the published repository keeps
# that repository's indexes and signatures as they are: who uses the list
# sees no change, and it needs no new signature.
keep_or_write_list() { # <site folder> released|proposed
	local site="$1" dist pool
	case "$2" in
	released) dist="$DIST" pool="$POOL_DIR" ;;
	proposed) dist="$PROPOSED_DIST" pool="$PROPOSED_POOL_DIR" ;;
	*) fail "no list $2" ;;
	esac
	if [ -f "$PREVIOUS_DIR/$dist/InRelease" ] &&
		[ "$(sums_of "$site/$pool")" = "$(sums_of "$PREVIOUS_DIR/$pool")" ]; then
		mkdir -p "$site/$dist"
		cp -a "$PREVIOUS_DIR/$dist/." "$site/$dist/"
		echo "The list ${dist#dists/} holds what is published: its files stay as they are"
	else
		write_list "$site" "$2"
	fi
}

# Makes the repository of the two folders of package files: the pools,
# the ledger, the lists, the public key, the keyring package under a name
# without version for the first download, and a web page. Signing comes
# after.
assemble() { # <site folder> <the released list's files> <the candidates> <public key>
	local site="$1" pub="$4" deb
	rm -rf "$site"
	mkdir -p "$site/$POOL_DIR" "$site/$PROPOSED_POOL_DIR"
	while IFS= read -r deb; do
		cp "$deb" "$site/$POOL_DIR/"
	done < <(package_files "$2")
	while IFS= read -r deb; do
		cp "$deb" "$site/$PROPOSED_POOL_DIR/"
	done < <(package_files "$3")
	write_ledger "$site"
	keep_or_write_list "$site" released
	keep_or_write_list "$site" proposed
	cp "$site/$POOL_DIR/${KEYRING_PACKAGE}_${KEYRING_VERSION}_all.deb" "$site/$KEYRING_PACKAGE.deb"
	cp "$pub" "$site/signing-key.asc"
	# GitHub Pages serves the files as they are, without a Jekyll build.
	: >"$site/.nojekyll"
	# Git keeps every file as it is in every checkout: a converted line
	# ending would break a checksum or a signature.
	echo '* -text' >"$site/.gitattributes"
	write_web_page "$site" "$(key_fingerprint "$pub")"
}

# What a command made: the files of both lists, with their SHA256.
report() { # <site folder>
	local site="$1"
	log "Repository in the output folder: site"
	echo "The released list, $REPO_SUITE:"
	sums_of "$site/$POOL_DIR" | sed 's/^/  /'
	echo "The candidates' list, $REPO_PROPOSED_SUITE:"
	if [ -n "$(package_files "$site/$PROPOSED_POOL_DIR")" ]; then
		sums_of "$site/$PROPOSED_POOL_DIR" | sed 's/^/  /'
	else
		echo "  (empty)"
	fi
}

# The first repository: every package given is released, as there is no
# published repository whose candidates' list they could go through.
cmd_build() {
	local work
	signing_key build
	! has_previous ||
		fail "a repository is published already: a new package goes through its candidates' list (propose, then release)"
	work="$(mktemp -d)"
	mkdir "$work/given" "$work/released" "$work/proposed"
	log "Making the repository"
	gather_given "$work/given"
	own_packages "$PUBLIC_KEY" "$work/given"
	select_packages "$work/given" "$work/released"
	assemble "$OUT_DIR/site" "$work/released" "$work/proposed" "$PUBLIC_KEY"
	rm -rf "$work"
	sign_site "$OUT_DIR/site" "$SIGNER"
	report "$OUT_DIR/site"
}

# The candidates are the packages given that are not released and that
# the released list would keep: a package of the released list comes again
# as the same file, any other has to be newer than the released version of
# its name, and a kernel has to be among the newest REPO_KEEP_KERNELS
# kernel versions of those that are released or given. The released list
# stays the published one, file for file.
cmd_propose() {
	local work deb name version file newest n=0
	signing_key propose
	need_previous propose
	work="$(mktemp -d)"
	mkdir "$work/given" "$work/released" "$work/proposed"
	log "Putting the packages that are not released into the candidates' list"
	gather_given "$work/given"
	while IFS= read -r deb; do
		cp "$deb" "$work/released/"
	done < <(package_files "$PREVIOUS_DIR/$POOL_DIR")
	own_packages "$PUBLIC_KEY" "$work/released"
	for deb in "$work/given"/new-*.deb; do
		name="$(dpkg-deb -f "$deb" Package)"
		version="$(dpkg-deb -f "$deb" Version)"
		file="$(pool_name "$deb")"
		if [ -f "$work/released/$file" ]; then
			cmp -s "$deb" "$work/released/$file" ||
				fail "$name $version is released, and the file given has other content: a changed package needs a new version"
			continue
		fi
		newest="$(newest_version "$work/released" "$name")"
		if [ -n "$newest" ] && ! dpkg --compare-versions "$version" gt "$newest"; then
			fail "$name $version is older than the released $newest"
		fi
		newest="$(newest_version "$work/proposed" "$name")"
		[ -z "$newest" ] || [ "$newest" = "$version" ] ||
			fail "two versions of $name are given that are not released, $newest and $version: leave the one to propose"
		cp "$deb" "$work/proposed/$file"
	done
	mkdir "$work/all" "$work/kept"
	while IFS= read -r deb; do
		n=$((n + 1))
		cp "$deb" "$work/all/package-$n.deb"
	done < <(package_files "$work/released"; package_files "$work/proposed")
	select_packages "$work/all" "$work/kept"
	while IFS= read -r deb; do
		if [ ! -f "$work/kept/${deb##*/}" ]; then
			echo "Not proposed, as the released list would not keep it: ${deb##*/}"
			rm "$deb"
		fi
	done < <(package_files "$work/proposed")
	[ -n "$(package_files "$work/proposed")" ] ||
		fail "nothing to propose: every package given is released (withdraw empties the candidates' list)"
	assemble "$OUT_DIR/site" "$work/released" "$work/proposed" "$PUBLIC_KEY"
	rm -rf "$work"
	sign_site "$OUT_DIR/site" "$SIGNER"
	report "$OUT_DIR/site"
}

# The candidates of the published repository join its released list, as
# the files that are published: none comes from a build folder. The
# released list then keeps what select_packages keeps.
cmd_release() {
	local work deb n=0
	signing_key release
	need_previous release
	[ -n "$(package_files "$PREVIOUS_DIR/$PROPOSED_POOL_DIR")" ] ||
		fail "the published repository has no candidate to release"
	work="$(mktemp -d)"
	mkdir "$work/all" "$work/released" "$work/proposed"
	log "Releasing the candidates"
	while IFS= read -r deb; do
		n=$((n + 1))
		cp "$deb" "$work/all/published-$n.deb"
	done < <(package_files "$PREVIOUS_DIR/$POOL_DIR"; package_files "$PREVIOUS_DIR/$PROPOSED_POOL_DIR")
	own_packages "$PUBLIC_KEY" "$work/all"
	select_packages "$work/all" "$work/released"
	assemble "$OUT_DIR/site" "$work/released" "$work/proposed" "$PUBLIC_KEY"
	rm -rf "$work"
	sign_site "$OUT_DIR/site" "$SIGNER"
	report "$OUT_DIR/site"
}

# The candidates' list of the published repository becomes empty. What it
# held stays in the ledger: those versions do not come again with other
# content.
cmd_withdraw() {
	local work deb
	signing_key withdraw
	need_previous withdraw
	[ -n "$(package_files "$PREVIOUS_DIR/$PROPOSED_POOL_DIR")" ] ||
		fail "the published repository has no candidate to withdraw"
	work="$(mktemp -d)"
	mkdir "$work/released" "$work/proposed"
	log "Emptying the candidates' list"
	while IFS= read -r deb; do
		cp "$deb" "$work/released/"
	done < <(package_files "$PREVIOUS_DIR/$POOL_DIR")
	own_packages "$PUBLIC_KEY" "$work/released"
	assemble "$OUT_DIR/site" "$work/released" "$work/proposed" "$PUBLIC_KEY"
	rm -rf "$work"
	sign_site "$OUT_DIR/site" "$SIGNER"
	report "$OUT_DIR/site"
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

# The package that switches the candidates' list on for a device: the apt
# source entry of that list, which names the key that the keyring package
# installs. The entry is a configuration file, so purging the package
# takes it away. Its files carry the date of PROPOSED_VERSION, so the same
# entry always gives the same package.
build_proposed_package() { # <output folder>
	local root epoch
	epoch="$(date -u -d "${PROPOSED_VERSION//./-}" +%s 2>/dev/null)" ||
		fail "PROPOSED_VERSION must be a date such as 2026.12.26 (got $PROPOSED_VERSION)"
	root="$(mktemp -d)"
	chmod 0755 "$root"
	mkdir -p "$root/DEBIAN" "$root$(dirname "$PROPOSED_SOURCES_PATH")"
	proposed_sources_entry >"$root$PROPOSED_SOURCES_PATH"
	echo "$PROPOSED_SOURCES_PATH" >"$root/DEBIAN/conffiles"
	cat >"$root/DEBIAN/control" <<EOF
Package: $PROPOSED_PACKAGE
Version: $PROPOSED_VERSION
Architecture: all
Maintainer: $MAINTAINER
Depends: $KEYRING_PACKAGE
Section: misc
Priority: optional
Description: apt source of the uConsole repository's candidates
 Installs the apt source entry of $REPO_PROPOSED_SUITE, the list of
 $REPO_URL with the packages that are built
 and not released yet. apt installs a package from that list only when it
 is asked to: apt install -t $REPO_PROPOSED_SUITE <package>. Purging this
 package removes the entry.
EOF
	chmod 0644 "$root$PROPOSED_SOURCES_PATH" "$root/DEBIAN/control" "$root/DEBIAN/conffiles"
	find "$root" -exec touch -h -d "@$epoch" {} +
	SOURCE_DATE_EPOCH="$epoch" dpkg-deb --root-owner-group -Zxz --build "$root" \
		"$1/${PROPOSED_PACKAGE}_${PROPOSED_VERSION}_all.deb" >/dev/null
	rm -rf "$root"
}

proposed_sources_entry() {
	cat <<EOF
Types: deb
URIs: $REPO_URL
Suites: $REPO_PROPOSED_SUITE
Components: $REPO_COMPONENT
Architectures: $REPO_ARCHITECTURES
Signed-By: $KEYRING_PATH
EOF
}

# The released list keeps the kernel and headers packages of the newest
# REPO_KEEP_KERNELS kernel versions, and of every other package (the meta
# packages, the support packages, the tool's own packages) only the newest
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

write_indexes() { # <site folder> <dist> <pool folder> <suite> <codename> <description> [apt-ftparchive option]...
	local site="$1" dist="$2" pool="$3" suite="$4" codename="$5" description="$6" index release
	shift 6
	index="$dist/$REPO_COMPONENT/binary-$REPO_ARCHITECTURES"
	rm -rf "${site:?}/$dist"
	mkdir -p "$site/$index" "$site/$pool"
	(cd "$site" && apt-ftparchive packages "$pool") >"$site/$index/Packages"
	gzip -9 -n -k "$site/$index/Packages"
	xz -k "$site/$index/Packages"
	release="$(mktemp)"
	apt-ftparchive \
		-o APT::FTPArchive::Release::Origin="$REPO_ORIGIN" \
		-o APT::FTPArchive::Release::Label="$REPO_LABEL" \
		-o APT::FTPArchive::Release::Suite="$suite" \
		-o APT::FTPArchive::Release::Codename="$codename" \
		-o APT::FTPArchive::Release::Architectures="$REPO_ARCHITECTURES" \
		-o APT::FTPArchive::Release::Components="$REPO_COMPONENT" \
		-o APT::FTPArchive::Release::Description="$description" \
		"$@" release "$site/$dist" >"$release"
	mv "$release" "$site/$dist/Release"
	chmod 0644 "$site/$dist/Release"
}

# The indexes and the Release file of a list. The candidates' Release file
# says "NotAutomatic: yes": apt gives such a list the priority 1, below
# that of an installed package, and takes nothing from it by itself
# (apt_preferences(5)).
write_list() { # <site folder> released|proposed
	case "$2" in
	released)
		write_indexes "$1" "$DIST" "$POOL_DIR" "$REPO_SUITE" "$REPO_CODENAME" "$REPO_DESCRIPTION"
		;;
	proposed)
		write_indexes "$1" "$PROPOSED_DIST" "$PROPOSED_POOL_DIR" "$REPO_PROPOSED_SUITE" "$REPO_PROPOSED_SUITE" \
			"$REPO_PROPOSED_DESCRIPTION" -o APT::FTPArchive::Release::NotAutomatic=yes
		;;
	*) fail "no list $2" ;;
	esac
}

sign_list() { # <site folder> <dist> <key fingerprint> [gpg options]
	local dist="$1/$2" fpr="$3"
	shift 3
	gpg "$@" --pinentry-mode loopback --local-user "$fpr" --digest-algo SHA512 \
		--clearsign --output "$dist/InRelease" "$dist/Release"
	gpg "$@" --pinentry-mode loopback --local-user "$fpr" --digest-algo SHA512 \
		--armor --detach-sign --output "$dist/Release.gpg" "$dist/Release"
}

# Signs the lists that the command wrote. A list that was kept from the
# published repository has that repository's signatures.
sign_site() { # <site folder> <key fingerprint> [gpg options]
	local site="$1" fpr="$2" dist
	shift 2
	for dist in "$DIST" "$PROPOSED_DIST"; do
		[ ! -f "$site/$dist/InRelease" ] || continue
		log "Signing the list ${dist#dists/} with $fpr"
		sign_list "$site" "$dist" "$fpr" "$@"
	done
}

write_web_page() { # <site folder> <key fingerprint>
	local fpr metas support pkg
	fpr="$(sed -E 's/(.{4})/\1 /g; s/ $//' <<<"$2")"
	metas="$(cd "$1/$POOL_DIR" && ls | sed -n -E 's/^(linux-(image|headers)-[^0-9_][^_]*)_.*/\1/p' | sort -u | tr '\n' ' ')"
	# The support packages that are released: one that is new is a candidate
	# first, and apt installs nothing when it does not find one of the names.
	support=""
	for pkg in $REPO_SUPPORT_PACKAGES; do
		[ -z "$(package_files "$1/$POOL_DIR" | grep "/${pkg}_" || true)" ] || support+=" $pkg"
	done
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
sudo apt install ${metas% }$support</pre>
<p>The first package installs the key that signs this repository and the
repository's apt source entry. Key fingerprint: <code>$fpr</code></p>
<h2>Candidates</h2>
<p>Packages that are built and not released yet are in a list of their
own, <code>$REPO_PROPOSED_SUITE</code>. apt installs a package from it
only when it is asked to, and a candidate is released as the file that is
published there.</p>
<pre>sudo apt install $PROPOSED_PACKAGE
sudo apt update
sudo apt install -t $REPO_PROPOSED_SUITE &lt;package&gt;...</pre>
<p>Name every package to try in one command with
<code>-t $REPO_PROPOSED_SUITE</code>, so that apt takes what they need
from the same list. <code>sudo apt purge $PROPOSED_PACKAGE</code> switches
the list off again.</p>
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

described() { # <folder>...: "<package> <version> <SHA256>" of the package files in them, sorted
	local dir f
	for dir in "$@"; do
		while IFS= read -r f; do
			echo "$(dpkg-deb -f "$f" Package) $(dpkg-deb -f "$f" Version) $(sha256sum "$f" | cut -d' ' -f1)"
		done < <(package_files "$dir")
	done | sort
}

given_described() { # the packages given, as gather_given takes them
	described "$PACKAGES_DIR" "$SUPPORT_DIR" | { grep -v '^linux-libc-dev ' || true; }
}

published_described() { # <pool folder>...: the published repository's packages there, without the tool's own
	described "${@/#/$PREVIOUS_DIR/}" | { grep -v -E "^($KEYRING_PACKAGE|$PROPOSED_PACKAGE) " || true; }
}

# What the released list keeps of the packages on standard input, which
# come as "<package> <version> <SHA256>" lines: the kernel and headers
# packages of the newest REPO_KEEP_KERNELS kernel versions, and of any
# other package the newest version. It counts, for each package, the
# versions that are newer.
kept() {
	local lines kernels name version sha other_name other_version newer
	lines="$(cat)"
	kernels="$(awk '$1 ~ /^linux-image-[0-9]/ {print $2}' <<<"$lines" | sort -u)"
	while read -r name version sha; do
		[ -n "$name" ] || continue
		newer=0
		if [[ "$name" =~ ^linux-(image|headers)-[0-9] ]]; then
			grep -q -x -F "$version" <<<"$kernels" || continue
			while read -r other_version; do
				if [ -n "$other_version" ] && dpkg --compare-versions "$other_version" gt "$version"; then
					newer=$((newer + 1))
				fi
			done <<<"$kernels"
			[ "$newer" -lt "$REPO_KEEP_KERNELS" ] || continue
		else
			while read -r other_name other_version _; do
				if [ "$other_name" = "$name" ] && dpkg --compare-versions "$other_version" gt "$version"; then
					newer=1
				fi
			done <<<"$lines"
			[ "$newer" -eq 0 ] || continue
		fi
		echo "$name $version $sha"
	done <<<"$lines" | sort -u
}

# What a step is to leave in the two lists, as "<package> <version>"
# lines, from what it works on: the packages given, and the published
# repository. The tool's own two packages are in the released list in the
# versions of repo.env.
expected_lists() { # <step>: sets EXPECTED_RELEASED and EXPECTED_PROPOSED
	local own
	own="$(printf '%s\n' "$KEYRING_PACKAGE $KEYRING_VERSION" "$PROPOSED_PACKAGE $PROPOSED_VERSION")"
	EXPECTED_PROPOSED=""
	case "$1" in
	build)
		EXPECTED_RELEASED="$(given_described | kept | cut -d' ' -f1,2)"
		;;
	propose)
		# The packages given that are not released, and that the released
		# list would keep next to what it holds.
		EXPECTED_RELEASED="$(published_described "$POOL_DIR" | cut -d' ' -f1,2)"
		EXPECTED_PROPOSED="$(comm -23 <(given_described | cut -d' ' -f1,2 | sort -u) <(sort <<<"$EXPECTED_RELEASED"))"
		EXPECTED_PROPOSED="$(comm -12 <(echo "$EXPECTED_PROPOSED") \
			<({ published_described "$POOL_DIR"; given_described; } | sort -u | kept | cut -d' ' -f1,2 | sort -u))"
		;;
	release)
		EXPECTED_RELEASED="$(published_described "$POOL_DIR" "$PROPOSED_POOL_DIR" | kept | cut -d' ' -f1,2)"
		;;
	withdraw)
		EXPECTED_RELEASED="$(published_described "$POOL_DIR" | cut -d' ' -f1,2)"
		;;
	*) fail "no step $1: the steps are build, propose, release and withdraw" ;;
	esac
	EXPECTED_RELEASED="$(printf '%s\n%s\n' "$EXPECTED_RELEASED" "$own" | sed '/^$/d' | sort)"
}

# A list's files against each other: the Release fields, the indexes the
# Release lists, and every package file of the list's folder in the index.
check_list() { # <site folder> <dist> <pool folder> <suite> <codename> <description> <NotAutomatic's value>
	local site="$1" dist="$2" pool="$3" list="${2#dists/}" index release fields expected actual f
	index="$dist/$REPO_COMPONENT/binary-$REPO_ARCHITECTURES"
	release="$site/$dist/Release"
	[ -f "$release" ] || fail "the repository has no list $list"
	fields="$(printf '%s\n' Origin Label Suite Codename Architectures Components Description NotAutomatic ButAutomaticUpgrades |
		while read -r f; do echo "$f: $(release_field "$release" "$f")"; done)"
	expected="$(printf '%s\n' "Origin: $REPO_ORIGIN" "Label: $REPO_LABEL" "Suite: $4" "Codename: $5" \
		"Architectures: $REPO_ARCHITECTURES" "Components: $REPO_COMPONENT" "Description: $6" "NotAutomatic: $7" \
		"ButAutomaticUpgrades: ")"
	expect "Release fields of $list" "$expected" "$fields"

	# Each index file listed under SHA256 has that size and checksum.
	expected="$(cd "$site/$dist" && for f in "$REPO_COMPONENT/binary-$REPO_ARCHITECTURES"/Packages*; do
		echo "$(sha256sum "$f" | cut -d' ' -f1) $(stat -c %s "$f") $f"
	done | sort -k3)"
	actual="$(awk '/^SHA256:/ {s = 1; next} /^[^ ]/ {s = 0} s {print $1, $2, $3}' "$release" | sort -k3)"
	expect "Index files of $list and their checksums in its Release" "$expected" "$actual"

	# Each package file of the list's folder is in the index once, with
	# its size and checksum, and the index names no other file.
	expected="$(cd "$site" && while IFS= read -r f; do
		echo "$f $(stat -c %s "$f") $(sha256sum "$f" | cut -d' ' -f1)"
	done < <(package_files "$pool") | sort)"
	actual="$(awk '/^Filename: / {f = $2} /^Size: / {s = $2} /^SHA256: / {h = $2} /^$/ {print f, s, h}' \
		"$site/$index/Packages" | sort)"
	expect "Package files in the index of $list, with size and SHA256" "$expected" "$actual"
	expected="$(sha256sum <"$site/$index/Packages" | cut -d' ' -f1)"
	expect "Packages.gz and Packages.xz of $list hold the index" "$expected $expected" \
		"$(gzip -dc "$site/$index/Packages.gz" | sha256sum | cut -d' ' -f1) $(xz -dc "$site/$index/Packages.xz" | sha256sum | cut -d' ' -f1)"
}

# One of the tool's own packages: a file, its conffile, the source entry
# in it, and what it depends on.
check_own_package() { # <package file> <what it is> <path of its source entry> <suite> <dependencies> [<path of another file>]
	local deb="$1" what="$2" entry="$3" tmp expected
	tmp="$(mktemp -d)"
	expected="$(printf '%s\n' "-rw-r--r-- root/root .$entry" ${6:+"-rw-r--r-- root/root .$6"})"
	expect "Files of $what" "$expected" "$(dpkg-deb -c "$deb" | awk '$1 !~ /^d/ {print $1, $2, $6}')"
	dpkg-deb -x "$deb" "$tmp/root"
	dpkg-deb -e "$deb" "$tmp/control"
	expect "Conffiles of $what" "$entry" "$(cat "$tmp/control/conffiles")"
	expected="$(printf '%s\n' "Types: deb" "URIs: $REPO_URL" "Suites: $4" "Components: $REPO_COMPONENT" \
		"Architectures: $REPO_ARCHITECTURES" "Signed-By: /usr/share/keyrings/$KEYRING_PACKAGE.gpg")"
	expect "Source entry of $what" "$expected" "$(cat "$tmp/root$entry")"
	expect "What $what depends on" "$5" "$(dpkg-deb -f "$deb" Depends)"
	rm -rf "$tmp"
}

# The repository's files against each other, against what the step that
# made it was given, and against the published repository that the step
# worked on: both lists, the packages in each, every package file against
# the file it was made from, a list that did not change against the
# published one, the ledger, the tool's own packages, and the signatures,
# verified by gpg with the public key.
check_site() { # <site folder> <public key> <step>
	local site="$1" pub="$2" step="$3" expected actual sources files tmp fpr name version newest dist pool
	log "Checking the repository's files, as $step leaves them"
	check_list "$site" "$DIST" "$POOL_DIR" "$REPO_SUITE" "$REPO_CODENAME" "$REPO_DESCRIPTION" ""
	check_list "$site" "$PROPOSED_DIST" "$PROPOSED_POOL_DIR" "$REPO_PROPOSED_SUITE" "$REPO_PROPOSED_SUITE" \
		"$REPO_PROPOSED_DESCRIPTION" yes

	# The packages of each list are what the step is to leave there.
	expected_lists "$step"
	expect "Packages in the released list" "$EXPECTED_RELEASED" "$(described "$site/$POOL_DIR" | cut -d' ' -f1,2)"
	expect "Packages in the candidates' list" "$EXPECTED_PROPOSED" \
		"$(described "$site/$PROPOSED_POOL_DIR" | cut -d' ' -f1,2)"
	# A candidate is newer than the released version of its package.
	while read -r name version; do
		[ -n "$name" ] || continue
		newest="$(newest_version "$site/$POOL_DIR" "$name")"
		[ -z "$newest" ] || dpkg --compare-versions "$version" gt "$newest" ||
			fail "the candidate $name $version is not newer than the released $newest"
	done < <(described "$site/$PROPOSED_POOL_DIR" | cut -d' ' -f1,2)

	# A package file that was given to the step, or that the published
	# repository holds, is that file. build and propose take files from
	# the folders given; release and withdraw take none from there.
	case "$step" in
	build) sources="$(given_described)" ;;
	propose) sources="$({
		described "$PREVIOUS_DIR/$POOL_DIR" "$PREVIOUS_DIR/$PROPOSED_POOL_DIR"
		given_described
	} | sort -u)" ;;
	*) sources="$(described "$PREVIOUS_DIR/$POOL_DIR" "$PREVIOUS_DIR/$PROPOSED_POOL_DIR")" ;;
	esac
	files="$(described "$site/$POOL_DIR" "$site/$PROPOSED_POOL_DIR")"
	expected="$(awk 'NR == FNR {have[$1 " " $2]; next} ($1 " " $2) in have' <(echo "$files") <(echo "$sources"))"
	actual="$(awk 'NR == FNR {have[$1 " " $2]; next} ($1 " " $2) in have' <(echo "$sources") <(echo "$files"))"
	expect "Package files that were given or published before, with SHA256" "$expected" "$actual"

	# A list that holds what the published repository's list holds has
	# that list's files, signatures included.
	for dist in "$DIST" "$PROPOSED_DIST"; do
		pool="$POOL_DIR"
		[ "$dist" = "$DIST" ] || pool="$PROPOSED_POOL_DIR"
		[ -f "$PREVIOUS_DIR/$dist/InRelease" ] || continue
		[ "$(sums_of "$site/$pool")" = "$(sums_of "$PREVIOUS_DIR/$pool")" ] || continue
		expect "The list ${dist#dists/} holds what is published, and its files are the published ones" \
			"$(cd "$PREVIOUS_DIR/$dist" && find . -type f -exec sha256sum {} + | sort -k2)" \
			"$(cd "$site/$dist" && find . -type f -exec sha256sum {} + | sort -k2)"
	done

	expect "What tells git to keep every file of the repository as it is" "* -text" "$(cat "$site/.gitattributes")"

	# The ledger names every package file of the repository and every one
	# of the published repository's ledger, each name once.
	expect "The ledger's lines, as sha256sum writes them, in the order of the file names" \
		"$(sort -k2,2 "$site/$LEDGER")" "$(grep -E '^[0-9a-f]{64}  [^ /]+\.deb$' "$site/$LEDGER")"
	expect "File names that the ledger has twice" "" "$(awk '{print $2}' "$site/$LEDGER" | sort | uniq -d)"
	expected="$(sums_of "$site/$POOL_DIR" "$site/$PROPOSED_POOL_DIR" | sort)"
	expect "The repository's package files in the ledger, with SHA256" "$expected" \
		"$(grep -x -F -f <(echo "$expected") "$site/$LEDGER" | sort)"
	if has_previous; then
		expected="$(previous_ledger | sort)"
		expect "The published repository's ledger in the ledger" "$expected" \
			"$(grep -x -F -f <(echo "$expected") "$site/$LEDGER" | sort)"
	fi

	expected="$(tr ' ' '\n' <<<"$REPO_KERNEL_PACKAGES" | sort)"
	expect "The meta packages of REPO_KERNEL_PACKAGES in the released list" "$expected" \
		"$(awk '/^Package: / {print $2}' "$site/$INDEX_DIR/Packages" | grep -x -F "$expected" | sort -u)"
	# A support package that is new is a candidate first: propose does not
	# leave it in the released list yet, and withdraw leaves it in none.
	if [ "$step" = build ] || [ "$step" = release ]; then
		expected="$(tr ' ' '\n' <<<"$REPO_SUPPORT_PACKAGES" | sort)"
		expect "The support packages of REPO_SUPPORT_PACKAGES in the released list" "$expected" \
			"$(awk '/^Package: / {print $2}' "$site/$INDEX_DIR/Packages" | grep -x -F "$expected" | sort -u)"
	fi

	# The web page's command is for the packages of the released list: the
	# meta packages, without the kernel versions that they bring, and the
	# support packages.
	expect "The packages in the web page's command" \
		"$(awk '/^Package: / {print $2}' "$site/$INDEX_DIR/Packages" | grep -v -E '^linux-(image|headers)-[0-9]' |
			grep -v -x -e "$KEYRING_PACKAGE" -e "$PROPOSED_PACKAGE" | sort -u)" \
		"$(sed -n '/^sudo apt update$/{n;s|^sudo apt install \(.*\)</pre>$|\1|p;q;}' "$site/index.html" | tr ' ' '\n' | sort)"

	# The tool's own packages: the keyring package holds the public key
	# and the released list's source entry, the other one the candidates'
	# source entry, and neither anything else.
	check_own_package "$site/$KEYRING_PACKAGE.deb" "the keyring package" "$SOURCES_PATH" "$REPO_SUITE" "" "$KEYRING_PATH"
	expect "The keyring package under its download name is the one in the released list" \
		"$(sha256sum <"$site/$POOL_DIR/${KEYRING_PACKAGE}_${KEYRING_VERSION}_all.deb")" \
		"$(sha256sum <"$site/$KEYRING_PACKAGE.deb")"
	tmp="$(mktemp -d)"
	dpkg-deb -x "$site/$KEYRING_PACKAGE.deb" "$tmp/root"
	fpr="$(key_fingerprint "$pub")"
	expect "Key in the keyring package" "$fpr" \
		"$(GNUPGHOME="$(mktemp -d)" gpg --batch --with-colons --show-keys "$tmp/root$KEYRING_PATH" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')"
	check_own_package "$site/$POOL_DIR/${PROPOSED_PACKAGE}_${PROPOSED_VERSION}_all.deb" \
		"the package that switches the candidates' list on" "$PROPOSED_SOURCES_PATH" "$REPO_PROPOSED_SUITE" "$KEYRING_PACKAGE"

	# Both signatures of each list's Release verify with the public key.
	export GNUPGHOME="$tmp/gnupg"
	mkdir -m 0700 "$GNUPGHOME"
	gpg --batch --quiet --import "$pub" 2>/dev/null
	for dist in "$DIST" "$PROPOSED_DIST"; do
		gpg --batch --status-fd 1 --verify "$site/$dist/InRelease" 2>/dev/null | grep -q "^\[GNUPG:\] VALIDSIG .* $fpr$" ||
			fail "InRelease of ${dist#dists/} does not carry a valid signature of $fpr"
		gpg --batch --status-fd 1 --verify "$site/$dist/Release.gpg" "$site/$dist/Release" 2>/dev/null |
			grep -q "^\[GNUPG:\] VALIDSIG .* $fpr$" ||
			fail "Release.gpg of ${dist#dists/} is not a valid signature of $fpr over Release"
		expect "Release of ${dist#dists/} signed in InRelease" "$(cat "$site/$dist/Release")" \
			"$(gpg --batch --decrypt "$site/$dist/InRelease" 2>/dev/null)"
		echo "InRelease and Release.gpg of ${dist#dists/}: valid signatures of $fpr"
	done
	unset GNUPGHOME
	rm -rf "$tmp"
}

# apt, the repository's real consumer, from a web server as a uConsole
# reaches it: it accepts the repository with the keyring package's key and
# gets packages from it, and it refuses the repository or a package once
# either is tampered with.
APT_TEST=/tmp/apt-test
SERVED=/tmp/served
SERVER=""

start_server() { # serves $SERVED; it ends with the container if a check fails
	[ -z "$SERVER" ] || return 0
	mkdir -p "$SERVED"
	python3 -m http.server 8080 --bind 127.0.0.1 --directory "$SERVED" >/dev/null 2>&1 &
	SERVER=$!
	for _ in $(seq 50); do
		python3 -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:8080/")' 2>/dev/null && break
		sleep 0.2
	done
}

stop_server() {
	[ -n "$SERVER" ] || return 0
	kill "$SERVER" 2>/dev/null || true
	wait "$SERVER" 2>/dev/null || true
	SERVER=""
}

# apt's sources: the entry of the site's keyring package, and that of the
# package that switches the candidates' list on when it is asked for, both
# pointed at the test's server and at the keyring package's key.
apt_sources() { # <site folder> [proposed]
	rm -rf "$APT_TEST/sources" "$APT_TEST/keyring" "$APT_TEST/proposed"
	mkdir -p "$APT_TEST/sources" "$APT_TEST/keyring" "$APT_TEST/proposed"
	dpkg-deb -x "$1/$KEYRING_PACKAGE.deb" "$APT_TEST/keyring"
	sed -e "s#^URIs: .*#URIs: http://127.0.0.1:8080#" \
		-e "s#^Signed-By: .*#Signed-By: $APT_TEST/keyring$KEYRING_PATH#" \
		"$APT_TEST/keyring$SOURCES_PATH" >"$APT_TEST/sources/test.sources"
	[ "${2:-}" = proposed ] || return 0
	dpkg-deb -x "$1/$POOL_DIR/${PROPOSED_PACKAGE}_${PROPOSED_VERSION}_all.deb" "$APT_TEST/proposed"
	sed -e "s#^URIs: .*#URIs: http://127.0.0.1:8080#" \
		-e "s#^Signed-By: .*#Signed-By: $APT_TEST/keyring$KEYRING_PATH#" \
		"$APT_TEST/proposed$PROPOSED_SOURCES_PATH" >"$APT_TEST/sources/proposed.sources"
}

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

resign_with_other_key() { # <dist>: signs that list's served Release with a key of its own
	local fpr
	export GNUPGHOME="$APT_TEST/other-key"
	rm -rf "$GNUPGHOME"
	mkdir -m 0700 "$GNUPGHOME"
	gpg --batch --quiet --pinentry-mode loopback --passphrase '' \
		--quick-generate-key "someone else <other@example.org>" ed25519 sign 1d 2>/dev/null
	fpr="$(gpg --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')"
	rm -f "$SERVED/$1/InRelease" "$SERVED/$1/Release.gpg"
	sign_list "$SERVED" "$1" "$fpr" --batch --quiet --passphrase '' 2>/dev/null
	unset GNUPGHOME
}

# apt-get and apt-cache with a list of installed packages of their own:
# the package files named count as installed, as dpkg records them.
apt_installed() { # <package file>...
	local f
	: >"$APT_TEST/status"
	for f in "$@"; do
		{
			dpkg-deb -f "$f" | sed '/^Package: /a Status: install ok installed'
			echo
		} >>"$APT_TEST/status"
	done
}

apt_plan() { # <apt-get arguments>: what apt would do to those packages, a line an action
	local out
	out="$(apt_test -o Dir::State::status="$APT_TEST/status" -o APT::Architecture="$REPO_ARCHITECTURES" \
		-o APT::Architectures="$REPO_ARCHITECTURES" -o Dir::Etc::Preferences=/dev/null \
		-o Dir::Etc::PreferencesParts=/dev/null -s "$@" 2>&1)" || {
		echo "apt-get -s $* failed:"
		echo "$out"
		return 0
	}
	sed -n -E -e 's/^Inst ([^ ]+) \[([^]]*)\] \(([^ ]+) .*/\1 \2 -> \3/p' -e 's/^Inst ([^ ]+) \(([^ ]+) .*/\1 new \2/p' \
		-e 's/^Remv ([^ ]+) .*/REMOVES \1/p' <<<"$out" | sort
}

apt_versions() { # <package>: "<version> <priority>" of each version apt knows of it, and "candidate <version>"
	apt_cache_test -o Dir::State::status="$APT_TEST/status" -o APT::Architecture="$REPO_ARCHITECTURES" \
		-o APT::Architectures="$REPO_ARCHITECTURES" -o Dir::Etc::Preferences=/dev/null \
		-o Dir::Etc::PreferencesParts=/dev/null policy "$1" |
		awk '$1 == "Candidate:" {print "candidate", $2} $1 == "***" && NF == 3 {print $2, $3} $1 != "***" && NF == 2 && $2 ~ /^-?[0-9]+$/ && $1 !~ /:$/ {print $1, $2}' | sort
}

check_apt() { # <site folder> <public key>
	local site="$1" pub="$2" meta out deb pkg target
	local -a targets names
	log "Checking the repository with apt"
	dpkg --add-architecture "$REPO_ARCHITECTURES"
	rm -rf "$APT_TEST/download"
	mkdir -p "$APT_TEST/download"
	chown _apt "$APT_TEST/download"
	apt_sources "$site"
	serve "$site"
	start_server

	out="$(apt_test update 2>&1)" || { echo "$out"; fail "apt-get update failed on the repository"; }
	if grep -E '^(W|E|Err):' <<<"$out"; then
		fail "apt-get update reported the lines above"
	fi
	echo "apt-get update: the repository and its signature are accepted"
	# apt's candidate for a meta package and for each released support
	# package is the version in the pool, and what apt downloads is the
	# pool's file. A package of architecture all goes by its plain name.
	deb="$(ls "$site/$POOL_DIR"/linux-image-[!0-9]*.deb | head -n 1)"
	meta="$(dpkg-deb -f "$deb" Package)"
	targets=("$KEYRING_PACKAGE")
	names=("$KEYRING_PACKAGE")
	for pkg in "$meta" $REPO_SUPPORT_PACKAGES; do
		deb="$(package_files "$site/$POOL_DIR" | grep "/${pkg}_" || true)"
		[ -n "$deb" ] || continue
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
	check_apt_candidates "$site"

	serve "$site"
	sed -i 's/uConsole/uConsoIe/' "$SERVED/$INDEX_DIR/Packages"
	gzip -9 -n -c "$SERVED/$INDEX_DIR/Packages" >"$SERVED/$INDEX_DIR/Packages.gz"
	xz -c "$SERVED/$INDEX_DIR/Packages" >"$SERVED/$INDEX_DIR/Packages.xz"
	expect_refusal "An index changed after signing" "Hash Sum mismatch|unexpected size" update

	serve "$site"
	resign_with_other_key "$DIST"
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

	stop_server
}

# The candidates' list, as apt sees it through the entry of the package
# that switches it on. Without that entry apt knows no candidate. With it,
# apt knows each candidate at the priority 1, below every other version,
# so that the version it would install stays the released one, or is the
# candidate where no version is released; asked for the list by name, it
# downloads the candidate, which is the pool's file.
# And apt refuses the list once it is tampered with, as it refuses the
# released one.
check_apt_candidates() { # <site folder>: run by check_apt, on its server and its sources
	local site="$1" out deb pkg version target released
	local -a debs=()
	while IFS= read -r deb; do
		debs+=("$deb")
	done < <(package_files "$site/$PROPOSED_POOL_DIR")
	: >"$APT_TEST/status"
	for deb in "${debs[@]}"; do
		pkg="$(dpkg-deb -f "$deb" Package)"
		version="$(dpkg-deb -f "$deb" Version)"
		target="$pkg"
		[ "$(dpkg-deb -f "$deb" Architecture)" = all ] || target="$pkg:$REPO_ARCHITECTURES"
		if apt_versions "$target" | grep -q -x -F "$version 1"; then
			fail "apt knows the candidate $pkg $version without the entry of the candidates' list"
		fi
	done
	echo "Without the entry of the candidates' list: apt knows none of the ${#debs[@]} candidates"

	apt_sources "$site" proposed
	serve "$site"
	out="$(apt_test update 2>&1)" || { echo "$out"; fail "apt-get update failed with the candidates' list"; }
	if grep -E '^(W|E|Err):' <<<"$out"; then
		fail "apt-get update reported the lines above with the candidates' list"
	fi
	echo "apt-get update: the candidates' list and its signature are accepted"
	rm -rf "$APT_TEST/download-proposed"
	mkdir -p "$APT_TEST/download-proposed"
	chown _apt "$APT_TEST/download-proposed"
	for deb in "${debs[@]}"; do
		pkg="$(dpkg-deb -f "$deb" Package)"
		version="$(dpkg-deb -f "$deb" Version)"
		target="$pkg"
		[ "$(dpkg-deb -f "$deb" Architecture)" = all ] || target="$pkg:$REPO_ARCHITECTURES"
		released="$(newest_version "$site/$POOL_DIR" "$pkg")"
		expect "apt's versions of $target, with their priorities" \
			"$(printf '%s\n' "$version 1" ${released:+"$released 500"} "candidate ${released:-$version}" | sort)" \
			"$(apt_versions "$target")"
		(cd "$APT_TEST/download-proposed" && apt_test download -t "$REPO_PROPOSED_SUITE" "$target" >/dev/null 2>&1) ||
			fail "apt-get download -t $REPO_PROPOSED_SUITE $target failed"
	done
	if [ "${#debs[@]}" -gt 0 ]; then
		expect "Downloaded candidates, identical to the pool's" \
			"$(cd "$site/$PROPOSED_POOL_DIR" && sha256sum -- *.deb)" \
			"$(cd "$APT_TEST/download-proposed" && sha256sum -- *.deb)"
	fi

	# apt does not fetch an index that the signed Release tells to be empty.
	if [ "${#debs[@]}" -gt 0 ]; then
		serve "$site"
		echo >>"$SERVED/$PROPOSED_INDEX_DIR/Packages"
		gzip -9 -n -c "$SERVED/$PROPOSED_INDEX_DIR/Packages" >"$SERVED/$PROPOSED_INDEX_DIR/Packages.gz"
		xz -c "$SERVED/$PROPOSED_INDEX_DIR/Packages" >"$SERVED/$PROPOSED_INDEX_DIR/Packages.xz"
		expect_refusal "The candidates' index changed after signing" "Hash Sum mismatch|unexpected size" update
	fi

	serve "$site"
	resign_with_other_key "$PROPOSED_DIST"
	expect_refusal "The candidates' Release signed by another key" "is not signed" update

	serve "$site"
	rm -f "$SERVED/$PROPOSED_DIST/InRelease" "$SERVED/$PROPOSED_DIST/Release.gpg"
	expect_refusal "The candidates' Release without signature" "is not signed" update
	apt_sources "$site"
}

# A stand-in package, with a control field of its own when one is named.
standin() { # <package> <version> <folder> [content] [control field]
	local root
	root="$(mktemp -d)"
	mkdir "$root/DEBIAN"
	printf 'Package: %s\nVersion: %s\nArchitecture: arm64\nMaintainer: Test <test@example.org>\nDescription: stand-in %s\n' \
		"$1" "$2" "${4:-}" >"$root/DEBIAN/control"
	[ -z "${5:-}" ] || printf '%s\n' "$5" >>"$root/DEBIAN/control"
	dpkg-deb --root-owner-group --build "$root" "$3/${1}_${2}_arm64.deb" >/dev/null
	rm -rf "$root"
}

# From the output of a site check that stopped: what it stopped at, and
# the lines it got without expecting them.
stopped_at() { # <output file>
	sed -n 's/^FAIL: //p' "$1"
}
unexpected() { # <output file>
	comm -13 <(sed -n '/^expected:$/,/^got:$/s/^  //p' "$1" | sort) <(sed -n '/^got:$/,$s/^  //p' "$1" | sort)
}

# A command of the tool in a terminal, with the test's key, on folders of
# the test's own: the packages given, the published repository ("-" for
# none), and the output folder, which gets the repository as "site" and
# what the command said as <command>.log. TEST_SRC names a folder with
# another repo.env for the command.
tool() { # <kernel packages> <support packages> <published repository> <output folder> <command>
	local previous="$3"
	[ "$previous" != - ] || previous=/nonexistent
	mkdir -p "$4"
	SRC="${TEST_SRC:-$SRC}" KEY_DIR="$TEST_KEY_DIR" PUBLIC_KEY="$TEST_PUB" PACKAGES_DIR="$1" SUPPORT_DIR="$2" \
		PREVIOUS_DIR="$previous" OUT_DIR="$4" in_terminal "$TEST_PASS" bash "$SELF" "$5" >"$4/$5.log" 2>&1
}

done_by_tool() { # <what> <tool's arguments>: the command has to go through
	tool "${@:2}" || {
		cat "$5/$6.log"
		fail "$1: $6 failed"
	}
}

refused() { # <what> <message> <tool's arguments>: the command has to stop with the message
	if tool "${@:3}"; then
		cat "$6/$7.log"
		fail "$1: $7 went through"
	fi
	grep -q -F -- "$2" "$6/$7.log" || {
		cat "$6/$7.log"
		fail "$1: $7 stopped for another reason than: $2"
	}
	echo "$1: refused ($2)"
}

# The site check on the test's folders.
site_check() { # <kernel packages> <support packages> <published repository> <site folder> <step>
	local previous="$3"
	[ "$previous" != - ] || previous=/nonexistent
	(PACKAGES_DIR="$1" SUPPORT_DIR="$2" PREVIOUS_DIR="$previous" check_site "$4" "$TEST_PUB" "$5")
}

passes() { # <what> <site_check's arguments>
	site_check "${@:2}" >"$TEST_TMP/check.log" 2>&1 || {
		cat "$TEST_TMP/check.log"
		fail "$1: the site check stopped"
	}
	echo "$1: the site check passes"
}

stops() { # <what> <the check it stops at> <site_check's arguments>
	if site_check "${@:3}" >"$TEST_TMP/check.log" 2>&1; then
		fail "$1: the site check passed"
	fi
	expect "$1: the site check stops at" "$2" "$(stopped_at "$TEST_TMP/check.log")"
}

# The terminal's line may start with gpg's question for the passphrase,
# which ends without a new line.
lists_signed() { # <log of a command>: the lists that it signed
	sed -n 's/.*== Signing the list \([^ ]*\) with .*/\1/p' "$1" | tr '\n' ' ' | sed 's/ $//'
}

versions_in() { # <folder> <package pattern>: the versions of the packages there whose names match
	described "$1" | awk -v p="$2" '$1 ~ p {print $2}' | tr '\n' ' ' | sed 's/ $//'
}

# The way of a package through the two lists, with stand-in packages: a
# first repository of three kernel versions and every support package;
# candidates for a newer kernel and for two support packages, of which the
# first breaks the old version of the second, as uconsole-encrypt breaks
# an old uconsole-check; their release; and their withdrawal. At each step
# the site check has to pass, apt has to do with the candidates what a
# uConsole is told it does, and the commands have to refuse what would put
# a package into the released list in another way.
check_candidates() {
	local tmp flavour first second third v kind pkg f other
	local k0 s0 k1 s1 b p r w n meta_image meta_headers candidates released_before identical last
	log "Checking the way of a package through the candidates' list, with stand-in packages"
	tmp="$(mktemp -d)"
	TEST_TMP="$tmp"
	read -r meta_image meta_headers <<<"$REPO_KERNEL_PACKAGES"
	flavour="${meta_image#linux-image-}"
	read -r first second third _ <<<"$REPO_SUPPORT_PACKAGES"
	k0="$tmp/kernel0" s0="$tmp/support0" k1="$tmp/kernel1" s1="$tmp/support1"
	b="$tmp/built" p="$tmp/proposed" r="$tmp/released" w="$tmp/withdrawn" n="$tmp/next"
	mkdir "$k0" "$s0" "$tmp/none"
	metas() { # <folder> <kernel version>: the meta packages of that kernel version
		standin "$meta_image" "$2" "$1" "" "Depends: linux-image-${2%-*}-$flavour (= $2)"
		standin "$meta_headers" "$2" "$1" "" "Depends: linux-headers-${2%-*}-$flavour (= $2)"
	}
	for v in 6.12.90-1 6.12.100-1 6.12.110-1; do
		for kind in image headers; do
			standin "linux-$kind-${v%-*}-$flavour" "$v" "$k0"
		done
	done
	metas "$k0" 6.12.110-1
	for pkg in $REPO_SUPPORT_PACKAGES; do
		standin "$pkg" 1.0 "$s0"
	done

	# The first repository: build releases what it is given, and keeps the
	# newest REPO_KEEP_KERNELS kernel versions of the three.
	done_by_tool "The first repository" "$k0" "$s0" - "$b" build
	passes "The first repository" "$k0" "$s0" - "$b/site" build
	expect "Kernel versions in the released list, of 6.12.90-1, 6.12.100-1 and 6.12.110-1" "6.12.100-1 6.12.110-1" \
		"$(versions_in "$b/site/$POOL_DIR" '^linux-image-[0-9]')"
	expect "Candidates after build" "" "$(described "$b/site/$PROPOSED_POOL_DIR")"
	expect "Lists that build signs" "$REPO_SUITE $REPO_PROPOSED_SUITE" "$(lists_signed "$b/build.log")"

	# The candidates: a newer kernel with its meta packages, and the first
	# two support packages. The folders hold the released files as well, as
	# a build's output folder does.
	cp -a "$k0" "$k1"
	cp -a "$s0" "$s1"
	for kind in image headers; do
		standin "linux-$kind-6.12.120-$flavour" 6.12.120-1 "$k1"
	done
	metas "$k1" 6.12.120-1
	standin "$first" 2.0 "$s1" "" "Breaks: $second (<< 2.0)"
	standin "$second" 2.0 "$s1"
	candidates="$(printf '%s\n' "linux-headers-6.12.120-$flavour 6.12.120-1" "linux-image-6.12.120-$flavour 6.12.120-1" \
		"$meta_headers 6.12.120-1" "$meta_image 6.12.120-1" "$first 2.0" "$second 2.0" | sort)"
	released_before="$(described "$b/site/$POOL_DIR")"
	done_by_tool "The candidates" "$k1" "$s1" "$b/site" "$p" propose
	passes "The repository with the candidates" "$k1" "$s1" "$b/site" "$p/site" propose
	expect "Candidates after propose" "$candidates" "$(described "$p/site/$PROPOSED_POOL_DIR" | cut -d' ' -f1,2)"
	expect "What propose leaves out: the kernel version given that the released list would not keep" \
		"$(printf 'Not proposed, as the released list would not keep it: linux-%s-6.12.90-%s_6.12.90-1_arm64.deb\n' \
			headers "$flavour" image "$flavour")" \
		"$(tr -d '\r' <"$p/propose.log" | sed -n 's/.*\(Not proposed, .*\)/\1/p' | sort)"
	expect "The released list after propose" "$released_before" "$(described "$p/site/$POOL_DIR")"
	expect "The released list's signed Release after propose, against the one before" \
		"$(sha256sum <"$b/site/$DIST/InRelease")" "$(sha256sum <"$p/site/$DIST/InRelease")"
	expect "Lists that propose signs" "$REPO_PROPOSED_SUITE" "$(lists_signed "$p/propose.log")"

	# apt on a uConsole that has the released packages and the candidates'
	# list switched on: nothing comes by itself, and what is asked for with
	# the list's name comes with the candidates that it needs.
	dpkg --add-architecture "$REPO_ARCHITECTURES"
	apt_sources "$p/site" proposed
	serve "$p/site"
	start_server
	apt_test update >"$tmp/apt.log" 2>&1 || { cat "$tmp/apt.log"; fail "apt-get update failed on the repository with the candidates"; }
	mapfile -t f < <(package_files "$b/site/$POOL_DIR")
	apt_installed "${f[@]}"
	expect "apt's versions of $first: the candidate has the priority 1, and the released one stays apt's choice" \
		"$(printf '%s\n' "1.0 500" "2.0 1" "candidate 1.0" | sort)" "$(apt_versions "$first")"
	expect "apt-get upgrade, with the candidates' list switched on" "" "$(apt_plan upgrade)"
	expect "apt-get full-upgrade, with the candidates' list switched on" "" "$(apt_plan full-upgrade)"
	expect "apt-get install $first, without the list's name" "" "$(apt_plan install "$first")"
	expect "apt-get install -t $REPO_PROPOSED_SUITE $first: it comes with $second, whose old version it breaks" \
		"$(printf '%s\n' "$first 1.0 -> 2.0" "$second 1.0 -> 2.0" | sort)" \
		"$(apt_plan install -t "$REPO_PROPOSED_SUITE" "$first")"
	expect "apt-get install -t $REPO_PROPOSED_SUITE of the meta packages: they come with the new kernel" \
		"$(printf '%s\n' "linux-headers-6.12.120-$flavour new 6.12.120-1" "linux-image-6.12.120-$flavour new 6.12.120-1" \
			"$meta_headers 6.12.110-1 -> 6.12.120-1" "$meta_image 6.12.110-1 -> 6.12.120-1" | sort)" \
		"$(apt_plan install -t "$REPO_PROPOSED_SUITE" "$meta_image" "$meta_headers")"
	# Without the entry of the candidates' list apt knows the released
	# versions alone.
	apt_sources "$p/site"
	serve "$p/site"
	apt_test update >"$tmp/apt.log" 2>&1 || { cat "$tmp/apt.log"; fail "apt-get update failed on the repository with the candidates"; }
	expect "apt's versions of $first without the entry of the candidates' list" \
		"$(printf '%s\n' "1.0 500" "candidate 1.0" | sort)" "$(apt_versions "$first")"

	# The release: the candidates join the released list as the published
	# files, the oldest kernel version leaves it, and no candidate is left.
	# The folder of the support packages holds another file of a
	# candidate's name and version, which a release is not to take: its
	# files are the published ones.
	cp -a "$s1" "$tmp/support-changed"
	standin "$first" 2.0 "$tmp/support-changed" "with other content" "Breaks: $second (<< 2.0)"
	done_by_tool "The release" "$k1" "$tmp/support-changed" "$p/site" "$r" release
	passes "The repository after the release" "$tmp/none" "$tmp/none" "$p/site" "$r/site" release
	expect "Kernel versions in the released list after the release" "6.12.110-1 6.12.120-1" \
		"$(versions_in "$r/site/$POOL_DIR" '^linux-image-[0-9]')"
	expect "Versions of $first and $second in the released list after the release" "2.0 2.0" \
		"$(versions_in "$r/site/$POOL_DIR" "^($first|$second)\$")"
	expect "Candidates after the release" "" "$(described "$r/site/$PROPOSED_POOL_DIR")"
	expect "The released files of the candidates, against the candidates that were published" \
		"$(described "$p/site/$PROPOSED_POOL_DIR")" \
		"$(described "$r/site/$POOL_DIR" | grep -x -F -f <(described "$p/site/$PROPOSED_POOL_DIR"))"
	expect "Lists that release signs" "$REPO_SUITE $REPO_PROPOSED_SUITE" "$(lists_signed "$r/release.log")"
	apt_sources "$r/site" proposed
	serve "$r/site"
	apt_test update >"$tmp/apt.log" 2>&1 || { cat "$tmp/apt.log"; fail "apt-get update failed on the repository after the release"; }
	mapfile -t f < <(package_files "$r/site/$POOL_DIR")
	apt_installed "${f[@]}"
	expect "apt-get full-upgrade after the release, on a uConsole that had installed the candidates" "" \
		"$(apt_plan full-upgrade)"
	mapfile -t f < <(package_files "$b/site/$POOL_DIR")
	apt_installed "${f[@]}"
	expect "apt-get upgrade after the release, on a uConsole with the packages of before" \
		"$(printf '%s\n' "$first 1.0 -> 2.0" "$second 1.0 -> 2.0" | sort)" "$(apt_plan upgrade)"
	expect "apt-get full-upgrade after the release, on a uConsole with the packages of before" \
		"$(printf '%s\n' "$first 1.0 -> 2.0" "$second 1.0 -> 2.0" "linux-headers-6.12.120-$flavour new 6.12.120-1" \
			"linux-image-6.12.120-$flavour new 6.12.120-1" "$meta_headers 6.12.110-1 -> 6.12.120-1" \
			"$meta_image 6.12.110-1 -> 6.12.120-1" | sort)" "$(apt_plan full-upgrade)"

	# The withdrawal, in place of the release: the candidates' list is
	# empty, the released list is the one of before, and the ledger keeps
	# what the candidates were.
	done_by_tool "The withdrawal" "$tmp/none" "$tmp/none" "$p/site" "$w" withdraw
	passes "The repository after the withdrawal" "$tmp/none" "$tmp/none" "$p/site" "$w/site" withdraw
	expect "Candidates after the withdrawal" "" "$(described "$w/site/$PROPOSED_POOL_DIR")"
	expect "The released list's signed Release after the withdrawal, against the first one" \
		"$(sha256sum <"$b/site/$DIST/InRelease")" "$(sha256sum <"$w/site/$DIST/InRelease")"
	expect "Lists that withdraw signs" "$REPO_PROPOSED_SUITE" "$(lists_signed "$w/withdraw.log")"
	expect "The withdrawn candidates in the ledger, with their SHA256" "$(sums_of "$p/site/$PROPOSED_POOL_DIR" | sort)" \
		"$(grep -x -F -f <(sums_of "$p/site/$PROPOSED_POOL_DIR") "$w/site/$LEDGER" | sort)"
	# A uConsole that had installed the candidates keeps them, and goes
	# back to the released versions when it is told to.
	apt_sources "$w/site" proposed
	serve "$w/site"
	apt_test update >"$tmp/apt.log" 2>&1 || { cat "$tmp/apt.log"; fail "apt-get update failed on the repository after the withdrawal"; }
	mapfile -t f < <(package_files "$b/site/$POOL_DIR" | grep -v -E "/($first|$second)_")
	apt_installed "${f[@]}" "$p/site/$PROPOSED_POOL_DIR/${first}_2.0_arm64.deb" "$p/site/$PROPOSED_POOL_DIR/${second}_2.0_arm64.deb"
	expect "apt-get full-upgrade after the withdrawal, on a uConsole that had installed two candidates" "" \
		"$(apt_plan full-upgrade)"
	expect "Going back to the released versions on that uConsole" \
		"$(printf '%s\n' "$first 2.0 -> 1.0" "$second 2.0 -> 1.0" | sort)" \
		"$(apt_plan install --allow-downgrades "$first=1.0" "$second=1.0")"

	# A newer version in a candidate's place, in place of the release:
	# propose on the repository with the candidates, with a newer version
	# of the first support package and the other candidates as the files
	# they were. The candidates' list holds the newer version and the
	# others unchanged, the released list is the one of before, and the
	# ledger keeps the version that left.
	cp -a "$s1" "$tmp/support-next"
	rm "$tmp/support-next/${first}_2.0_arm64.deb"
	standin "$first" 3.0 "$tmp/support-next" "" "Breaks: $second (<< 2.0)"
	done_by_tool "A newer version in a candidate's place" "$k1" "$tmp/support-next" "$p/site" "$n" propose
	passes "The repository with the newer candidate" "$k1" "$tmp/support-next" "$p/site" "$n/site" propose
	expect "Candidates after the newer version came" "$(sed "s/^$first 2\.0\$/$first 3.0/" <<<"$candidates" | sort)" \
		"$(described "$n/site/$PROPOSED_POOL_DIR" | cut -d' ' -f1,2)"
	expect "The other candidates, against the files that were published" \
		"$(described "$p/site/$PROPOSED_POOL_DIR" | grep -v "^$first ")" \
		"$(described "$n/site/$PROPOSED_POOL_DIR" | grep -v "^$first ")"
	expect "The released list's signed Release after the newer candidate, against the first one" \
		"$(sha256sum <"$b/site/$DIST/InRelease")" "$(sha256sum <"$n/site/$DIST/InRelease")"
	expect "Lists that this propose signs" "$REPO_PROPOSED_SUITE" "$(lists_signed "$n/propose.log")"
	expect "The candidate that left, in the ledger with its SHA256" \
		"$(sums_of "$p/site/$PROPOSED_POOL_DIR" | grep "  ${first}_2\.0_")" \
		"$(grep "  ${first}_2\.0_" "$n/site/$LEDGER")"
	# A uConsole that had installed the candidates keeps the version that
	# left until it asks for the list's packages again.
	apt_sources "$n/site" proposed
	serve "$n/site"
	apt_test update >"$tmp/apt.log" 2>&1 || { cat "$tmp/apt.log"; fail "apt-get update failed on the repository with the newer candidate"; }
	expect "apt's versions of $first on a uConsole that has the candidate that left" \
		"$(printf '%s\n' "1.0 500" "2.0 100" "3.0 1" "candidate 2.0" | sort)" "$(apt_versions "$first")"
	expect "apt-get upgrade on that uConsole" "" "$(apt_plan upgrade)"
	expect "apt-get full-upgrade on that uConsole" "" "$(apt_plan full-upgrade)"
	expect "apt-get install -t $REPO_PROPOSED_SUITE of both support packages on that uConsole" \
		"$first 2.0 -> 3.0" "$(apt_plan install -t "$REPO_PROPOSED_SUITE" "$first" "$second")"
	stop_server
	# The same files can be proposed again; the same versions with other
	# content cannot.
	done_by_tool "The withdrawn candidates, proposed again" "$k1" "$s1" "$w/site" "$tmp/again" propose
	expect "Candidates proposed again, against the first time" "$(described "$p/site/$PROPOSED_POOL_DIR")" \
		"$(described "$tmp/again/site/$PROPOSED_POOL_DIR")"
	refused "A withdrawn version that comes again with other content" \
		"${first}_2.0_arm64.deb was published once with other content" \
		"$k1" "$tmp/support-changed" "$w/site" "$tmp/x1" propose

	# A newer version of one of the tool's own packages takes the place of
	# the published one in the released list, which is then signed again.
	mkdir "$tmp/src"
	sed 's/^PROPOSED_VERSION=.*/PROPOSED_VERSION=2030.01.02/' "$SRC/repo.env" >"$tmp/src/repo.env"
	TEST_SRC="$tmp/src" done_by_tool "A withdrawal with a newer version of the package that switches the candidates' list on" \
		"$tmp/none" "$tmp/none" "$p/site" "$tmp/own" withdraw
	expect "Versions of $PROPOSED_PACKAGE in the released list, of $PROPOSED_VERSION that is published and 2030.01.02" \
		"2030.01.02" "$(versions_in "$tmp/own/site/$POOL_DIR" "^$PROPOSED_PACKAGE\$")"
	expect "Lists that this withdrawal signs" "$REPO_SUITE $REPO_PROPOSED_SUITE" "$(lists_signed "$tmp/own/withdraw.log")"
	expect "The other packages of the released list, against the published ones" \
		"$(described "$p/site/$POOL_DIR" | grep -v "^$PROPOSED_PACKAGE ")" \
		"$(described "$tmp/own/site/$POOL_DIR" | grep -v "^$PROPOSED_PACKAGE ")"

	# A support package that is new: the published repository was made when
	# repo.env did not name it. It is a candidate first, apt knows it from
	# the candidates' list alone, the release brings it into the released
	# list, and a withdrawal leaves it in no list.
	last="${REPO_SUPPORT_PACKAGES##* }"
	mkdir "$tmp/src-before"
	sed "s/^REPO_SUPPORT_PACKAGES=.*/REPO_SUPPORT_PACKAGES=\"${REPO_SUPPORT_PACKAGES% *}\"/" "$SRC/repo.env" >"$tmp/src-before/repo.env"
	cp -a "$s0" "$tmp/support-before"
	rm "$tmp/support-before/${last}_1.0_arm64.deb"
	TEST_SRC="$tmp/src-before" done_by_tool "A repository from before the support package $last" \
		"$k0" "$tmp/support-before" - "$tmp/new-before" build
	done_by_tool "The new support package" "$k0" "$s0" "$tmp/new-before/site" "$tmp/new-proposed" propose
	passes "The repository with a new support package as a candidate" "$k0" "$s0" "$tmp/new-before/site" \
		"$tmp/new-proposed/site" propose
	expect "Its candidates" "$last 1.0" "$(described "$tmp/new-proposed/site/$PROPOSED_POOL_DIR" | cut -d' ' -f1,2)"
	(check_apt "$tmp/new-proposed/site" "$TEST_PUB") >"$tmp/check.log" 2>&1 || {
		cat "$tmp/check.log"
		fail "the apt checks stopped on the repository with a new support package"
	}
	expect "The released packages that the apt checks looked at" \
		"$(printf '%s\n' "$meta_image" ${REPO_SUPPORT_PACKAGES% *} | sort)" \
		"$(sed -n "s/^apt's candidate for \([^:]*\).*/\1/p" "$tmp/check.log" | sort)"
	expect "What apt knows of the new support package, on a uConsole without it" \
		"apt's versions of $last:$REPO_ARCHITECTURES, with their priorities: as expected" \
		"$(grep "^apt's versions of $last:" "$tmp/check.log")"
	done_by_tool "The release of the new support package" "$tmp/none" "$tmp/none" "$tmp/new-proposed/site" \
		"$tmp/new-released" release
	passes "The repository after that release" "$tmp/none" "$tmp/none" "$tmp/new-proposed/site" "$tmp/new-released/site" release
	expect "Versions of $last in the released list after that release" "1.0" \
		"$(versions_in "$tmp/new-released/site/$POOL_DIR" "^$last\$")"
	done_by_tool "The withdrawal of the new support package" "$tmp/none" "$tmp/none" "$tmp/new-proposed/site" \
		"$tmp/new-withdrawn" withdraw
	passes "The repository after that withdrawal" "$tmp/none" "$tmp/none" "$tmp/new-proposed/site" "$tmp/new-withdrawn/site" withdraw
	expect "Versions of $last in both lists after that withdrawal" "" \
		"$(versions_in "$tmp/new-withdrawn/site/$POOL_DIR" "^$last\$")$(versions_in "$tmp/new-withdrawn/site/$PROPOSED_POOL_DIR" "^$last\$")"
	stops "A first repository without a support package that repo.env names" \
		"The support packages of REPO_SUPPORT_PACKAGES in the released list" \
		"$k0" "$tmp/support-before" - "$tmp/new-before/site" build
	stops "A release after which a support package that repo.env names is in no list" \
		"The support packages of REPO_SUPPORT_PACKAGES in the released list" \
		"$tmp/none" "$tmp/none" "$tmp/new-before/site" "$tmp/new-before/site" release
	cp -a "$tmp/new-proposed/site" "$tmp/new-page"
	cp "$tmp/new-released/site/index.html" "$tmp/new-page/index.html"
	stops "A web page whose command names a package that is not released" "The packages in the web page's command" \
		"$k0" "$s0" "$tmp/new-before/site" "$tmp/new-page" propose

	# A published repository from before the candidates' list: one list,
	# without the package that switches the other one on, without a
	# ledger. propose gives it the candidates' list, that package and the
	# ledger, and leaves every package it holds as it is.
	cp -a "$b/site" "$tmp/before"
	rm -r "$tmp/before/$PROPOSED_DIST" "$tmp/before/$PROPOSED_POOL_DIR" "$tmp/before/$LEDGER" "$tmp/before/.gitattributes" \
		"$tmp/before/$POOL_DIR/${PROPOSED_PACKAGE}_${PROPOSED_VERSION}_all.deb"
	write_list "$tmp/before" released
	(KEY_DIR="$TEST_KEY_DIR" use_key_dir &&
		sign_list "$tmp/before" "$DIST" "$(key_fingerprint "$TEST_PUB")" --batch --quiet --passphrase "$TEST_PASS" 2>/dev/null)
	done_by_tool "The candidates of a repository from before the candidates' list" \
		"$k1" "$s1" "$tmp/before" "$tmp/first" propose
	passes "That repository with its first candidates" "$k1" "$s1" "$tmp/before" "$tmp/first/site" propose
	expect "Its candidates" "$candidates" "$(described "$tmp/first/site/$PROPOSED_POOL_DIR" | cut -d' ' -f1,2)"
	expect "What its released list got: the package that switches the candidates' list on" \
		"$PROPOSED_PACKAGE $PROPOSED_VERSION" \
		"$(comm -13 <(described "$tmp/before/$POOL_DIR") <(described "$tmp/first/site/$POOL_DIR") | cut -d' ' -f1,2)"
	expect "What its released list lost" "" \
		"$(comm -23 <(described "$tmp/before/$POOL_DIR") <(described "$tmp/first/site/$POOL_DIR"))"
	expect "Lists that this propose signs" "$REPO_SUITE $REPO_PROPOSED_SUITE" "$(lists_signed "$tmp/first/propose.log")"
	expect "Its ledger: every package file of both lists" \
		"$(sums_of "$tmp/first/site/$POOL_DIR" "$tmp/first/site/$PROPOSED_POOL_DIR" | sort -k2,2)" \
		"$(cat "$tmp/first/site/$LEDGER")"

	# What the commands refuse.
	refused "build where a repository is published" "a repository is published already" \
		"$k0" "$s0" "$b/site" "$tmp/x2" build
	for pkg in propose release withdraw; do
		refused "$pkg without the published repository" "$pkg works on the published repository" \
			"$k1" "$s1" - "$tmp/x3" "$pkg"
	done
	refused "propose where every package given is released" "nothing to propose" "$k0" "$s0" "$b/site" "$tmp/x4" propose
	# A copy of the published repository that is not what is published: a
	# checkout that converted the line endings of an index, a package file
	# that is not the index's, a Release or an InRelease signed by another
	# key, and an InRelease that is the signed Release of another list.
	for pkg in propose release withdraw; do
		cp -a "$p/site" "$tmp/copy"
		sed -i 's/$/\r/' "$tmp/copy/$INDEX_DIR/Packages"
		refused "$pkg on a copy of the published repository with other line endings in an index" \
			"Packages of $REPO_SUITE does not have the checksum that the Release names" \
			"$k1" "$s1" "$tmp/copy" "$tmp/x10" "$pkg"
		rm -rf "$tmp/copy"
	done
	cp -a "$p/site" "$tmp/copy"
	standin "$second" 2.0 "$tmp/copy/$PROPOSED_POOL_DIR" "with other content"
	refused "release on a copy of the published repository with another candidate file than its index names" \
		"the package files of $REPO_PROPOSED_SUITE are not the ones that its index names" \
		"$tmp/none" "$tmp/none" "$tmp/copy" "$tmp/x11" release
	rm -rf "$tmp/copy"
	other="$(mktemp -d)"
	GNUPGHOME="$other" gpg --batch --quiet --pinentry-mode loopback --passphrase "" \
		--quick-generate-key "other <other@example.org>" ed25519 sign 1d 2>/dev/null
	cp -a "$p/site" "$tmp/copy"
	GNUPGHOME="$other" gpg --batch --quiet --pinentry-mode loopback --passphrase "" --yes --armor --detach-sign \
		--output "$tmp/copy/$DIST/Release.gpg" "$tmp/copy/$DIST/Release" 2>/dev/null
	refused "propose on a copy of the published repository whose Release another key signed" \
		"the Release of $REPO_SUITE does not carry the signature of" "$k1" "$s1" "$tmp/copy" "$tmp/x12" propose
	rm -rf "$tmp/copy"
	cp -a "$p/site" "$tmp/copy"
	GNUPGHOME="$other" gpg --batch --quiet --pinentry-mode loopback --passphrase "" --yes --clearsign \
		--output "$tmp/copy/$DIST/InRelease" "$tmp/copy/$DIST/Release" 2>/dev/null
	refused "withdraw on a copy of the published repository whose InRelease another key signed" \
		"the InRelease of $REPO_SUITE does not carry the signature of" \
		"$tmp/none" "$tmp/none" "$tmp/copy" "$tmp/x13" withdraw
	rm -rf "$tmp/copy" "$other"
	cp -a "$p/site" "$tmp/copy"
	cp "$tmp/copy/$DIST/InRelease" "$tmp/copy/$PROPOSED_DIST/InRelease"
	refused "release on a copy of the published repository whose candidates' InRelease is the released list's" \
		"the InRelease of $REPO_PROPOSED_SUITE is not its Release, signed" \
		"$tmp/none" "$tmp/none" "$tmp/copy" "$tmp/x14" release
	rm -rf "$tmp/copy"
	cp -a "$s0" "$tmp/support-older"
	rm "$tmp/support-older/${first}_1.0_arm64.deb"
	standin "$first" 0.5 "$tmp/support-older"
	refused "propose of a version that is older than the released one" "$first 0.5 is older than the released 1.0" \
		"$k0" "$tmp/support-older" "$b/site" "$tmp/x5" propose
	cp -a "$s0" "$tmp/support-rebuilt"
	standin "$first" 1.0 "$tmp/support-rebuilt" "with other content"
	refused "propose of a released version with other content" \
		"$first 1.0 is released, and the file given has other content" \
		"$k0" "$tmp/support-rebuilt" "$b/site" "$tmp/x6" propose
	cp -a "$s1" "$tmp/support-two"
	standin "$first" 3.0 "$tmp/support-two"
	refused "propose of two versions of a package that are not released" \
		"two versions of $first are given that are not released" "$k1" "$tmp/support-two" "$b/site" "$tmp/x7" propose
	refused "release where the published repository has no candidate" "has no candidate to release" \
		"$tmp/none" "$tmp/none" "$b/site" "$tmp/x8" release
	refused "withdraw where the published repository has no candidate" "has no candidate to withdraw" \
		"$tmp/none" "$tmp/none" "$b/site" "$tmp/x9" withdraw

	# The site check on repositories that are not what their step is to
	# leave. The repository checked is one that a command made; what it is
	# compared with differs from what the command worked on.
	identical="Package files that were given or published before, with SHA256"
	cp -a "$b/site" "$tmp/published1"
	standin "$third" 1.0 "$tmp/published1/$POOL_DIR" "with other content"
	stops "A released file that is not the published repository's" "$identical" \
		"$k1" "$s1" "$tmp/published1" "$p/site" propose
	stops "A candidate that is not the file given" "$identical" "$k1" "$tmp/support-changed" "$b/site" "$p/site" propose
	cp -a "$p/site" "$tmp/published2"
	standin "$first" 2.0 "$tmp/published2/$PROPOSED_POOL_DIR" "with other content" "Breaks: $second (<< 2.0)"
	stops "A released file that is not the candidate that was published" "$identical" \
		"$tmp/none" "$tmp/none" "$tmp/published2" "$r/site" release
	cp -a "$p/site" "$tmp/published3"
	rm "$tmp/published3/$PROPOSED_POOL_DIR/${first}_2.0_arm64.deb"
	stops "A released package that was no candidate" "Packages in the released list" \
		"$tmp/none" "$tmp/none" "$tmp/published3" "$r/site" release
	expect "The package it did not expect" "$first 2.0" "$(unexpected "$tmp/check.log")"
	stops "A released list that changed where the step leaves it as it is" "Packages in the released list" \
		"$tmp/none" "$tmp/none" "$p/site" "$r/site" withdraw
	stops "Candidates that are left where the step releases them" "Packages in the candidates' list" \
		"$tmp/none" "$tmp/none" "$b/site" "$p/site" release
	cp -a "$b/site" "$tmp/published4"
	echo >>"$tmp/published4/$DIST/InRelease"
	stops "A list that holds what is published, with other files than the published ones" \
		"The list $REPO_SUITE holds what is published, and its files are the published ones" \
		"$k1" "$s1" "$tmp/published4" "$p/site" propose
	cp -a "$b/site" "$tmp/published5"
	echo "$(printf 'published once' | sha256sum | cut -d' ' -f1)  ${first}_0.9_arm64.deb" >>"$tmp/published5/$LEDGER"
	stops "A ledger that lost a line of the published repository's" "The published repository's ledger in the ledger" \
		"$k1" "$s1" "$tmp/published5" "$p/site" propose
	cp -a "$p/site" "$tmp/site1"
	sed -i '/^NotAutomatic: /d' "$tmp/site1/$PROPOSED_DIST/Release"
	stops "A candidates' list that apt would take packages from by itself" "Release fields of $REPO_PROPOSED_SUITE" \
		"$k1" "$s1" "$b/site" "$tmp/site1" propose
	cp -a "$p/site" "$tmp/site2"
	standin "$third" 9.0 "$tmp/site2/$PROPOSED_POOL_DIR"
	stops "A package file in the candidates' folder that its index does not name" \
		"Package files in the index of $REPO_PROPOSED_SUITE, with size and SHA256" \
		"$k1" "$s1" "$b/site" "$tmp/site2" propose
	cp -a "$p/site" "$tmp/site3"
	sed -i "/  ${first}_2.0_arm64.deb\$/d" "$tmp/site3/$LEDGER"
	stops "A ledger without a file of the repository" "The repository's package files in the ledger, with SHA256" \
		"$k1" "$s1" "$b/site" "$tmp/site3" propose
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
	local site pub step base deb name published
	TEST_PASS=throwaway-test-passphrase
	if [ "${1:-}" = --site ]; then
		step="${2:-}"
		[[ "$step" =~ ^(build|propose|release|withdraw)$ ]] ||
			fail "test --site needs the step that made the repository: build, propose, release or withdraw"
		[ -f "/site/$DIST/InRelease" ] || fail "no signed repository at /site"
		pub="$PUBLIC_KEY"
		[ -f "$pub" ] || fail "no public key at $pub"
		site=/tmp/site
		rm -rf "$site"
		cp -a /site "$site"
		log "Checking the repository in the site folder"
		check_site "$site" "$pub" "$step"
		check_apt "$site" "$pub"
		echo "PASS"
		return 0
	fi
	log "Running keygen and build in a terminal, with a throwaway key"
	rm -rf /tmp/t
	mkdir -p /tmp/t/key /tmp/t/out
	KEY_DIR=/tmp/t/key OUT_DIR=/tmp/t/out in_terminal "$TEST_PASS" bash "$SELF" keygen >/tmp/t/keygen.log 2>&1 ||
		{ cat /tmp/t/keygen.log; fail "keygen failed"; }
	TEST_KEY_DIR=/tmp/t/key
	TEST_PUB=/tmp/t/out/signing-key.asc
	pub="$TEST_PUB"
	done_by_tool "The repository of the packages given" "$PACKAGES_DIR" "$SUPPORT_DIR" - /tmp/t/out build
	site=/tmp/t/out/site
	[ -f "/tmp/t/key/openpgp-revocs.d/$(key_fingerprint "$pub").rev" ] ||
		fail "keygen left no revocation certificate in the key folder"
	echo "keygen and build: done, the key folder holds the revocation certificate"
	# keygen leaves a key folder that holds a key as it is.
	if KEY_DIR=/tmp/t/key OUT_DIR=/tmp/t/out2 in_terminal "$TEST_PASS" bash "$SELF" keygen >/tmp/t/keygen2.log 2>&1; then
		fail "keygen ran on a key folder that holds a key"
	fi
	grep -q "is not empty; keygen never replaces a key" /tmp/t/keygen2.log ||
		{ cat /tmp/t/keygen2.log; fail "keygen stopped for another reason than the key folder holding a key"; }
	echo "keygen on a key folder that holds a key: refused"
	# A command signs only with the key whose public key it publishes.
	GNUPGHOME="$(mktemp -d)" bash -c 'gpg --batch --quiet --pinentry-mode loopback --passphrase "" \
		--quick-generate-key "other <other@example.org>" ed25519 sign 1d 2>/dev/null &&
		gpg --batch --armor --export 2>/dev/null' >/tmp/t/other-key.asc
	TEST_PUB=/tmp/t/other-key.asc
	refused "build with a public key whose secret key is not in the key folder" "the key folder has no secret key for" \
		"$PACKAGES_DIR" "$SUPPORT_DIR" - /tmp/t/out2 build
	TEST_PUB="$pub"
	(PREVIOUS_DIR=/nonexistent check_site "$site" "$pub" build)
	check_apt "$site" "$pub"
	# With the published repository named, its packages are the released
	# ones of a repository of the throwaway key, and the packages given go
	# through that repository's candidates' list, as they go through the
	# published one's. upgrade-test then finds the packages given that are
	# not released as candidates.
	if has_previous; then
		log "Rehearsing with the published repository: its packages are released, the packages given are proposed"
		mkdir /tmp/t/kernel /tmp/t/support
		while IFS= read -r deb; do
			name="$(dpkg-deb -f "$deb" Package)"
			if [[ " $REPO_SUPPORT_PACKAGES " == *" $name "* ]]; then
				cp "$deb" /tmp/t/support/
			elif [ "$name" != "$KEYRING_PACKAGE" ] && [ "$name" != "$PROPOSED_PACKAGE" ]; then
				cp "$deb" /tmp/t/kernel/
			fi
		done < <(package_files "$PREVIOUS_DIR/$POOL_DIR")
		# A support package that is new is not published yet: the first
		# repository is made as when repo.env did not name it.
		published=""
		for name in $REPO_SUPPORT_PACKAGES; do
			[ -z "$(package_files /tmp/t/support | grep "/${name}_" || true)" ] || published+=" $name"
		done
		mkdir /tmp/t/src
		sed "s/^REPO_SUPPORT_PACKAGES=.*/REPO_SUPPORT_PACKAGES=\"${published# }\"/" "$SRC/repo.env" >/tmp/t/src/repo.env
		base=/tmp/t/base
		TEST_SRC=/tmp/t/src done_by_tool "The published packages, as a repository of the throwaway key" \
			/tmp/t/kernel /tmp/t/support - "$base" build
		if tool "$PACKAGES_DIR" "$SUPPORT_DIR" "$base/site" /tmp/t/rehearsal propose; then
			site=/tmp/t/rehearsal/site
			(PREVIOUS_DIR="$base/site" check_site "$site" "$pub" propose)
			check_apt "$site" "$pub"
		elif grep -q "nothing to propose" /tmp/t/rehearsal/propose.log; then
			echo "Every package given is published already: the rehearsal has no candidate"
			site="$base/site"
		else
			cat /tmp/t/rehearsal/propose.log
			fail "propose failed on the published packages"
		fi
	fi
	# upgrade-test installs from this repository.
	rm -rf "$OUT_DIR/test-site"
	mkdir -p "$OUT_DIR"
	cp -a "$site" "$OUT_DIR/test-site"
	check_candidates
	echo "PASS"
}

trap 'hand_over "${1:-}"' EXIT
case "${1:-}" in
keygen) cmd_keygen ;;
build) cmd_build ;;
propose) cmd_propose ;;
release) cmd_release ;;
withdraw) cmd_withdraw ;;
test) cmd_test "${2:-}" "${3:-}" ;;
upgrade-test)
	shift
	tr -d '\r' <"$SRC/upgrade-test.sh" >/tmp/upgrade-test.sh
	bash /tmp/upgrade-test.sh "$@" </dev/null
	;;
*) fail "usage: repo-tool.sh keygen | build | propose | release | withdraw | test [--site <step>] | upgrade-test <image>" ;;
esac
