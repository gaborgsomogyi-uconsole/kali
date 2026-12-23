#!/bin/bash
#
# Runs inside the uconsole-kali-builder container for release.sh /
# release.ps1, on the finished images in /data (the build workdir).
#
#   release-prepare.sh commit <image>...
#       Print the commit the images were built from, read from their .info
#       files. Fails unless every image has one, built from committed
#       sources, and they all agree.
#   release-prepare.sh prepare <tag> <owner/repo> <commit> <image>...
#       Write /data/release/<tag>/: the numbered parts of images too big
#       for one GitHub release file, SHA256SUMS, notes.md, and assets.txt
#       listing every file to upload (paths relative to /data).
#
set -euo pipefail
cd /data

# GitHub release files must each be under 2 GiB; bigger ones go up in
# 2000 MiB parts named .001, .002, ... which 7-Zip opens as one file.
LIMIT_BYTES=$((2 * 1024 * 1024 * 1024))
PART_SIZE=2000M

info_of() { echo "${1%.img}.info"; }

images_commit() {
	local img info commit first=""
	for img in "$@"; do
		info="$(info_of "$img")"
		if [ ! -f "$info" ]; then
			echo "$img has no $info, so it isn't a finished build of the current build script. Rebuild it." >&2
			return 1
		fi
		commit="$(sed -n 's/^Built with kali-build-cm4.sh, commit //p' "$info")"
		case "$commit" in
		'' | unknown)
			echo "$info doesn't record the commit it was built from. Rebuild from a git checkout." >&2
			return 1
			;;
		*-dirty)
			echo "$img was built with uncommitted changes (${commit}). Commit them and rebuild." >&2
			return 1
			;;
		esac
		if [ -n "$first" ] && [ "$commit" != "$first" ]; then
			echo "The images come from different commits ($first and $commit). Rebuild them from one commit." >&2
			return 1
		fi
		first="$commit"
	done
	echo "$first"
}

# Smallest common microSD size, in GB, with room for the image: cards hold
# a little less than their nominal size, so 95% of it must fit the image.
card_gb() {
	local bytes="$1" gb
	for gb in 8 16 32 64 128 256; do
		if [ $((gb * 950000000)) -ge "$bytes" ]; then
			echo "$gb"
			return
		fi
	done
	echo 512
}

describe() { # <.info file> -> what the image is
	if grep -qx '4G extension support: yes' "$1"; then
		echo "Kali Linux with the software for the 4G extension"
	else
		echo "Kali Linux without the software for the 4G extension"
	fi
}

# The support packages an image's .info file lists, by name: the lines
# under "Support packages" end in the package or its file name.
support_packages() { # <.info file>
	awk '/^Support packages/ {s = 1; next} s && /^  / {sub(/_.*/, "", $2); print $2; next} {s = 0}' "$1" |
		paste -s -d, - | sed 's/,/, /g'
}

