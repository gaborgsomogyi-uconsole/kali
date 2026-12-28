#!/bin/bash
#
# Checks the device tree overlays of a linux-image package. Each entry of
# OVERLAY_CHECKS names a device tree of the package and the overlays and
# parameters to apply to it, in the order config.txt loads them. The
# entry is applied with dtmerge, Raspberry Pi's tool that merges overlays
# with the overlay code of Raspberry Pi's utilities. Three things are
# checked in the result:
#
# - No pinctrl reference names a node that does not exist. The kernel
#   reports such a reference as "invalid phandle" and leaves that device
#   without a driver.
# - The battery has its voltage curve and what else the battery driver
#   needs to take the percentage from the voltage. Without one of them the
#   driver shows the percentage of the PMIC's fuel gauge, which is wrong
#   for any battery whose capacity the PMIC does not know.
# - The PMIC switches the device off at 2.9 V, its default. At a higher
#   voltage a short peak of the load does that before the system can shut
#   down.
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
stack, phandles, refs, nodes = [], set(), [], {}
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
    m = re.match(r"^(\S+) = (.*);$", line)
    if m:
        nodes.setdefault(node, {})[m.group(1)] = m.group(2)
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

batteries = [props for props in nodes.values() if props.get("compatible") == '"simple-battery"']
if len(batteries) != 1:
    sys.exit(f"ERROR: {entry}: the merged device tree has {len(batteries)} batteries instead of one")
battery, wrong = batteries[0], []
for name in ("constant-charge-voltage-max-microvolt", "factory-internal-resistance-micro-ohms",
             "ocv-capacity-celsius", "ocv-capacity-table-0", "voltage-min-design-microvolt"):
    if name not in battery:
        wrong.append(f"the battery has no {name}")
if battery.get("phandle") not in [props.get("monitored-battery") for props in nodes.values()]:
    wrong.append("no power supply has the battery as its monitored-battery")
# The curve is pairs of a voltage and a percentage.
curve = [int(value, 16) for value in battery.get("ocv-capacity-table-0", "").strip("<>").split()]
volts, percents = curve[::2], curve[1::2]
if curve and not (volts == sorted(set(volts), reverse=True) and percents == sorted(set(percents), reverse=True)
                  and len(volts) == len(percents) and percents[0] == 100 and percents[-1] == 0):
    wrong.append("the battery's ocv-capacity-table-0 does not fall from 100 to 0 percent")
limit = int(battery.get("voltage-min-design-microvolt", "<2900000>").strip("<>"), 0)
if limit != 2900000:
    wrong.append(f"the PMIC switches the device off at {limit / 1e6:.1f} V instead of 2.9 V")
for line in wrong:
    print(f"ERROR: {entry}: {line}", file=sys.stderr)
if dangling or wrong:
    sys.exit(1)
print(f"  {entry}: {len(refs)} pinctrl references, each names a node; the battery is full at "
      f"{volts[0] / 1e6:.3f} V and empty at {volts[-1] / 1e6:.3f} V, and the PMIC switches off at {limit / 1e6:.1f} V")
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
echo "  $checked overlay combinations apply, leave no pinctrl reference without a node and describe the battery"
