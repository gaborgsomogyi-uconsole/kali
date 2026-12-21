#!/bin/bash
#
# Writes a report of what the running uConsole system sees: kernel and
# packages, loaded modules, kernel warnings and errors, display, backlight,
# battery, input, sound, network and DKMS state. Run it once on each image
# to compare (for example the previous image and a new one), then compare
# the two reports with "diff -u old.txt new.txt". Kernel messages are
# written without timestamps so the comparison shows real differences.
#
#   sudo ./collect.sh [REPORT_FILE]
#
set -u

if [ "$(id -u)" -ne 0 ]; then
	echo "Run it with sudo: the kernel log and some device files need root." >&2
	exit 1
fi

REPORT="${1:-uconsole-report-$(uname -r)-$(date +%Y%m%d-%H%M%S).txt}"

section() { printf '\n===== %s\n' "$1"; }

{
	section "kernel"
	uname -a
	cat /proc/version
	section "model"
	tr -d '\0' </proc/device-tree/model
	echo
	section "kernel command line"
	cat /proc/cmdline
	section "kernel and firmware packages"
	dpkg-query -W -f '${db:Status-Abbrev} ${Package} ${Version}\n' \
		'linux-image-*' 'linux-headers-*' raspi-firmware 'uconsole-*' \
		brcmfmac-nexmon-dkms firmware-nexmon 2>/dev/null | awk '$1 ~ /^.i/'
	section "config.txt, active lines"
	grep -v -E '^[[:space:]]*(#|$)' /boot/firmware/config.txt
	section "booted kernel file"
	sha256sum /boot/firmware/kernel8.img "/boot/vmlinuz-$(uname -r)" 2>&1
	section "loaded modules"
	lsmod | awk 'NR > 1 {print $1}' | sort
	section "kernel warnings and errors"
	dmesg --notime --level=emerg,alert,crit,err,warn
	section "failed systemd units"
	systemctl --failed --no-legend --plain
	section "display connectors"
	for c in /sys/class/drm/card*-*; do
		[ -e "$c/status" ] || continue
		echo "$(basename "$c"): $(cat "$c/status"), first mode: $(head -n 1 "$c/modes" 2>/dev/null)"
	done
	section "backlight"
	for b in /sys/class/backlight/*; do
		[ -e "$b/brightness" ] || continue
		echo "$(basename "$b"): brightness $(cat "$b/brightness") of $(cat "$b/max_brightness")"
	done
	section "power supplies"
	for p in /sys/class/power_supply/*; do
		[ -e "$p/uevent" ] || continue
		echo "-- $(basename "$p")"
		grep -E '^POWER_SUPPLY_(TYPE|STATUS|ONLINE|PRESENT|HEALTH|CAPACITY|VOLTAGE_NOW|CURRENT_NOW)=' "$p/uevent"
	done
	section "input devices"
	grep -E '^N: ' /proc/bus/input/devices
	section "sound cards"
	cat /proc/asound/cards
	section "network interfaces"
	ip -br link
	section "Wi-Fi interface modes"
	iw list 2>/dev/null | sed -n '/Supported interface modes:/,/^[[:space:]]*Band /p'
	section "DKMS modules"
	dkms status 2>&1
	section "USB devices"
	lsusb 2>&1
} >"$REPORT" 2>&1

echo "Report written to $REPORT"