prepare() {
	local tag="$1" repo="$2" commit="$3"
	shift 3
	local out="release/$tag" img bz info part version="" kernel="" card=0 count=$#
	local intro="" windows="" linux="" with4g repo_url="" support="" built="" img_sum bz_sum
	rm -rf "$out"
	mkdir -p "$out"
	: >"$out/assets.txt"
	: >"$out/SHA256SUMS"
	for img in "$@"; do
		bz="$img.bz2"
		info="$(info_of "$img")"
		# The .bz2 has to give back exactly the image. The build checks
		# that when it makes both, and it is checked again here, before the
		# .bz2 goes out: the SHA-256 of the decompressed .bz2 and that of
		# the image, each from a read of its own, have to agree. A missing
		# .bz2 is made first. SHA256SUMS lists that checksum of the .img,
		# which is what people end up with on every system, including
		# 7-Zip on Windows, which goes straight from the parts to the .img.
		if [ ! -f "$bz" ]; then
			echo "== Compressing $img =="
			pbzip2 -k "$img"
		fi
		echo "== Checking that $bz decompresses to $img =="
		img_sum="$(sha256sum <"$img" | cut -d' ' -f1)"
		if ! bz_sum="$(pbzip2 -dc "$bz" | sha256sum | cut -d' ' -f1)" || [ "$bz_sum" != "$img_sum" ]; then
			echo "$bz does not decompress to $img. Delete $bz, and the next run makes it again from the image." >&2
			exit 1
		fi
		echo "$bz decompresses to $img, SHA-256 $img_sum"
		printf '%s  %s\n' "$img_sum" "$img" >>"$out/SHA256SUMS"

		[ -n "$version" ] || version="$(sed -n '1s/^Kali Linux \([^ ]*\) .*/\1/p' "$info")"
		[ -n "$kernel" ] || kernel="$(sed -n 's/^Kernel: \([0-9][0-9.]*\)-.*/\1/p' "$info")"
		[ -n "$repo_url" ] || repo_url="$(sed -n 's/^Kernel repository: //p' "$info")"
		[ -n "$support" ] || support="$(support_packages "$info")"
		# The build upgrades every package to Kali rolling's versions of
		# its day.
		[ -n "$built" ] || built="$(sed -n 's/^Built at: \([0-9-]*\)T.*/\1/p' "$info")"
		[ "$(card_gb "$(stat -c %s "$img")")" -gt "$card" ] && card="$(card_gb "$(stat -c %s "$img")")"
		with4g=no
		grep -qx '4G extension support: yes' "$info" && with4g=yes

		if [ "$count" -gt 1 ]; then
			windows+="$(describe "$info"):"$'\n'
			linux+="    # $(describe "$info")"$'\n'
		fi
		if [ "$(stat -c %s "$bz")" -ge "$LIMIT_BYTES" ]; then
			echo "== Splitting $bz into ${PART_SIZE}iB parts =="
			split -b "$PART_SIZE" -d -a 3 --numeric-suffixes=1 "$bz" "$out/$bz."
			local parts=()
			for part in "$out/$bz."[0-9][0-9][0-9]; do
				parts+=("$(basename "$part")")
				echo "$part" >>"$out/assets.txt"
				# Drops the part's pages from the page cache, so the check
				# below reads it back from the disk.
				dd if="$part" iflag=nocache count=0 status=none
			done
			if ! cat "$out/$bz."[0-9][0-9][0-9] | cmp -s - "$bz"; then
				echo "The parts of $bz in /data/$out do not join into $bz." >&2
				exit 1
			fi
			echo "The ${#parts[@]} parts join into $bz"
			windows+="1. Download the ${#parts[@]} files $bz.001 to .$(printf '%03d' ${#parts[@]}) into one folder."$'\n'
			windows+="2. Open $bz.001 with 7-Zip and extract it. You get $img."$'\n'
			linux+="    cat $bz.0* | bunzip2 > $img"$'\n'
		else
			echo "$bz" >>"$out/assets.txt"
			windows+="1. Download $bz."$'\n'
			windows+="2. Open it with 7-Zip and extract it. You get $img."$'\n'
			linux+="    bunzip2 -k $bz"$'\n'
		fi
		windows+="3. Write the .img to the card with Raspberry Pi Imager (\"Use custom\")"$'\n'
		windows+="   or balenaEtcher."$'\n'
		[ "$count" -gt 1 ] && windows+=$'\n'
		echo "$info" >>"$out/assets.txt"
		linux+="    sha256sum -c SHA256SUMS --ignore-missing"$'\n'
		linux+="    sudo dd if=$img of=/dev/sdX bs=4M status=progress conv=fsync"$'\n'
		[ "$count" -gt 1 ] && linux+=$'\n'
		intro+="- $(describe "$info"): $img"$'\n'
	done
	echo "$out/SHA256SUMS" >>"$out/assets.txt"

	{
		if [ "$count" -gt 1 ]; then
			echo "Kali Linux $version for the ClockworkPi uConsole with a CM4:"
			echo
			printf '%s' "$intro"
		elif [ "$with4g" = yes ]; then
			echo "Kali Linux $version for the ClockworkPi uConsole with a CM4, with the"
			echo "software for the 4G extension."
		else
			echo "Kali Linux $version for the ClockworkPi uConsole with a CM4."
		fi
		echo
		echo "Built from the official Kali $version Raspberry Pi image, with every package"
		echo "upgraded to Kali rolling as of $built, and with this project's"
		echo "build of the uConsole kernel (Linux $kernel) for the screen, keyboard and"
		if [ -n "$support" ]; then
			echo "battery, and its support packages: $support."
		else
			echo "battery."
		fi
		if [ -n "$repo_url" ]; then
			if [ -n "$support" ]; then
				echo "They come from the project's signed apt repository,"
			else
				echo "The kernel comes from the project's signed apt repository,"
			fi
			echo "$repo_url, which the image keeps as an apt source, so later"
			echo "versions arrive with apt upgrade."
		fi
		echo "You need a microSD card of $card GB or more."
		echo
		# $(...) drops every trailing newline, so each section ends cleanly.
		echo "### Windows"
		printf '%s\n\n' "$(printf '%s' "$windows")"
		echo "### Linux"
		printf '%s\n\n' "$(printf '%s' "$linux")"
		if [[ ", $support, " == *", uconsole-check, "* ]]; then
			echo "### After the first start"
			echo
			echo "Open a terminal and run"
			echo
			echo "    sudo uconsole-check -i"
			echo
			echo "It checks the uConsole, guides you through the tests that need eyes, ears"
			echo "and hands, and saves a report in /var/log/uconsole-check."
			echo
		fi
		if [ "$count" -gt 1 ]; then
			echo "The .info files list how each image was built and every installed package."
		else
			echo "The .info file lists how the image was built and every installed package."
		fi
		echo "Open work, as of the sources of this release:"
		echo "https://github.com/$repo/blob/$commit/README.md#open-work"
	} >"$out/notes.md"

	# OUTPUT_OWNER (uid:gid) hands the new files to the calling user instead
	# of leaving them root-owned on Linux hosts.
	if [ -n "${OUTPUT_OWNER:-}" ]; then
		chown -R "$OUTPUT_OWNER" release
		for img in "$@"; do chown "$OUTPUT_OWNER" "$img.bz2"; done
	fi
	echo "== Release files ready in /data/$out =="
}

case "${1:-}" in
commit)
	shift
	images_commit "$@"
	;;
prepare)
	shift
	prepare "$@"
	;;
*)
	echo "Usage: $0 commit <image>... | prepare <tag> <owner/repo> <commit> <image>..." >&2
	exit 1
	;;
esac
