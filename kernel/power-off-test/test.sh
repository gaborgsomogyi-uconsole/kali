#!/bin/bash
#
# Does a shutdown switch the uConsole off? Starts the kernel of each package
# on an emulated Raspberry Pi 3 that has the uConsole's power chip, and gives
# the command poweroff, then halt on a second start. Each time the last thing
# on the chip's bus has to be the order to cut the power.
#
# The emulated chip is plain memory. The order is a write to its register
# 32H that sets bit 7 and keeps the other bits: 43H becomes C3H.
#
# Runs in the container of the Dockerfile next to it.
#
# Usage: test.sh <linux-image package>...
set -euo pipefail
[ $# -gt 0 ] || { echo "usage: test.sh <linux-image package>..." >&2; exit 2; }

ORDER='i2c_event start(addr:0x34)
i2c_send send(addr:0x34) data:0x32
i2c_send send(addr:0x34) data:0xc3
i2c_event finish(addr:0x34)'

make_board() { # <unpacked package>: kernel, device tree and first file system of the board
	local release
	release="$(ls "$1/lib/modules")"
	gzip -dc "$1/boot/vmlinuz-$release" >Image
	dtc -q -@ -I dts -O dtb -o chip.dtbo /t/board.dts
	fdtoverlay -i "$1/usr/lib/linux-image-$release/broadcom/bcm2710-rpi-3-b.dtb" -o board.dtb chip.dtbo
	mkdir -p root/bin root/proc root/sys root/dev
	cp /bin/busybox root/bin/
	install -m 755 /t/init root/init
	xz -dc "$1/lib/modules/$release/kernel/drivers/i2c/busses/i2c-bcm2708.ko.xz" >root/i2c-bcm2708.ko
	(cd root && find . | cpio -o -H newc --quiet) >initramfs
}

# The board starts one core (maxcpus=1). A Raspberry Pi 3 hands the
# interrupts of its devices round among the cores, also to those that the
# shutdown has stopped. A CM4 gives them to core 0, which shuts down last.
shut_down() { # <poweroff|halt>: gives the command on the board; the chip's bus goes into trace.log
	local line
	{ head -c 50 /dev/zero; printf '\x43'; head -c 461 /dev/zero; } >chip.bin
	timeout 60 qemu-system-aarch64 -M raspi3b -m 1G -smp 4 \
		-kernel Image -dtb board.dtb -initrd initramfs \
		-append "console=null rdinit=/init panic=-1 earlycon=pl011,0x3f201000 keep_bootcon loglevel=7 printk.devkmsg=on maxcpus=1 command=$1" \
		-display none -monitor none -serial file:serial.log -no-reboot \
		-drive if=none,id=chip,format=raw,file=chip.bin \
		-device at24c-eeprom,bus=i2c-bus.1,address=0x34,rom-size=512,address-size=1,drive=chip \
		-trace 'i2c_*' 2>trace.log || true
	for line in "AXP20X driver loaded" "TEST gives $1" "reboot: "; do
		grep -q -a -F "$line" serial.log && continue
		tail -n 20 serial.log
		echo "The board's log has no line with: $line"
		exit 2
	done
}

failed=0
for package in "$@"; do
	work="$(mktemp -d)"
	dpkg-deb -x "$package" "$work/package"
	cd "$work"
	make_board package
	for command in poweroff halt; do
		shut_down "$command"
		if [ "$(grep '^i2c_' trace.log | tail -n 4)" = "$ORDER" ]; then
			echo "$(basename "$package"), $command: the power chip is told to cut the power"
		else
			echo "$(basename "$package"), $command: the power chip is NOT told to cut the power"
			failed=1
		fi
	done
	cd /
	rm -rf "$work"
done
if [ "$failed" = 0 ]; then
	echo PASS
else
	echo FAIL
	exit 1
fi
