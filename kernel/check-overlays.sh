#!/bin/bash
#
# Checks the device tree overlays of a linux-image package. Each entry of
# OVERLAY_CHECKS names a device tree of the package and the overlays and
# parameters to apply to it, in the order config.txt loads them. The
# entry is applied with dtmerge, Raspberry Pi's tool that merges overlays
# with the overlay code of Raspberry Pi's utilities, and the result must
# have no pinctrl reference to a node that does not exist. The kernel
# reports such a reference as "invalid phandle" and leaves that device
# without a driver.
#
# Usage: check-overlays.sh <linux-image .deb> <work folder>
#
# RPI_UTILS_REPO and RPI_UTILS_COMMIT (the source of dtmerge) and
# OVERLAY_CHECKS come from the environment; source.env describes them.
# dtmerge is built in the work folder and reused by later runs.
set -euo pipefail

fail() {
	echo "ERROR: $*" >&2
	exit 1
}

[ $# -eq 2 ] || fail "usage: check-overlays.sh <linux-image .deb> <work folder>"
DEB="$1"
WORK="$2"
for var in RPI_UTILS_REPO RPI_UTILS_COMMIT OVERLAY_CHECKS; do
	[ -n "${!var:-}" ] || fail "$var is not set"
done
[ -f "$DEB" ] || fail "no package $DEB"
mkdir -p "$WORK"

DTMERGE="$WORK/dtmerge-$RPI_UTILS_COMMIT"
if [ ! -x "$DTMERGE" ]; then
	echo "Building dtmerge from $RPI_UTILS_REPO at $RPI_UTILS_COMMIT"
	rm -rf "$WORK/rpi-utils"
	git init -q "$WORK/rpi-utils"
	git -C "$WORK/rpi-utils" -c http.version=HTTP/1.1 fetch -q --depth 1 "$RPI_UTILS_REPO" "$RPI_UTILS_COMMIT"
	git -C "$WORK/rpi-utils" -c advice.detachedHead=false checkout -q --detach "$RPI_UTILS_COMMIT"
	# The two sources and the warning flags of dtmerge's own CMakeLists.txt.
	gcc -O2 -Wall -Wextra -o "$DTMERGE.part" \
		"$WORK/rpi-utils/dtmerge/dtmerge.c" "$WORK/rpi-utils/dtmerge/dtoverlay.c" -lfdt
	mv "$DTMERGE.part" "$DTMERGE"
fi

PKG="$WORK/package"
rm -rf "$PKG"
dpkg-deb -x "$DEB" "$PKG"
DIRS=("$PKG"/usr/lib/linux-image-*)
[ "${#DIRS[@]}" -eq 1 ] && [ -d "${DIRS[0]}" ] ||
	fail "$(basename "$DEB") has no single /usr/lib/linux-image-<release> folder"
DIR="${DIRS[0]}"

# Prints what is wrong with one entry and returns non-zero, so every entry
# is checked and reported before the script fails.
check_entry() { # <entry>
	local entry="$1" base current step name overlay n
	local -a steps parts
	base="${entry%%=*}"
	if [ "$base" = "$entry" ]; then
		echo "ERROR: OVERLAY_CHECKS entry '$entry' has no '='" >&2
		return 1
	fi
	current="$DIR/broadcom/$base.dtb"
	if [ ! -f "$current" ]; then
		echo "ERROR: $entry: $(basename "$DEB") has no broadcom/$base.dtb" >&2
		return 1
	fi
	IFS='+' read -r -a steps <<<"${entry#*=}"
	n=0
	for step in "${steps[@]}"; do
		IFS=',' read -r -a parts <<<"$step"
		name="${parts[0]}"
		if [ "$name" = - ]; then
			overlay=-
		else
			overlay="$DIR/overlays/$name.dtbo"
			if [ ! -f "$overlay" ]; then
				echo "ERROR: $entry: $(basename "$DEB") has no overlays/$name.dtbo" >&2
				return 1
			fi
		fi
		n=$((n + 1))
		if ! "$DTMERGE" "$current" "$WORK/step-$n.dtb" "$overlay" "${parts[@]:1}"; then
			echo "ERROR: $entry: dtmerge could not apply '$step'" >&2
			return 1
		fi
		current="$WORK/step-$n.dtb"
	done
	dtc -q -I dtb -O dts -o "$WORK/merged.dts" "$current"
	python3 - "$WORK/merged.dts" "$entry" <<'PYEOF'
import re
import sys

dts, entry = sys.argv[1], sys.argv[2]
stack, phandles, refs = [], set(), []
for raw in open(dts, encoding="utf-8"):
    line = raw.strip()
    m = re.match(r"^(?:[\w-]+:\s*)*(\S+)\s*\{$", line)
    if m:
        stack.append("" if m.group(1) == "/" else m.group(1))
        continue
    if line == "};":
        stack.pop()
        continue
    node = "/".join(stack) or "/"
    m = re.match(r"^phandle = <(0x[0-9a-f]+)>;$", line)
    if m:
        phandles.add(int(m.group(1), 16))
        continue
    m = re.match(r"^(pinctrl-\d+) = <([^>]*)>;$", line)
    if m:
        for i, value in enumerate(m.group(2).split()):
            refs.append((node, m.group(1), i, int(value, 16)))
if stack:
    sys.exit(f"ERROR: {entry}: the decompiled device tree ends inside a node")
if not refs:
    sys.exit(f"ERROR: {entry}: the merged device tree has no pinctrl reference at all")
dangling = [r for r in refs if r[3] not in phandles]
for node, prop, i, value in dangling:
    print(f"ERROR: {entry}: {node} {prop} index {i} refers to phandle {value:#x}, which no node has",
          file=sys.stderr)
if dangling:
    sys.exit(1)
print(f"  {entry}: {len(refs)} pinctrl references, each names a node")
PYEOF
}

checked=0
failed=0
for entry in $OVERLAY_CHECKS; do
	checked=$((checked + 1))
	check_entry "$entry" || failed=$((failed + 1))
done
[ "$checked" -gt 0 ] || fail "OVERLAY_CHECKS has no entries"
[ "$failed" -eq 0 ] || fail "$failed of $checked overlay combinations failed, listed above"
echo "  $checked overlay combinations apply and leave no pinctrl reference without a node"
