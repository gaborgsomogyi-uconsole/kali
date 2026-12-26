#!/usr/bin/python3
"""Tests for uconsole-check.

Each test builds a test system, a folder that stands for a uConsole: its
files under root/, stand-in commands under bin/, shell scripts that answer
with the outputs in outputs/, and system.conf with the user id and the
time. The healthy
system is made from the outputs of a real uConsole CM4 running Kali; every
other test changes one thing in it and states exactly which line of the
check list has to change, and to what. uconsole-check runs with
--test-system, as on the uConsole, and its output is compared.

Usage: run-tests.py <uconsole-check program>
"""

import gzip
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import wave

PROGRAM = os.path.abspath(sys.argv[1])
# The package's version, from its changelog.
with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "debian", "changelog"),
          encoding="utf-8") as _f:
    VERSION = re.match(r"uconsole-check \(([^)]+)\) ", _f.readline()).group(1)
NOW = 1798020000  # 2026-12-23T10:00:00Z
RELEASE = "6.12.123-uconsole-rpi-v8"
PKGVER = "6.12.123-3"
# The kernel's version line, as /proc/version shows it and as the kernel
# image of the package 6.12.123-3 holds it.
BUILD = "#3 SMP PREEMPT Tue Dec 22 21:27:09 UTC 2026"
VERSION_LINE = (f"Linux version {RELEASE} (builder@uconsole-kernel) (aarch64-linux-gnu-gcc (Debian 16.2.0-8) "
                f"16.2.0, GNU ld (GNU Binutils for Debian) 2.47.50.20261212) {BUILD}")
SSID = "HomeNet-5G"
KEYBOARD_SERIAL = "0123456789ABCDEF"
BT_MAC = "D8:3A:DD:12:34:56"
CM4_SERIAL = "10000000abcdef01"

def shell_quote(text):
    return "'" + text.replace("'", "'\\''") + "'"


def stub_script(name, table, outdir):
    """A shell script that stands in for the command name: for each entry of
    the table that starts with name, a case pattern for its arguments, the
    exact ones first, then those with * as a wildcard. It runs the entry's
    shell commands ("sh"), if any, with the arguments as $1, $2 and so on,
    prints the entry's output, from a file, and exits with its code; for
    other arguments it says so and exits with 127."""
    exact, wild = [], []
    for n, (key, entry) in enumerate(table.items()):
        cmd, _, args = key.partition(" ")
        if cmd != name:
            continue
        for kind, field in (("out", "out"), ("err", "err")):
            with open(os.path.join(outdir, f"{n}.{kind}"), "w", encoding="utf-8") as f:
                f.write(entry.get(field, ""))
        action = (entry.get("sh", ":") + f'; cat "$D/{n}.out"; cat "$D/{n}.err" >&2; exit {entry.get("rc", 0)};;')
        exact.append(f"{shell_quote(args)}) {action}")
        if "*" in args:
            wild.append("*".join(shell_quote(part) for part in args.split("*")) + f") {action}")
    lines = ["#!/bin/sh", f"D={shell_quote(outdir)}", 'case "$*" in'] + exact + wild
    lines += [f'*) echo "no test output for: {name} $*" >&2; exit 127;;', "esac", ""]
    return "\n".join(lines)

# ------------------------------------------------------- the healthy system

CONFIG_TXT = """# For more options and information see
# http://rptl.io/configtxt
dtparam=audio=on

camera_auto_detect=1
display_auto_detect=1
auto_initramfs=1
dtoverlay=vc4-kms-v3d
max_framebuffers=2
disable_fw_kms_setup=1
disable_overscan=1
arm_boost=1

[cm4]
# Enable host mode on the 2711 built-in XHCI USB controller.
otg_mode=1

# uConsole CM4 hardware: DSI panel, keyboard, PMU/battery, backlight GPIO
dtoverlay=clockworkpi-uconsole
dtoverlay=audremap,pins_12_13
dtparam=ant2
gpio=10=ip,np
gpio=9=op,dh
enable_uart=1

[cm5]
dtoverlay=dwc2,dr_mode=host

[all]
"""

INPUT_DEVICES = f"""I: Bus=0003 Vendor=1d50 Product=615e Version=0111
N: Name="ZMK Project bb9900 Keyboard"
P: Phys=usb-fe9c0000.xhci-1.1/input0
S: Sysfs=/devices/platform/scb/fe9c0000.xhci/usb1/1-1/1-1.1/1-1.1:1.0/0003:1D50:615E.0001/input/input1
U: Uniq={KEYBOARD_SERIAL}
H: Handlers=sysrq kbd leds event0
B: PROP=0
B: EV=12001f

I: Bus=0000 Vendor=0000 Product=0000 Version=0000
N: Name="axp20x-pek"
P: Phys=m1kbd/input2
S: Sysfs=/devices/platform/soc/fe205000.i2c/i2c-0/0-0034/axp221-pek/input/input0
U: Uniq=
H: Handlers=kbd event1
B: PROP=0
B: EV=3

I: Bus=0003 Vendor=1d50 Product=615e Version=0111
N: Name="ZMK Project bb9900 Mouse"
P: Phys=usb-fe9c0000.xhci-1.1/input0
S: Sysfs=/devices/platform/scb/fe9c0000.xhci/usb1/1-1/1-1.1/1-1.1:1.0/0003:1D50:615E.0001/input/input2
U: Uniq={KEYBOARD_SERIAL}
H: Handlers=mouse0 event2
B: PROP=0
B: EV=17

I: Bus=001e Vendor=0000 Product=0000 Version=0001
N: Name="vc4-hdmi-0"
P: Phys=vc4-hdmi-0/input0
S: Sysfs=/devices/platform/soc/fef00700.hdmi/rc/rc0/input3
U: Uniq=
H: Handlers=kbd event3
B: PROP=20
B: EV=100017

"""

# The lights of the keyboard's HID light report (ZMK's report descriptor
# lists Num Lock to Kana), as the kernel's input-leds.c names them in
# /sys/class/leds for input1, the keyboard above.
LOCK_LEDS = ("numlock", "capslock", "scrolllock", "compose", "kana")

BATTERY_UEVENT = """DEVTYPE=power_supply
OF_NAME=battery-power-supply
OF_FULLNAME=/soc/i2c@7e205000/pmic@34/battery-power-supply
POWER_SUPPLY_NAME=axp20x-battery
POWER_SUPPLY_TYPE=Battery
POWER_SUPPLY_PRESENT=1
POWER_SUPPLY_ONLINE=1
POWER_SUPPLY_STATUS=Charging
POWER_SUPPLY_VOLTAGE_NOW=4210000
POWER_SUPPLY_CURRENT_NOW=6000
POWER_SUPPLY_HEALTH=Good
POWER_SUPPLY_CAPACITY=100
POWER_SUPPLY_TECHNOLOGY=Li-ion
"""

AC_UEVENT = """DEVTYPE=power_supply
OF_NAME=ac_power_supply
POWER_SUPPLY_NAME=axp22x-ac
POWER_SUPPLY_TYPE=Mains
POWER_SUPPLY_HEALTH=Good
POWER_SUPPLY_PRESENT=1
POWER_SUPPLY_ONLINE=1
"""

ASOUND_CARDS = """ 0 [vc4hdmi0       ]: vc4-hdmi - vc4-hdmi-0
                      vc4-hdmi-0
 1 [vc4hdmi1       ]: vc4-hdmi - vc4-hdmi-1
                      vc4-hdmi-1
 2 [Headphones     ]: bcm2835_headpho - bcm2835 Headphones
                      bcm2835 Headphones
"""

# The desktop settings files that kali-themes 2026.4.4 installs in /etc/xdg.
KALI_XFCONF = {
    "xfwm4.xml": """<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="button_layout" type="string" value="O|HMC"/>
    <property name="theme" type="string" value="Kali-Dark"/>
    <property name="title_font" type="string" value="Cantarell Bold 9"/>
    <property name="easy_click" type="string" value="Super"/>
    <property name="workspace_count" type="int" value="4"/>
    <property name="cycle_workspaces" type="bool" value="false"/>
    <property name="scroll_workspaces" type="bool" value="false"/>
    <property name="wrap_windows" type="bool" value="false"/>
    <property name="box_resize" type="bool" value="true"/>
    <property name="cycle_raise" type="bool" value="true"/>
    <property name="borderless_maximize" type="bool" value="false"/>
    <property name="workspace_names" type="array">
      <value type="string" value="1"/>
      <value type="string" value="2"/>
      <value type="string" value="3"/>
      <value type="string" value="4"/>
      <value type="string" value="5"/>
      <value type="string" value="6"/>
      <value type="string" value="7"/>
      <value type="string" value="8"/>
      <value type="string" value="9"/>
      <value type="string" value="0"/>
    </property>
  </property>
</channel>
""",
    "xfce4-power-manager.xml": """<?xml version="1.0" encoding="UTF-8"?>

<channel name="xfce4-power-manager" version="1.0">
  <property name="xfce4-power-manager" type="empty">
    <property name="power-button-action" type="uint" value="3"/>
    <property name="show-panel-label" type="int" value="0"/>
  </property>
</channel>
""",
    "xfce4-screensaver.xml": """<?xml version="1.1" encoding="UTF-8"?>

<channel name="xfce4-screensaver" version="1.0">
  <property name="lock" type="empty">
    <property name="embedded-keyboard" type="empty">
      <property name="enabled" type="bool" value="true"/>
      <property name="command" type="string" value="onboard -e"/>
    </property>
  </property>
</channel>

""",
}
XFCONF = "xfce4/xfconf/xfce-perchannel-xml"
# uconsole-defaults' own files, from its folder next to uconsole-check's.
DEFAULTS_SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "uconsole-defaults")


def defaults_file(path):
    with open(os.path.join(DEFAULTS_SRC, path), encoding="utf-8") as f:
        return f.read()


def xfconf_file(channel, properties):
    """A channel file that sets these properties: {path: (type, value)}."""
    tree = {}
    for path, typed in properties.items():
        node = tree
        for name in path.strip("/").split("/")[:-1]:
            node = node.setdefault(name, {})
        node[path.strip("/").split("/")[-1]] = typed

    def lines(node, depth):
        out = []
        for name, child in node.items():
            pad = "  " * depth
            if isinstance(child, dict):
                out += [f'{pad}<property name="{name}" type="empty">'] + lines(child, depth + 1) + [f"{pad}</property>"]
            else:
                out.append(f'{pad}<property name="{name}" type="{child[0]}" value="{child[1]}"/>')
        return out
    return "\n".join(['<?xml version="1.0" encoding="UTF-8"?>', "", f'<channel name="{channel}" version="1.0">']
                     + lines(tree, 1) + ["</channel>", ""])

KERNEL_LOG = """[    0.000000] kali-raspberrypi kernel: Booting Linux on physical CPU 0x0000000000 [0x410fd083]
[    0.000000] kali-raspberrypi kernel: Linux version 6.12.123-uconsole-rpi-v8 (builder@uconsole-kernel) #3 SMP PREEMPT
[    6.636721] kali-raspberrypi kernel: brcm-pcie fd500000.pcie: link down
[    6.662226] kali-raspberrypi kernel: spi-bcm2835 fe204800.spi: error -ENODEV: no tx-dma configuration found - not using dma mode
[    6.669869] kali-raspberrypi kernel: panel-cwu50 fe700000.dsi.0: supply vci not found, using dummy regulator
[    9.233744] kali-raspberrypi kernel: brcmfmac: loading out-of-tree module taints kernel.
[    9.802101] kali-raspberrypi kernel: brcmfmac: brcmf_c_preinit_dcmds: Firmware: BCM4345/6 wl0: Jan 12 2025 20:03:13 version 7.45.206 (nexmon.org: 2.2.2-552-gb8c6-2) FWID 01-88ee44ea
"""

KERNEL_ERRORS = """[    6.636721] kali-raspberrypi kernel: brcm-pcie fd500000.pcie: link down
[    6.662226] kali-raspberrypi kernel: spi-bcm2835 fe204800.spi: error -ENODEV: no tx-dma configuration found - not using dma mode
"""

PREVIOUS_RUN = """[   80.131372] kali-raspberrypi systemd[1]: Reached target reboot.target - System Reboot.
[   80.131453] kali-raspberrypi systemd[1]: Shutting down.
[   80.208042] kali-raspberrypi systemd-shutdown[1]: Syncing filesystems and block devices.
[   80.842804] kali-raspberrypi systemd-journald[291]: Received SIGTERM from PID 1 (systemd-shutdow).
[   80.843078] kali-raspberrypi systemd-journald[291]: Journal stopped
"""

FIRMWARE_LOG = """009680.133: dtb_file 'bcm2711-rpi-cm4.dtb'
009692.277: Loaded 'bcm2711-rpi-cm4.dtb' to 0x100 size 0xde3a
009730.685: dtparam: audio=on
009785.919: brfs: File read: /mfs/sd/overlays/vc4-kms-v3d-pi4.dtbo
009848.653: Loaded overlay 'vc4-kms-v3d-pi4'
010028.776: brfs: File read: /mfs/sd/overlays/clockworkpi-uconsole.dtbo
010054.496: Loaded overlay 'clockworkpi-uconsole'
010211.976: brfs: File read: /mfs/sd/overlays/audremap.dtbo
010218.790: Loaded overlay 'audremap'
010218.802: dtparam: pins_12_13=true
010219.082: dtparam: ant2=true
"""

PINCTRL_ALL = """ 4: op -- pu | hi // GPIO4 = output
 5: ip    pu | lo // GPIO5 = input
 6: a3    pu | hi // GPIO6 = SPI4_MOSI
 7: a3    pu | lo // GPIO7 = SPI4_SCLK
 8: ip    pu | lo // GPIO8 = input
 9: op -- pd | hi // GPIO9 = output
10: ip    pn | lo // GPIO10 = input
11: op -- pd | hi // GPIO11 = output
12: a0    pd | lo // GPIO12 = PWM0_0
13: a0    pd | lo // GPIO13 = PWM0_1
14: a5    pn | hi // GPIO14 = TXD1
15: a5    pu | lo // GPIO15 = RXD1
24: ip    pd | lo // GPIO24 = input
"""

IW_PHY0 = """Wiphy phy0
	Supported interface modes:
		 * IBSS
		 * managed
		 * AP
		 * monitor
		 * P2P-client
		 * P2P-GO
		 * P2P-device
	Band 1:
"""
# The uConsole's USB Wi-Fi adapter in the tests: a MediaTek MT7612U, as
# iw shows its radio.
IW_PHY2 = """Wiphy phy2
	Supported interface modes:
		 * IBSS
		 * managed
		 * AP
		 * AP/VLAN
		 * monitor
		 * mesh point
		 * P2P-client
		 * P2P-GO
	Band 1:
"""
# wlan0's access point, as iw dev wlan0 link shows it.
AP_MAC = "11:22:33:44:55:66"
IW_LINK = f"""Connected to {AP_MAC} (on wlan0)
	SSID: {SSID}
	freq: 5240.0
	signal: -66 dBm
	beacon int: 100
"""
# aireplay-ng --test against wlan0's access point, and against a weak
# access point that does not answer; its progress lines have the form
# " 1/ 2:  50%", the last one a time too.
AIREPLAY_WORKING = f"""14:50:08  Waiting for beacon frame (BSSID: {AP_MAC}) on channel 48
14:50:08  Trying broadcast probe requests...
14:50:08  Injection is working!
14:50:09  Found 1 AP 

14:50:09  Trying directed probe requests...
14:50:09  {AP_MAC} - channel: 0 - '{SSID}'

 0/ 1:   0%

 1/ 1: 100%

 1/ 2:  50%

 2/ 2: 100%

14:50:10  Ping (min/avg/max): 0.355ms/6.718ms/54.806ms Power: -51.00
14:50:10  29/30:  96%

"""
AIREPLAY_SILENT = """13:44:21  Trying broadcast probe requests...
13:44:22  No Answer...
13:44:22  Found 1 AP 

13:44:22  Trying directed probe requests...
13:44:22  AA:BB:CC:DD:EE:01 - channel: 1 - 'Neighbour'
13:44:22   0/1:   0%
13:44:28   0/30:   0%

"""
NM_STATES = "wlan0:connected\nlo:connected (externally)\np2p-dev-wlan0:disconnected\neth0:unavailable\n"


def usb_adapter(state="unmanaged"):
    """The MT7612U plugged in as wlan1, NetworkManager's state of it as given.
    On a uConsole device/.. is the USB device, which holds idVendor and
    idProduct; in a test system device is a folder, so its parent is the
    interface's own folder."""
    def change(system):
        system.links.update({"/sys/class/net/wlan1/phy80211": "../../ieee80211/phy2",
                             "/sys/class/net/wlan1/device/driver": "../../../../../../bus/usb/drivers/mt76x2u",
                             "/sys/class/net/wlan1/device/subsystem": "../../../../../../bus/usb"})
        system.files.update({"/sys/class/net/wlan1/idVendor": "0e8d\n", "/sys/class/net/wlan1/idProduct": "7612\n"})
        system.commands["iw phy phy2 info"] = ok(IW_PHY2)
        system.commands["nmcli -t -f DEVICE,STATE device"] = ok(NM_STATES.replace(
            "p2p-dev-wlan0", f"wlan1:{state}\np2p-dev-wlan0"))
    return change



BLUETOOTH_SHOW = f"""Controller {BT_MAC} (public)
	Manufacturer: 0x0131 (305)
	Name: kali-raspberrypi
	Powered: yes
	PowerState: on
	Discoverable: no
	Pairable: yes
"""

GLXINFO = """name of display: :0
display: :0  screen: 0
direct rendering: Yes
server glx extensions:
    GLX_ARB_create_context, GLX_EXT_texture_from_pixmap, GLX_MESA_copy_sub_buffer
client glx extensions:
    GLX_ARB_create_context, GLX_EXT_texture_from_pixmap, GLX_MESA_copy_sub_buffer
GLX version: 1.4
GLX extensions:
    GLX_ARB_create_context, GLX_MESA_copy_sub_buffer, GLX_MESA_swap_control
Extended renderer info (GLX_MESA_query_renderer):
    Vendor: Broadcom (0x14e4)
OpenGL vendor string: Broadcom
OpenGL renderer string: V3D 4.2.14.0
"""

GPG_KEY = """pub:-:255:22:3807B3A118235D31:1797894639:1892502639::-:::cSC:::::ed25519:::0:
fpr:::::::::5F9CCE50F71EDDF1C63C68D63807B3A118235D31:
uid:-::::1797894639::D563343B35D68924B716CEB8A103B31CF82C0A7B::gaborgsomogyi-uconsole apt repository <18561820+gaborgsomogyi@users.noreply.github.com>::::::::::0:
sub:-:255:22:FF8999AA4C3EC828:1797894641:1892502641:::::s:::::ed25519::
"""

PKG_FMT = "dpkg-query -W -f ${Package}\t${Version}\t${db:Status-Abbrev}\n"
UCONSOLE_QUERY = (PKG_FMT + " linux-image-uconsole-rpi-v8 linux-headers-uconsole-rpi-v8 pinctrl uconsole-audio"
                  " uconsole-check uconsole-defaults gaborgsomogyi-uconsole-archive-keyring")
UCONSOLE_POLICY = ("apt-cache policy pinctrl uconsole-audio uconsole-check uconsole-defaults "
                   "gaborgsomogyi-uconsole-archive-keyring")


def ok(out="", rc=0, err=""):
    return {"out": out, "rc": rc, "err": err}


def policy(*packages):
    """apt-cache policy's output for (name, installed, candidate) triples."""
    out = ""
    for name, inst, cand in packages:
        out += (f"{name}:\n  Installed: {inst}\n  Candidate: {cand}\n  Version table:\n"
                f" *** {inst} 500\n        500 https://gaborgsomogyi-uconsole.github.io/apt kali/main arm64 Packages\n"
                "        100 /var/lib/dpkg/status\n")
    return out


NEXMON_POLICY = "apt-cache policy brcmfmac-nexmon-dkms"
# The lines apt-cache policy prints under a version for where it comes
# from: the uConsole repository's released list and its candidates' list,
# Kali's archive, and the installed packages.
FROM_UCONSOLE = "        500 https://gaborgsomogyi-uconsole.github.io/apt kali/main arm64 Packages\n"
FROM_CANDIDATES = "          1 https://gaborgsomogyi-uconsole.github.io/apt kali-proposed/main arm64 Packages\n"
FROM_KALI = "        500 http://http.kali.org/kali kali-rolling/contrib arm64 Packages\n"
INSTALLED = "        100 /var/lib/dpkg/status\n"


def nexmon_policy(installed, candidate, *versions):
    """apt-cache policy's output for the nexmon driver package, as apt
    3.3.6 prints it: its versions from the newest down, each as (version,
    priority, the lines for where it comes from). A version that apt's
    preferences refuse has the priority -1."""
    out = f"brcmfmac-nexmon-dkms:\n  Installed: {installed}\n  Candidate: {candidate}\n  Version table:\n"
    for version, priority, sources in versions:
        out += (" *** " if version == installed else "     ") + f"{version} {priority}\n" + sources
    return out


FS_UUID = "79e77285-c1a0-4ef5-a977-69766f63cb99"
FINDMNT = "findmnt -n -P -o SOURCE,FSTYPE,UUID --target /"
CMDLINE_TXT = ("console=serial0,115200 console=tty1 root=PARTUUID=31a490c7-02 rootfstype=ext4 fsck.repair=yes "
               "rootwait net.ifnames=0 ds=nocloud\n")
# cmdline.txt as "uconsole-encrypt --start" leaves it.
CMDLINE_ENCRYPTED = CMDLINE_TXT.replace("root=PARTUUID=31a490c7-02", f"root=UUID={FS_UUID}").replace(
    "ds=nocloud\n", "ds=nocloud fbcon=rotate:1\n")
ENCRYPT_REQUEST = (f"DEVICE=/dev/mmcblk0p2\nSOURCE=PARTUUID=31a490c7-02\nFS_UUID={FS_UUID}\nNAME=root_crypt\n"
                   "CIPHER=xchacha12,aes-adiantum-plain64\nKEY_SIZE=256\nSECTOR_SIZE=4096\n")
# cryptsetup 2.8.9 on a uConsole encrypted by uconsole-encrypt.
CRYPT_STATUS = """/dev/mapper/root_crypt is active and is in use.
  type:    LUKS2
  cipher:  xchacha12,aes-adiantum-plain64
  keysize: 256 [bits]
  key location: keyring
  device:  /dev/mmcblk0p2
  sector size:  512 [bytes]
  offset:  32768 [512-byte units] (16777216 [bytes])
  size:    124178399 [512-byte units] (63579340288 [bytes])
  mode:    read/write
"""
LUKS_DUMP = "LUKS header information\nVersion:       \t2\nEpoch:         \t5\n"


def healthy_commands():
    return {
        FINDMNT: ok(f'SOURCE="/dev/mmcblk0p2" FSTYPE="ext4" UUID="{FS_UUID}"\n'),
        "uname -r": ok(RELEASE + "\n"),
        "dpkg-query -W -f ${Depends} linux-image-uconsole-rpi-v8": ok(f"linux-image-{RELEASE} (= {PKGVER})"),
        f"{PKG_FMT} linux-image-{RELEASE}": ok(f"linux-image-{RELEASE}\t{PKGVER}\tii \n"),
        f"{PKG_FMT} linux-image-*": ok(f"linux-image-{RELEASE}\t{PKGVER}\tii \n"
                                       f"linux-image-uconsole-rpi-v8\t{PKGVER}\tii \n"),
        UCONSOLE_QUERY: ok(f"gaborgsomogyi-uconsole-archive-keyring\t2026.12.21\tii \n"
                           f"linux-headers-uconsole-rpi-v8\t{PKGVER}\tii \n"
                           f"linux-image-uconsole-rpi-v8\t{PKGVER}\tii \n"
                           "pinctrl\t20261215-1\tii \nuconsole-audio\t1.0\tii \nuconsole-check\t1.0\tii \n"
                           "uconsole-defaults\t1.0\tii \n"),
        f"{PKG_FMT} clockworkpi-audio": ok("", 1, "dpkg-query: no packages found matching clockworkpi-audio\n"),
        f"{PKG_FMT} uconsole-4g-util-cm4": ok("uconsole-4g-util-cm4\t0.2\tii \n"),
        "dpkg --audit": ok(""),
        "systemctl is-enabled uconsole-audio.service": ok("enabled\n"),
        "systemctl show uconsole-audio.service -p ActiveState -p SubState -p NRestarts -p LoadState":
            ok("ActiveState=active\nSubState=running\nNRestarts=0\nLoadState=loaded\n"),
        "pinctrl get 10,11": ok("10: ip    pn | lo // GPIO10 = input\n11: op -- pd | hi // GPIO11 = output\n"),
        "pinctrl get 4-15,24": ok(PINCTRL_ALL),
        "vclog -m": ok(FIRMWARE_LOG),
        "nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device":
            ok(f"wlan0:wifi:connected:{SSID}\nlo:loopback:connected (externally):lo\n"
               "p2p-dev-wlan0:wifi-p2p:disconnected:\neth0:ethernet:unavailable:\n"),
        "nmcli -t -f TYPE,CONNECTION device": ok(f"wifi:{SSID}\nloopback:lo\nwifi-p2p:\nethernet:\n"),
        "journalctl -k -b --no-pager -o short-monotonic": ok(KERNEL_LOG),
        "journalctl -k -b -p err --no-pager -o short-monotonic": ok(KERNEL_ERRORS),
        "journalctl -b -1 -n 40 --no-pager -o short-monotonic": ok(PREVIOUS_RUN),
        "iw phy phy0 info": ok(IW_PHY0),
        "dkms status": ok(f"brcmfmac-nexmon/6.12.5, {RELEASE}, aarch64: installed (Original modules exist)\n"),
        "systemctl is-active bluetooth.service": ok("active\n"),
        "bluetoothctl show": ok(BLUETOOTH_SHOW),
        "lsusb": ok("Bus 001 Device 001: ID 1d6b:0002 Linux Foundation 2.0 root hub\n"
                    "Bus 001 Device 002: ID 05e3:0608 Genesys Logic, Inc. Hub\n"
                    "Bus 001 Device 003: ID 1d50:615e OpenMoko, Inc. bb9900\n"),
        "systemctl is-active ModemManager.service": ok("active\n"),
        "systemd-analyze": ok("Startup finished in 4.859s (kernel) + 8.020s (userspace) = 12.880s \n"
                              "graphical.target reached after 8.019s in userspace.\n"),
        "systemd-analyze blame --no-pager": ok("2.375s dev-mmcblk0p2.device\n1.340s NetworkManager.service\n"
                                               "1.223s systemd-journal-flush.service\n 932ms networking.service\n"),
        "systemctl --failed --no-legend --plain": ok(""),
        "vcgencmd get_throttled": ok("throttled=0x0\n"),
        "loginctl list-sessions --no-legend": ok("2 1000 kali seat0 1159 user    - no -\n"
                                                 "3 1000 kali -     1228 manager - no -\n"),
        "loginctl show-session 2 -p Name -p Type -p State -p Class -p Display":
            ok("Name=kali\nDisplay=:0\nType=x11\nClass=user\nState=active\n"),
        "loginctl show-session 3 -p Name -p Type -p State -p Class -p Display":
            ok("Name=kali\nDisplay=\nType=unspecified\nClass=manager\nState=active\n"),
        "pgrep -u 1000 -x xfwm4": ok("1409\n"),
        "pgrep -u 1000 -x xfconfd": ok("1500\n"),
        "pgrep -u 1000 -x xfce4-session": ok("1183\n"),
        "glxinfo": ok(GLXINFO),
        "gpg --homedir * --show-keys --with-colons *": ok(GPG_KEY),
        "timedatectl show -p Timezone -p NTP -p NTPSynchronized": ok("Timezone=Europe/Budapest\nNTP=yes\n"
                                                                    "NTPSynchronized=yes\n"),
        "apt-cache policy linux-image-uconsole-rpi-v8": ok(policy(("linux-image-uconsole-rpi-v8", PKGVER, PKGVER))),
        UCONSOLE_POLICY: ok(policy(
            ("pinctrl", "20261215-1", "20261215-1"), ("uconsole-audio", "1.0", "1.0"),
            ("uconsole-check", "1.1", "1.1"), ("uconsole-defaults", "1.0", "1.0"),
            ("gaborgsomogyi-uconsole-archive-keyring", "2026.12.21", "2026.12.21"))),
        NEXMON_POLICY: ok(nexmon_policy("6.12.5+uconsole1", "6.12.5+uconsole1",
                                        ("6.12.5+uconsole1", 500, FROM_UCONSOLE + INSTALLED),
                                        ("6.12.5", 500, FROM_KALI))),
        "uname -a": ok(f"Linux kali-raspberrypi {RELEASE} #3 SMP PREEMPT Tue Dec 22 21:30:00 UTC 2026 aarch64 GNU/Linux\n"),
        "lsmod": ok("Module                  Size  Used by\npanel_cwu50            16384  1\nocp8178_bl             12288  0\n"),
        "ip -br link": ok(f"lo               UNKNOWN        00:00:00:00:00:00 <LOOPBACK,UP,LOWER_UP>\n"
                          f"wlan0            UP             {BT_MAC.lower()} <BROADCAST,MULTICAST,UP,LOWER_UP>\n"),
        "journalctl -k -b -p warning --no-pager -o short-monotonic":
            ok("[    6.669869] kali-raspberrypi kernel: panel-cwu50 fe700000.dsi.0: supply vci not found\n"),
        "dpkg-query -W -f ${Package} ${Version}\n raspi-firmware firmware-nexmon brcmfmac-nexmon-dkms "
        "uconsole-4g-util-cm4 mesa-libgallium libgl1-mesa-dri libglx-mesa0 libegl-mesa0 libdrm2 xserver-xorg-core "
        "xfwm4 lightdm network-manager modemmanager bluez pipewire kali-themes":
            ok("raspi-firmware 1:1.20260915-1~bookworm\nmesa-libgallium 26.3.2-2\nxfwm4 4.20.0-1+b1\n"),
        "df -B1 --output=target,size,avail / /boot/firmware":
            ok("Mounted on       1B-blocks       Avail\n/              62483226624 43969626112\n"
               "/boot/firmware   263240192   203832832\n"),
    }


def cells(*values):
    return b"".join(struct.pack(">I", v) for v in values)


def healthy_devicetree():
    """{path: bytes} below /proc/device-tree: the parts uconsole-check reads,
    as the firmware builds them with the fixed uConsole overlay."""
    return {
        "model": b"Raspberry Pi Compute Module 4 Rev 1.0\0",
        "serial-number": CM4_SERIAL.encode() + b"\0",
        "soc/spi@7e204000/status": b"disabled\0",
        "soc/spi@7e204000/pinctrl-0": cells(0x0e, 0x0f),
        "soc/spi@7e204800/status": b"okay\0",
        "soc/spi@7e204800/pinctrl-0": cells(0x41, 0x42),
        "soc/gpio@7e200000/spi0_pins/phandle": cells(0x0e),
        "soc/gpio@7e200000/spi0_pins/brcm,pins": cells(9, 10, 11),
        "soc/gpio@7e200000/spi0_cs_pins/phandle": cells(0x0f),
        "soc/gpio@7e200000/spi0_cs_pins/brcm,pins": cells(8, 7),
        "soc/gpio@7e200000/spi4_pins/phandle": cells(0x41),
        "soc/gpio@7e200000/spi4_pins/brcm,pins": cells(6, 7),
        "soc/gpio@7e200000/spi4_cs_pins/phandle": cells(0x42),
        "soc/gpio@7e200000/spi4_cs_pins/brcm,pins": cells(4),
        "soc/i2c@7e205000/pinctrl-0": cells(0x43),
        "soc/gpio@7e200000/i2c0_pins/phandle": cells(0x43),
        "soc/dsi@7e700000/panel@0/compatible": b"cw,cwu50\0",
        "backlight@0/compatible": b"ocp8178-backlight\0",
        "battery@0/compatible": b"simple-battery\0",
        "soc/i2c@7e205000/pmic@34/compatible": b"x-powers,axp221\0",
    }


def kernel_image(version_line):
    """A stand-in for /boot/vmlinuz-<release>: gzip-compressed, with the
    version line among other bytes, as in the kernel image."""
    return gzip.compress(b"\0" * 56 + b"ARMd" + b"kernel image " * 100 + version_line.encode() + b"\n\0"
                         + b"more kernel image " * 100, mtime=0)


def healthy_files():
    kernel = kernel_image(VERSION_LINE)
    initrd = b"initramfs " * 100
    dtb = b"cm4 device tree " * 50
    overlay = b"uconsole overlay " * 20
    files = {
        "/etc/uconsole-image": ('NAME="Kali Linux 2026.3 for the ClockworkPi uConsole CM4"\n'
                                "BUILD_COMMIT=0123456789abcdef0123456789abcdef01234567\n"
                                "BUILT_AT=2026-12-23T08:00:00Z\nWITH_4G=yes\n"
                                f"KERNEL={RELEASE}\nKERNEL_PACKAGE_VERSION={PKGVER}\n"),
        "/etc/passwd": ("root:x:0:0:root:/root:/usr/bin/zsh\n"
                        "kali:x:1000:1003:,,,:/home/kali:/usr/bin/zsh\n"
                        "nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n"),
        "/boot/firmware/config.txt": CONFIG_TXT,
        "/boot/firmware/cmdline.txt": CMDLINE_TXT,
        "/proc/version": VERSION_LINE + "\n",
        f"/boot/vmlinuz-{RELEASE}": kernel,
        "/boot/firmware/kernel8.img": kernel,
        f"/boot/initrd.img-{RELEASE}": initrd,
        "/boot/firmware/initramfs8": initrd,
        f"/usr/lib/linux-image-{RELEASE}/broadcom/bcm2711-rpi-cm4.dtb": dtb,
        "/boot/firmware/bcm2711-rpi-cm4.dtb": dtb,
        f"/usr/lib/linux-image-{RELEASE}/overlays/clockworkpi-uconsole.dtbo": overlay,
        "/boot/firmware/overlays/clockworkpi-uconsole.dtbo": overlay,
        f"/usr/lib/linux-image-{RELEASE}/overlays/audremap.dtbo": b"audremap",
        "/boot/firmware/overlays/audremap.dtbo": b"audremap",
        f"/usr/lib/linux-image-{RELEASE}/overlays/vc4-kms-v3d.dtbo": b"vc4",
        "/boot/firmware/overlays/vc4-kms-v3d.dtbo": b"vc4",
        f"/usr/lib/linux-image-{RELEASE}/overlays/dwc2.dtbo": b"dwc2",
        "/boot/firmware/overlays/dwc2.dtbo": b"dwc2",
        f"/usr/lib/linux-image-{RELEASE}/overlays/README": b"readme",
        "/boot/firmware/overlays/README": b"readme",
        "/etc/kernel/postinst.d/z50-raspi-firmware": "#!/bin/sh\n",
        "/etc/kernel/postrm.d/z50-raspi-firmware": "#!/bin/sh\n",
        "/etc/initramfs/post-update.d/z50-raspi-firmware": "#!/bin/sh\n",
        "/etc/apt/preferences.d/uconsole-kernel": (
            "# The uConsole kernel replaces Kali's kernels: never install those again.\n"
            "Package: linux-image-* linux-headers-* linux-kbuild-*\nPin: release o=Kali\nPin-Priority: -1\n"),
        "/etc/apt/sources.list.d/gaborgsomogyi-uconsole.sources": (
            "Types: deb\nURIs: https://gaborgsomogyi-uconsole.github.io/apt\nSuites: kali\nComponents: main\n"
            "Architectures: arm64\nSigned-By: /usr/share/keyrings/gaborgsomogyi-uconsole-archive-keyring.gpg\n"),
        "/usr/share/keyrings/gaborgsomogyi-uconsole-archive-keyring.gpg": b"\x98\x33 binary key",
        "/sys/class/drm/card1-DSI-1/status": "connected\n",
        "/sys/class/drm/card1-DSI-1/modes": "720x1280\n",
        "/sys/class/drm/card1-HDMI-A-1/status": "disconnected\n",
        "/sys/class/backlight/backlight@0/brightness": "5\n",
        "/sys/class/backlight/backlight@0/max_brightness": "9\n",
        "/sys/class/backlight/backlight@0/actual_brightness": "5\n",
        "/sys/class/power_supply/axp20x-battery/uevent": BATTERY_UEVENT,
        "/sys/class/power_supply/axp22x-ac/uevent": AC_UEVENT,
        "/sys/class/power_supply/axp22x-ac/online": "1\n",
        "/sys/class/thermal/thermal_zone0/temp": "48200\n",
        "/proc/bus/input/devices": INPUT_DEVICES,
        "/proc/asound/cards": ASOUND_CARDS,
        "/etc/lightdm/setup.sh": "#!/bin/bash\nxrandr --output DSI-1 --rotate right\nexit 0\n",
        "/etc/lightdm/lightdm.conf.d/50-uconsole.conf": ("[LightDM]\nlogind-check-graphical=false\n\n"
                                                         "[Seat:*]\ngreeter-setup-script=/etc/lightdm/setup.sh\n"),
        "/etc/X11/Xsession.d/45uconsole-defaults": defaults_file("45uconsole-defaults"),
        "/usr/lib/udev/rules.d/85-uconsole-usb-wifi.rules": defaults_file("85-uconsole-usb-wifi.rules"),
        # The settings service of kali's desktop, started with the session
        # script's folders.
        "/proc/1500/environ": "HOME=/home/kali\0XDG_CONFIG_DIRS=/etc/uconsole/xdg:/etc/xdg\0XDG_SESSION_TYPE=x11\0",
        # The session, which passed its environment to D-Bus for xfconfd.
        "/proc/1183/environ": "HOME=/home/kali\0XDG_CONFIG_DIRS=/etc/uconsole/xdg:/etc/xdg\0XDG_SESSION_TYPE=x11\0",
        "/etc/network/interfaces": "source-directory /etc/network/interfaces.d\n\nauto lo\n  iface lo inet loopback\n",
        "/usr/bin/pinctrl": "#!/bin/sh\n",
    }
    for path, data in healthy_devicetree().items():
        files["/proc/device-tree/" + path] = data
    for led in LOCK_LEDS:
        files[f"/sys/class/leds/input1::{led}/brightness"] = "0\n"
    for name, text in KALI_XFCONF.items():
        files[f"/etc/xdg/{XFCONF}/{name}"] = text
        files[f"/etc/uconsole/xdg/{XFCONF}/{name}"] = defaults_file(f"xdg/{XFCONF}/{name}")
    return files


DIRS = ("/sys/class/bluetooth/hci0", "/etc/network/interfaces.d", "/home/kali",
        "/sys/bus/platform/drivers/brcmfmac", "/sys/class/ieee80211/phy0")
LINKS = {"/sys/class/net/wlan0/device/driver": "../../../../bus/platform/drivers/brcmfmac",
         "/sys/class/net/wlan0/phy80211": "../../ieee80211/phy0"}


class TestSystem:
    def __init__(self):
        self.files = healthy_files()
        self.commands = healthy_commands()
        self.dirs = list(DIRS)
        self.links = dict(LINKS)
        self.euid = 0

    def build(self, where):
        root = os.path.join(where, "root")
        for path, data in self.files.items():
            full = root + path
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "wb") as f:
                f.write(data if isinstance(data, bytes) else data.encode())
        for d in self.dirs:
            os.makedirs(root + d, exist_ok=True)
        for link, target in self.links.items():
            os.makedirs(os.path.dirname(root + link), exist_ok=True)
            os.symlink(target, root + link)
        os.makedirs(os.path.join(where, "bin"))
        outdir = os.path.join(where, "outputs")
        os.makedirs(outdir)
        for name in {key.split()[0] for key in self.commands}:
            path = os.path.join(where, "bin", name)
            with open(path, "w", encoding="utf-8") as f:
                f.write(stub_script(name, self.commands, outdir))
            os.chmod(path, 0o755)
        # The stand-in scripts need cat and mkdir from the real system.
        for tool in ("cat", "mkdir"):
            os.symlink(shutil.which(tool), os.path.join(where, "bin", tool))
        with open(os.path.join(where, "system.conf"), "w") as f:
            f.write(f"euid={self.euid}\nnow={NOW}\n")


def run(system, *args):
    where = tempfile.mkdtemp(prefix="uconsole-check-test-")
    try:
        system.build(where)
        p = subprocess.run([sys.executable, PROGRAM, "--test-system", where] + list(args),
                           capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL,
                           env=dict(os.environ, TZ="UTC"))
        reports = sorted(os.listdir(os.path.join(where, "reports"))) if os.path.isdir(
            os.path.join(where, "reports")) else []
        report = ""
        if reports:
            with open(os.path.join(where, "reports", reports[0]), encoding="utf-8") as f:
                report = f.read()
        return p.returncode, p.stdout.replace(where, "<test>"), p.stderr, reports, report.replace(where, "<test>")
    finally:
        shutil.rmtree(where)


def check_lines(output):
    """{check id: "STATUS line"} from the Checks section."""
    lines, inside = {}, False
    for line in output.splitlines():
        if line == "Checks":
            inside = True
            continue
        if inside and not line.strip():
            break
        if inside:
            m = re.match(r"^  (PROBLEM|WARNING|OK|NOT CHECKED)\s+(\S+)\s+(.*)$", line)
            if m:
                lines[m.group(2)] = f"{m.group(1)} {m.group(3)}"
    return lines


def summary_lines(output):
    out, inside = [], False
    for line in output.splitlines():
        if line == "Summary":
            inside = True
            continue
        if inside and not line.strip():
            break
        if inside:
            out.append(line.strip())
    return out


# ------------------------------------------------------------------ tests

HEALTHY = {
    "system.model": "OK Raspberry Pi Compute Module 4 Rev 1.0",
    "kernel.running": f"OK running the uConsole kernel {RELEASE} (package {PKGVER})",
    "kernel.installed": f"OK linux-image-uconsole-rpi-v8 {PKGVER} installs the kernel {RELEASE}",
    "kernel.boot-files": f"OK kernel8.img, initramfs8 and 6 device tree files match the kernel {RELEASE}",
    "kernel.hooks": "OK raspi-firmware's three kernel hooks are in place",
    "kernel.kali-pin": "OK apt never installs Kali's own kernels",
    "boot.config": "OK config.txt sets up the uConsole's overlays, sound, antenna and GPIO lines, and leaves SPI0 off",
    "boot.devicetree": "OK the uConsole overlay is applied, SPI0 is off, and all 5 pinctrl references resolve",
    "boot.firmware-log": "OK the firmware loaded vc4-kms-v3d-pi4, clockworkpi-uconsole, audremap",
    "screen.panel": "OK the built-in screen is connected, 720x1280 (card1-DSI-1)",
    "screen.rotation": "OK lightdm rotates the screen to landscape at login",
    "screen.backlight": "OK backlight backlight@0 at 5 of 9",
    "screen.blanking": "OK the screen saver does not start by itself, and the screen does not go dark or dim",
    "power.battery": "OK battery 100%, charging, 4.21 V, health Good; charger connected",
    "input.keyboard": "OK keyboard: ZMK Project bb9900 Keyboard; trackpad: ZMK Project bb9900 Mouse",
    "audio.service": "OK uconsole-audio.service is enabled and running",
    "audio.lines": "OK no headphones, speaker amplifier on (GPIO 10 lo, GPIO 11 hi)",
    "audio.card": "OK sound card bcm2835 Headphones is present",
    "gpio.lines": "OK SPI4 has GPIO 6 and 7, the backlight GPIO 9, the sound GPIO 12 and 13",
    "tools.pinctrl": "OK services run the packaged /usr/bin/pinctrl",
    "wifi.device": "OK Wi-Fi is connected (brcmfmac, nexmon firmware)",
    "wifi.monitor": "OK the Wi-Fi driver offers monitor mode; use it with wlan0 disconnected",
    "wifi.adapters": "OK no other Wi-Fi adapter",
    "wifi.dkms": f"OK brcmfmac-nexmon built for {RELEASE}",
    "wifi.driver-package": "OK the uConsole repository has the newest nexmon driver package (6.12.5+uconsole1)",
    "bluetooth.adapter": "OK the Bluetooth adapter is on",
    "fourg.modem": "OK the modem is switched off (switch it on with: sudo uconsole-4g enable)",
    "system.startup": "OK the last start took 12.9 s",
    "system.failed-units": "OK no service failed",
    "system.kernel-log": "OK no error messages except 2 known harmless ones",
    "power.supply": "OK no under-voltage or throttling since the start, CPU at 48 C",
    "system.last-shutdown": "OK the previous run ended with a clean restart",
    "desktop.vsync": "OK xfwm4 uses XPresent for vsync",
    "desktop.running": "OK xfwm4 runs in every desktop session",
    "desktop.glx": "OK Mesa does not offer GLX_EXT_texture_from_pixmap (a Mesa bug); XPresent does not need it",
    "desktop.defaults": "OK the desktop reads the uConsole's defaults",
    "packages.uconsole": "OK the uConsole packages are installed and up to date",
    "packages.repository": ("OK apt takes uConsole packages from https://gaborgsomogyi-uconsole.github.io/apt; "
                            "its key is valid until 2029-12-20"),
    "network.ifupdown": "OK ifupdown does not set up eth0; no wait for a cable",
    "system.disk": "OK /: 40.9 GiB free of 58.2 GiB; /boot/firmware: 194.4 MiB free of 251.0 MiB",
    "system.encryption": "OK the system is not encrypted",
    "system.clock": "OK the clock is synchronised over NTP; time zone Europe/Budapest",
}

FAILURES = []


def expect(name, condition, message):
    if condition:
        print(f"PASS {name}")
    else:
        print(f"FAIL {name}: {message}")
        FAILURES.append(name)


def case(name, change, expected, summary=None, exit_code=None, args=()):
    """Changes the healthy system; the checks named in expected must read
    exactly so, every other check as on the healthy system."""
    system = TestSystem()
    change(system)
    rc, out, err, _, _ = run(system, *args)
    got = check_lines(out)
    want = dict(HEALTHY)
    want.update(expected)
    diffs = [f"{cid}: expected {want.get(cid)!r}, got {got.get(cid)!r}"
             for cid in sorted(set(want) | set(got)) if want.get(cid) != got.get(cid)]
    if summary is not None:
        lines = summary_lines(out)
        if summary not in lines:
            diffs.append(f"summary has no line {summary!r}; it has {lines!r}")
    if exit_code is not None and rc != exit_code:
        diffs.append(f"exit code {rc}, expected {exit_code}")
    if err.strip():
        diffs.append("stderr: " + err.strip())
    expect(name, not diffs, "\n  " + "\n  ".join(diffs) + ("\n--- output ---\n" + out if diffs else ""))


def set_cmd(name, out=None, rc=0, err=""):
    def change(system):
        system.commands[name] = {"out": out or "", "rc": rc, "err": err}
    return change


def all_of(*changes):
    def change(system):
        for c in changes:
            c(system)
    return change


def set_file(path, data):
    def change(system):
        system.files[path] = data
    return change


def drop_file(path):
    def change(system):
        del system.files[path]
    return change


def main():
    # The healthy system: every check OK, exit code 0, the report saved.
    rc, out, err, reports, report = run(TestSystem())
    got = check_lines(out)
    diffs = [f"{cid}: expected {HEALTHY.get(cid)!r}, got {got.get(cid)!r}"
             for cid in sorted(set(HEALTHY) | set(got)) if HEALTHY.get(cid) != got.get(cid)]
    expect("healthy system: every check as expected", not diffs, "\n  " + "\n  ".join(diffs) + "\n" + out)
    expect("healthy system: exit code 0", rc == 0, f"exit code {rc}")
    expect("healthy system: summary", summary_lines(out) == ["0 problems, 0 warnings, 0 not checked.",
                                                             "Everything that was checked works."],
           repr(summary_lines(out)))
    expect("healthy system: header", out.splitlines()[0] == f"uConsole check {VERSION}, 2026-12-23 10:00:00 UTC, kernel {RELEASE}"
           and out.splitlines()[1] == "Installed from: Kali Linux 2026.3 for the ClockworkPi uConsole CM4, built "
                                      "2026-12-23T08:00:00Z (commit 0123456789ab)", "\n".join(out.splitlines()[:2]))
    expect("report saved under the start time", reports == ["2026-12-23T10-00-00Z.txt", "latest.txt"], repr(reports))
    expect("report points at itself", "Full report: <test>/reports/2026-12-23T10-00-00Z.txt" in out, out[-300:])
    for secret in (SSID, KEYBOARD_SERIAL, BT_MAC, CM4_SERIAL):
        expect(f"{secret} is hidden in the output and the report", secret not in out and secret not in report,
               "found it")
    expect("hidden values are marked", "wlan0:wifi:connected:<hidden>" in report
           and "Controller xx:xx:xx:xx:xx:xx (public)" in report, report[:2000])
    expect("the report lists every command and its output", "$ vcgencmd get_throttled" in report
           and "throttled=0x0" in report and "Details of every check" in report, report[-1500:])
    system = TestSystem()
    long_log = KERNEL_LOG + "".join(f"[  {100 + i}.000000] kali-raspberrypi kernel: message {i}\n" for i in range(600))
    system.commands["journalctl -k -b --no-pager -o short-monotonic"] = ok(long_log)
    _, _, _, _, long_report = run(system)
    expect("the report keeps the whole kernel log", "message 0\n" in long_report
           and "message 599\n" in long_report and "more lines" not in long_report, long_report[-500:])
    expect("the report keeps the system snapshot",
           all(t in report for t in ("$ lsmod", "panel_cwu50            16384  1", "$ ip -br link",
                                     "mesa-libgallium 26.3.2-2", "supply vci not found",
                                     "kernel command line: (not readable)")), report[-2500:])

    # One fault at a time.
    case("a raspi-firmware hook is missing", drop_file("/etc/kernel/postrm.d/z50-raspi-firmware"),
         {"kernel.hooks": "PROBLEM missing: /etc/kernel/postrm.d/z50-raspi-firmware"},
         "PROBLEM     Boot partition: kernel updates no longer reach the boot partition, because raspi-firmware's "
         "hooks are missing. Restore them: sudo apt install --reinstall raspi-firmware", exit_code=1)
    case("config.txt switches on SPI0",
         set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("dtparam=ant2\n", "dtparam=ant2\ndtparam=spi=on\n")),
         {"boot.config": "PROBLEM line 22 switches on SPI0"},
         "PROBLEM     Hardware setup: config.txt switches on SPI0 (dtparam=spi=on), whose pins the uConsole uses for "
         "the screen, the backlight and the sound. Remove that line and restart.", exit_code=1)
    case("config.txt switches on SPI0 in a list",
         set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("dtparam=ant2\n", "dtparam=ant2,spi\n")),
         {"boot.config": "PROBLEM line 21 switches on SPI0"}, exit_code=1)
    case("config.txt switching SPI0 off is fine",
         set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("dtparam=ant2\n", "dtparam=ant2\ndtparam=spi=off\n")),
         {}, exit_code=0)
    case("SPI0 switched on only for the CM5 is fine",
         set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("[cm5]\n", "[cm5]\ndtparam=spi=on\n")),
         {}, exit_code=0)
    case("config.txt loads a test overlay instead of clockworkpi-uconsole",
         set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("dtoverlay=clockworkpi-uconsole\n",
                                                                  "dtoverlay=clockworkpi-uconsole-fixtest\n")),
         {"boot.config": "PROBLEM missing dtoverlay=clockworkpi-uconsole; line 19 loads clockworkpi-uconsole-fixtest, "
                         "which does not exist"}, exit_code=1)
    case("config.txt lacks the antenna setting",
         set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("dtparam=ant2\n", "")),
         {"boot.config": "WARNING missing dtparam=ant2"},
         "WARNING     Hardware setup: Wi-Fi uses the CM4's own antenna instead of the uConsole's. Add the line "
         "dtparam=ant2 to the [cm4] section of /boot/firmware/config.txt and restart.", exit_code=0)
    case("a dangling pinctrl reference in the running device tree",
         set_file("/proc/device-tree/soc/spi@7e204000/pinctrl-0", cells(0x0e, 0x99)),
         {"boot.devicetree": "PROBLEM broken pin settings"}, exit_code=1)
    case("SPI0 is on in the running device tree",
         set_file("/proc/device-tree/soc/spi@7e204000/status", b"okay\0"),
         {"boot.devicetree": "PROBLEM SPI0 is on"}, exit_code=1)
    case("the uConsole overlay was not applied",
         drop_file("/proc/device-tree/backlight@0/compatible"),
         {"boot.devicetree": "PROBLEM uConsole overlay not applied"}, exit_code=1)
    case("the firmware did not load audremap",
         set_cmd("vclog -m", FIRMWARE_LOG.replace("Loaded overlay 'audremap'", "")),
         {"boot.firmware-log": "PROBLEM not loaded: audremap"},
         "PROBLEM     Hardware setup: at the last start the firmware did not load audremap, so the speaker and the "
         "headphones stay silent. Check that /boot/firmware/config.txt loads them and that their files are in "
         "/boot/firmware/overlays, then restart.", exit_code=1)
    case("a hand-made copy of the uConsole overlay",
         all_of(set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("dtoverlay=clockworkpi-uconsole\n",
                                                                         "dtoverlay=clockworkpi-uconsole-fixtest\n")),
                set_file("/boot/firmware/overlays/clockworkpi-uconsole-fixtest.dtbo", b"fixed by hand"),
                set_cmd("vclog -m", FIRMWARE_LOG.replace("clockworkpi-uconsole", "clockworkpi-uconsole-fixtest"))),
         {"boot.config": "WARNING line 19 loads clockworkpi-uconsole-fixtest, not the kernel's own uConsole overlay",
          "boot.firmware-log": "OK the firmware loaded vc4-kms-v3d-pi4, clockworkpi-uconsole-fixtest, audremap"},
         "WARNING     Hardware setup: config.txt loads the overlay clockworkpi-uconsole-fixtest instead of "
         "clockworkpi-uconsole, the kernel's own uConsole overlay for a CM4. If the screen, the battery readings and "
         "the backlight work, that is fine for now, but kernel updates do not update clockworkpi-uconsole-fixtest. "
         "To use the kernel's overlay, change that line to dtoverlay=clockworkpi-uconsole and restart.", exit_code=0)
    case("the kernel's CM4 variant of the uConsole overlay",
         all_of(set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("dtoverlay=clockworkpi-uconsole\n",
                                                                         "dtoverlay=clockworkpi-uconsole-cm4\n")),
                set_file("/boot/firmware/overlays/clockworkpi-uconsole-cm4.dtbo", b"cm4 variant"),
                set_file(f"/usr/lib/linux-image-{RELEASE}/overlays/clockworkpi-uconsole-cm4.dtbo", b"cm4 variant"),
                set_cmd("vclog -m", FIRMWARE_LOG.replace("clockworkpi-uconsole", "clockworkpi-uconsole-cm4"))),
         {"boot.firmware-log": "OK the firmware loaded vc4-kms-v3d-pi4, clockworkpi-uconsole-cm4, audremap",
          "kernel.boot-files": f"OK kernel8.img, initramfs8 and 7 device tree files match the kernel {RELEASE}"},
         exit_code=0)
    case("no uConsole overlay at all",
         all_of(set_file("/boot/firmware/config.txt", CONFIG_TXT.replace("dtoverlay=clockworkpi-uconsole\n", "")),
                set_cmd("vclog -m", FIRMWARE_LOG.replace("Loaded overlay 'clockworkpi-uconsole'", ""))),
         {"boot.config": "PROBLEM missing dtoverlay=clockworkpi-uconsole",
          "boot.firmware-log": "PROBLEM not loaded: clockworkpi-uconsole"},
         "PROBLEM     Hardware setup: the screen, the battery readings and the backlight need the uConsole overlay, "
         "which config.txt does not load. Add the line dtoverlay=clockworkpi-uconsole to the [cm4] section of "
         "/boot/firmware/config.txt and restart.", exit_code=1)
    case("the firmware reports an overlay error",
         set_cmd("vclog -m", FIRMWARE_LOG + "010300.000: Failed to load overlay 'clockworkpi-uconsole'\n"),
         {"boot.firmware-log": "PROBLEM the firmware reported overlay errors"}, exit_code=1)
    case("the running kernel is not the uConsole kernel", set_cmd("uname -r", "6.12.34+rpt-rpi-v8\n"),
         {"kernel.running": "PROBLEM running 6.12.34+rpt-rpi-v8, not a uConsole kernel",
          "wifi.dkms": "PROBLEM not built: brcmfmac-nexmon for 6.12.34+rpt-rpi-v8"}, exit_code=1)

    # The kernel package upgraded to another build of the release that
    # runs: the image on the disk is the new build, the old one runs on.
    earlier = "#2 SMP PREEMPT Mon Dec 21 09:15:42 UTC 2026"
    case("the installed kernel is another build of the release that runs",
         set_file("/proc/version", VERSION_LINE.replace(BUILD, earlier) + "\n"),
         {"kernel.running": f"WARNING the running {RELEASE} is not the build that its package {PKGVER} installed"},
         f"WARNING     Kernel: restart the uConsole to start the installed kernel {RELEASE} (package {PKGVER}). "
         f"It is the build {BUILD}; {earlier} is running now.", exit_code=0)
    other_compiler = VERSION_LINE.replace("(Debian 16.2.0-8) 16.2.0", "(Debian 16.2.0-9) 16.2.0")
    case("a kernel of the same build number from another compiler is another build",
         set_file("/proc/version", other_compiler + "\n"),
         {"kernel.running": f"WARNING the running {RELEASE} is not the build that its package {PKGVER} installed"},
         f"WARNING     Kernel: restart the uConsole to start the installed kernel {RELEASE} (package {PKGVER}). "
         f"It is the build {VERSION_LINE}; {other_compiler} is running now.", exit_code=0)

    def set_kernel_image(data):
        return all_of(set_file(f"/boot/vmlinuz-{RELEASE}", data), set_file("/boot/firmware/kernel8.img", data))

    def not_compared(why):
        return ({"kernel.running": f"NOT CHECKED running {RELEASE}; not compared with the build of its package "
                                   f"{PKGVER}"},
                f"NOT CHECKED Kernel: whether the running kernel {RELEASE} is the build that its package {PKGVER} "
                f"installed was not checked: {why}.")

    lines, summary = not_compared(f"/boot/vmlinuz-{RELEASE} cannot be unpacked as a gzip file")
    case("the kernel image is not a gzip file", set_kernel_image(b"kernel image " * 100), lines, summary,
         exit_code=0)
    case("the kernel image is a gzip file cut short", set_kernel_image(kernel_image(VERSION_LINE)[:200]), lines,
         summary, exit_code=0)
    case("the kernel image is a gzip file with broken data",
         set_kernel_image(kernel_image(VERSION_LINE)[:40] + b"\xff" * 60 + kernel_image(VERSION_LINE)[100:]), lines,
         summary, exit_code=0)
    lines, summary = not_compared(f"/boot/vmlinuz-{RELEASE} holds no version line of {RELEASE}")
    case("the kernel image holds the version line of another release",
         set_kernel_image(kernel_image(VERSION_LINE.replace(RELEASE, "6.12.99-uconsole-rpi-v8"))), lines, summary,
         exit_code=0)
    lines, summary = not_compared("/proc/version cannot be read")
    case("/proc/version cannot be read", drop_file("/proc/version"), lines, summary, exit_code=0)
    lines, summary = not_compared(f"/boot/vmlinuz-{RELEASE} cannot be read")
    lines["kernel.boot-files"] = "PROBLEM 1 of 8 boot files differ from the kernel package"
    case("the kernel image is missing", drop_file(f"/boot/vmlinuz-{RELEASE}"), lines, summary, exit_code=1)

    def new_kernel(system):
        new, newver = "6.12.124-uconsole-rpi-v8", "6.12.124-1"
        system.commands["dpkg-query -W -f ${Depends} linux-image-uconsole-rpi-v8"] = ok(
            f"linux-image-{new} (= {newver})")
        system.commands[f"{PKG_FMT} linux-image-*"] = ok(
            f"linux-image-{RELEASE}\t{PKGVER}\tii \nlinux-image-{new}\t{newver}\tii \n"
            f"linux-image-uconsole-rpi-v8\t{newver}\tii \n")
        system.commands["dkms status"] = ok(
            f"brcmfmac-nexmon/6.12.5, {RELEASE}, aarch64: installed (Original modules exist)\n"
            f"brcmfmac-nexmon/6.12.5, {new}, aarch64: installed (Original modules exist)\n")
        for path in list(system.files):
            if RELEASE in path:
                system.files[path.replace(RELEASE, new)] = system.files[path]

    case("a new kernel is installed but not started yet", new_kernel,
         {"kernel.installed": "WARNING 6.12.124-uconsole-rpi-v8 (6.12.124-1) is installed, "
                              f"{RELEASE} is running",
          "kernel.boot-files": "OK kernel8.img, initramfs8 and 6 device tree files match the kernel "
                               "6.12.124-uconsole-rpi-v8",
          "wifi.dkms": f"OK brcmfmac-nexmon built for 6.12.124-uconsole-rpi-v8, {RELEASE}"},
         f"WARNING     Kernel: restart the uConsole to start the new kernel 6.12.124-uconsole-rpi-v8 (6.12.124-1); "
         f"{RELEASE} is running now.", exit_code=0)
    case("a newer kernel is available",
         set_cmd("apt-cache policy linux-image-uconsole-rpi-v8",
                 policy(("linux-image-uconsole-rpi-v8", PKGVER, "6.12.123-4"))),
         {"kernel.installed": "WARNING version 6.12.123-4 of linux-image-uconsole-rpi-v8 is available"},
         "WARNING     Kernel: a newer uConsole kernel (package version 6.12.123-4) is available. Install it: "
         "sudo apt full-upgrade, then restart.", exit_code=0)
    case("a newer uconsole-check is available",
         set_cmd(UCONSOLE_POLICY,
                 policy(("pinctrl", "20261215-1", "20261215-1"), ("uconsole-audio", "1.0", "1.0"),
                        ("uconsole-check", "1.1", "1.2"), ("uconsole-defaults", "1.0", "1.0"),
                        ("gaborgsomogyi-uconsole-archive-keyring", "2026.12.21", "2026.12.21"))),
         {"packages.uconsole": "WARNING updates available: uconsole-check (1.1 -> 1.2)"},
         "WARNING     Software: newer versions of uConsole packages are available (uconsole-check). Install them: "
         "sudo apt full-upgrade", exit_code=0)
    case("Kali's own kernel is installed too",
         set_cmd(f"{PKG_FMT} linux-image-*", f"linux-image-6.12.34+rpt-rpi-v8\t1:6.12.34-1+rpt1\tii \n"
                                             f"linux-image-{RELEASE}\t{PKGVER}\tii \n"
                                             f"linux-image-uconsole-rpi-v8\t{PKGVER}\tii \n"),
         {"kernel.installed": "PROBLEM other kernels installed: linux-image-6.12.34+rpt-rpi-v8"}, exit_code=1)
    case("the boot partition has another kernel image",
         set_file("/boot/firmware/kernel8.img", b"an older kernel"),
         {"kernel.boot-files": "PROBLEM 1 of 8 boot files differ from the kernel package"}, exit_code=1)
    case("the Kali kernel pin is missing", drop_file("/etc/apt/preferences.d/uconsole-kernel"),
         {"kernel.kali-pin": "WARNING /etc/apt/preferences.d/uconsole-kernel is missing"}, exit_code=0)
    case("the screen is not connected", set_file("/sys/class/drm/card1-DSI-1/status", "disconnected\n"),
         {"screen.panel": "PROBLEM card1-DSI-1 is disconnected"}, exit_code=1)
    case("there is no backlight device", all_of(*(drop_file(f"/sys/class/backlight/backlight@0/{f}") for f in
                                                  ("brightness", "max_brightness", "actual_brightness"))),
         {"screen.backlight": "PROBLEM no backlight device"}, exit_code=1)
    case("the backlight is at 0", all_of(set_file("/sys/class/backlight/backlight@0/brightness", "0\n"),
                                        set_file("/sys/class/backlight/backlight@0/actual_brightness", "0\n")),
         {"screen.backlight": "WARNING backlight@0 brightness is 0"}, exit_code=0)
    case("the battery is not detected", drop_file("/sys/class/power_supply/axp20x-battery/uevent"),
         {"power.battery": "PROBLEM no axp20x-battery"}, exit_code=1)
    case("the battery is almost empty",
         set_file("/sys/class/power_supply/axp20x-battery/uevent",
                  BATTERY_UEVENT.replace("CAPACITY=100", "CAPACITY=7").replace("STATUS=Charging", "STATUS=Discharging")),
         {"power.battery": "WARNING battery 7%, discharging, 4.21 V, health Good; charger connected"}, exit_code=0)
    case("a check that breaks is reported, not hidden",
         set_file("/sys/class/power_supply/axp20x-battery/uevent",
                  BATTERY_UEVENT.replace("VOLTAGE_NOW=4210000", "VOLTAGE_NOW=unknown")),
         {"power.battery": "PROBLEM the check itself failed: ValueError: invalid literal for int() with base 10: "
                           "'unknown'"}, exit_code=1)
    case("the keyboard is not detected",
         set_file("/proc/bus/input/devices", INPUT_DEVICES.replace("sysrq kbd leds event0", "sysrq leds event0")),
         {"input.keyboard": "PROBLEM no USB keyboard"}, exit_code=1)

    # The trackpad keyboard's firmware (github.com/ZitaoTech/zmk, branch
    # bbkeyboard_tp, app/src/main.c) scrolls instead of moving the pointer
    # when the light report reads 2, 3, 4 or 7 (bit 0 Num Lock, 1 Caps Lock,
    # 2 Scroll Lock, 3 Compose, 4 Kana); its keymap (github.com/Bill-lulu/uc9900)
    # puts Caps Lock on Select and on Fn+Tab.
    def lit(*leds):
        return all_of(*(set_file(f"/sys/class/leds/input1::{led}/brightness", "1\n") for led in leds))

    caps_advice = "press Select (or Fn+Tab), which is Caps Lock on this keyboard"
    case("Caps Lock makes the trackpad scroll", lit("capslock"),
         {"input.keyboard": "WARNING Caps Lock on: the trackpad scrolls instead of moving the pointer"},
         "WARNING     Keyboard and trackball: the trackpad scrolls instead of moving the pointer, because Caps Lock "
         f"is on and this keyboard's firmware scrolls then. To move the pointer again, {caps_advice}.", exit_code=0)
    case("Num Lock with Caps Lock: Caps Lock makes the trackpad scroll", lit("numlock", "capslock"),
         {"input.keyboard": "WARNING Caps Lock on: the trackpad scrolls instead of moving the pointer"}, exit_code=0)
    case("Scroll Lock makes the trackpad scroll", lit("scrolllock"),
         {"input.keyboard": "WARNING Scroll Lock on: the trackpad scrolls instead of moving the pointer"},
         "WARNING     Keyboard and trackball: the trackpad scrolls instead of moving the pointer, because Scroll "
         "Lock is on and this keyboard's firmware scrolls then. To move the pointer again, switch Scroll Lock off.",
         exit_code=0)
    case("all three lock lights make the trackpad scroll", lit("numlock", "capslock", "scrolllock"),
         {"input.keyboard": "WARNING Caps Lock and Scroll Lock on: the trackpad scrolls instead of moving the "
                            "pointer"},
         "WARNING     Keyboard and trackball: the trackpad scrolls instead of moving the pointer, because Caps Lock "
         f"and Scroll Lock are on and this keyboard's firmware scrolls then. To move the pointer again, "
         f"{caps_advice}, and switch Scroll Lock off.", exit_code=0)
    case("Caps Lock with Scroll Lock: the trackpad moves the pointer", lit("capslock", "scrolllock"), {}, exit_code=0)
    case("Num Lock alone: the trackpad moves the pointer", lit("numlock"), {}, exit_code=0)
    case("Caps Lock with Compose: the trackpad moves the pointer", lit("capslock", "compose"), {}, exit_code=0)
    case("Caps Lock on another keyboard: no warning, and its pointer is a trackball",
         all_of(set_file("/proc/bus/input/devices", INPUT_DEVICES.replace("bb9900", "Test")), lit("capslock")),
         {"input.keyboard": "OK keyboard: ZMK Project Test Keyboard; trackball: ZMK Project Test Mouse"}, exit_code=0)
    case("the sound service is not running",
         set_cmd("systemctl show uconsole-audio.service -p ActiveState -p SubState -p NRestarts -p LoadState",
                 "ActiveState=inactive\nSubState=dead\nNRestarts=0\nLoadState=loaded\n"),
         {"audio.service": "PROBLEM uconsole-audio.service is inactive (dead)"},
         "PROBLEM     Speaker and headphones: switching between them does not work, its service is not running.",
         exit_code=1)
    case("the amplifier does not follow the jack",
         set_cmd("pinctrl get 10,11", "10: ip    pn | lo // GPIO10 = input\n11: op -- pd | lo // GPIO11 = output\n"),
         {"audio.lines": "PROBLEM GPIO 11 is lo while GPIO 10 is lo"}, exit_code=1)
    case("headphones plugged in, speaker off",
         set_cmd("pinctrl get 10,11", "10: ip    pn | hi // GPIO10 = input\n11: op -- pd | lo // GPIO11 = output\n"),
         {"audio.lines": "OK headphones plugged in, speaker amplifier off (GPIO 10 hi, GPIO 11 lo)"}, exit_code=0)
    case("SPI0 took the sound and backlight lines",
         set_cmd("pinctrl get 4-15,24", PINCTRL_ALL.replace(" 9: op -- pd | hi // GPIO9 = output",
                                                            " 9: a0    pd | lo // GPIO9 = SPI0_MISO")),
         {"gpio.lines": "PROBLEM GPIO 9 (backlight power) is a0, expected op; GPIO 9 (backlight power) is low; "
                        "SPI0 has GPIO 9"}, exit_code=1)
    case("an unpackaged pinctrl in /usr/local/bin", set_file("/usr/local/bin/pinctrl", "#!/bin/sh\n"),
         {"tools.pinctrl": "WARNING services run pinctrl from /usr/local/bin/pinctrl"},
         "WARNING     GPIO lines: an old pinctrl in /usr/local/bin runs instead of the packaged one and gets no "
         "updates. Remove it: sudo rm /usr/local/bin/pinctrl", exit_code=0)
    case("the Wi-Fi firmware crashed",
         set_cmd("journalctl -k -b --no-pager -o short-monotonic", KERNEL_LOG
                 + "[   18.388397] kali-raspberrypi kernel: ieee80211 phy0: brcmf_fw_crashed: Firmware has halted or crashed\n"
                 + "[   28.396230] kali-raspberrypi kernel: ieee80211 phy0: brcmf_fw_crashed: Firmware has halted or crashed\n"),
         {"wifi.device": "WARNING 2 firmware crashes since the start"},
         "WARNING     Wi-Fi: the Wi-Fi chip's firmware crashed 2 times since the last start; Wi-Fi dropped out each "
         "time until the driver restarted it.", exit_code=0)
    # Kali's nexmon firmware halts when monitor mode comes up while wlan0 is
    # connected: a crash at most 30 s after a monitor interface was added
    # counts as such.
    added = '[  600.000000] kali-raspberrypi kernel: brcmfmac: brcmf_mon_add_vif: Adding vif "wlan0mon"\n'
    halted = "kali-raspberrypi kernel: ieee80211 phy1: brcmf_fw_crashed: Firmware has halted or crashed\n"
    # After a crash the driver loads the firmware again, as at the start.
    loaded = ("kali-raspberrypi kernel: brcmfmac: brcmf_c_preinit_dcmds: Firmware: BCM4345/6 wl0: Jan 12 2025 "
              "20:03:13 version 7.45.206 (nexmon.org: 2.2.2-552-gb8c6-2) FWID 01-88ee44ea\n")
    case("the Wi-Fi firmware crashed once, when monitor mode came up",
         set_cmd("journalctl -k -b --no-pager -o short-monotonic",
                 KERNEL_LOG + added + f"[  604.075517] {halted}" + f"[  605.000000] {loaded}"),
         {"wifi.device": "WARNING 1 firmware crash since the start, 1 right after a monitor interface was added"},
         "WARNING     Wi-Fi: the Wi-Fi chip's firmware crashed once since the last start; Wi-Fi dropped out until "
         "the driver restarted it. It came right after a monitor interface was added: Kali's nexmon firmware halts "
         "when monitor mode comes up while wlan0 is connected. Disconnect it first: nmcli device disconnect wlan0",
         exit_code=0)
    case("Wi-Fi firmware crashes, some when monitor mode came up",
         set_cmd("journalctl -k -b --no-pager -o short-monotonic",
                 KERNEL_LOG + f"[   18.388397] {halted}" + f"[   19.000000] {loaded}" + added
                 + f"[  604.075517] {halted}" + f"[  605.000000] {loaded}" + f"[  645.500000] {halted}"
                 + f"[  646.500000] {loaded}" + added.replace("600.000000", "700.000000") + f"[  701.000000] {halted}"
                 + f"[  702.000000] {loaded}"),
         {"wifi.device": "WARNING 4 firmware crashes since the start, 2 right after a monitor interface was added"},
         "WARNING     Wi-Fi: the Wi-Fi chip's firmware crashed 4 times since the last start; Wi-Fi dropped out each "
         "time until the driver restarted it. 2 of them came right after a monitor interface was added: Kali's nexmon "
         "firmware halts when monitor mode comes up while wlan0 is connected. Disconnect it first: nmcli device "
         "disconnect wlan0", exit_code=0)
    # Kali's nexmon driver keeps a deleted monitor interface until it loads
    # the firmware again, and refuses another one.
    case("monitor mode was used since the driver loaded",
         set_cmd("journalctl -k -b --no-pager -o short-monotonic", KERNEL_LOG + added),
         {"wifi.monitor": "WARNING monitor mode was used since the Wi-Fi driver loaded"},
         "WARNING     Wi-Fi: monitor mode on the uConsole's own Wi-Fi works again only after a restart: Kali's nexmon "
         "driver keeps a deleted monitor interface and refuses a new one. Restart the uConsole to use it.",
         exit_code=0)
    case("monitor mode used, then the firmware loaded again",
         set_cmd("journalctl -k -b --no-pager -o short-monotonic", KERNEL_LOG + added + f"[  700.000000] {loaded}"),
         {}, exit_code=0)

    def monitor_running(system):
        system.links["/sys/class/net/wlan0mon/phy80211"] = "../../ieee80211/phy0"
        system.files["/sys/class/net/wlan0mon/type"] = "803\n"

    case("monitor mode is on now",
         all_of(set_cmd("journalctl -k -b --no-pager -o short-monotonic", KERNEL_LOG + added), monitor_running),
         {}, exit_code=0)
    case("monitor mode is on now on the USB adapter",
         all_of(usb_adapter(), lambda system: system.links.update({"/sys/class/net/uccmon1/phy80211": "../../ieee80211/phy2"}),
                set_file("/sys/class/net/uccmon1/type", "803\n")),
         {"wifi.adapters": "OK wlan1 (USB 0e8d:7612, mt76x2u), monitor mode, left to you"}, exit_code=0)
    case("a USB Wi-Fi adapter that NetworkManager leaves alone", usb_adapter(),
         {"wifi.adapters": "OK wlan1 (USB 0e8d:7612, mt76x2u), monitor mode, left to you"}, exit_code=0)
    case("a USB Wi-Fi adapter that NetworkManager holds", usb_adapter("disconnected"),
         {"wifi.adapters": "WARNING NetworkManager holds wlan1"},
         "WARNING     Wi-Fi: NetworkManager still uses the USB Wi-Fi adapter wlan1, so it is not free for monitor "
         "mode and packet injection. Plug it in again.", exit_code=0)
    case("a USB Wi-Fi adapter that NetworkManager holds, without uconsole-defaults' rule",
         all_of(usb_adapter("disconnected"), drop_file("/usr/lib/udev/rules.d/85-uconsole-usb-wifi.rules")),
         {"wifi.adapters": "OK wlan1 (USB 0e8d:7612, mt76x2u), monitor mode, NetworkManager: disconnected"},
         exit_code=0)
    case("a USB Wi-Fi adapter without monitor mode",
         all_of(usb_adapter(), set_cmd("iw phy phy2 info", IW_PHY2.replace("\t\t * monitor\n", ""))),
         {"wifi.adapters": "OK wlan1 (USB 0e8d:7612, mt76x2u), no monitor mode, left to you"}, exit_code=0)
    case("Wi-Fi is not connected",
         all_of(set_cmd("nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device",
                        "wlan0:wifi:disconnected:\neth0:ethernet:unavailable:\n"),
                set_cmd("nmcli -t -f TYPE,CONNECTION device", "wifi:\nethernet:\n")),
         {"wifi.device": "WARNING wlan0 is disconnected"}, exit_code=0)
    case("no monitor mode", set_cmd("iw phy phy0 info", IW_PHY0.replace("\t\t * monitor\n", "")),
         {"wifi.monitor": "PROBLEM no monitor mode"}, exit_code=1)
    case("the nexmon driver is not built for the kernel",
         set_cmd("dkms status", f"brcmfmac-nexmon/6.12.5, {RELEASE}, aarch64: built\n"),
         {"wifi.dkms": f"PROBLEM not built: brcmfmac-nexmon for {RELEASE}"}, exit_code=1)
    # The nexmon driver's package, in each state that apt 3.3.6 was seen to
    # report with the uConsole repository's 6.12.5+uconsole1 and Kali's own.
    case("Kali has a newer nexmon driver package, which apt's preference refuses",
         set_cmd(NEXMON_POLICY, nexmon_policy(
             "6.12.5+uconsole1", "6.12.5+uconsole1", ("6.12.6", -1, FROM_KALI),
             ("6.12.5+uconsole1", 500, FROM_UCONSOLE + INSTALLED), ("6.12.5", -1, FROM_KALI))),
         {"wifi.driver-package": "WARNING Kali has 6.12.6, the uConsole repository 6.12.5+uconsole1"},
         "WARNING     Wi-Fi: Kali has a newer nexmon driver package (6.12.6) than the uConsole repository "
         "(6.12.5+uconsole1). The uConsole keeps the repository's, which is built for its kernel, until the "
         "repository follows. Nothing to do here.", exit_code=0)
    case("Kali has a newer nexmon driver package, and nothing keeps it away",
         set_cmd(NEXMON_POLICY, nexmon_policy(
             "6.12.5+uconsole1", "6.12.6", ("6.12.6", 500, FROM_KALI),
             ("6.12.5+uconsole1", 500, FROM_UCONSOLE + INSTALLED), ("6.12.5", 500, FROM_KALI))),
         {"wifi.driver-package": "WARNING apt would install 6.12.6, not the uConsole repository's 6.12.5+uconsole1"},
         "WARNING     Wi-Fi: at the next upgrade apt would install the nexmon driver package 6.12.6 in place of the "
         "uConsole repository's (6.12.5+uconsole1), and it may not build for the uConsole kernel. The apt preference "
         "that keeps Kali's own away, /etc/apt/preferences.d/uconsole-nexmon, is missing or does not apply. Put a "
         "missing one back: sudo apt install --reinstall -o Dpkg::Options::=--force-confmiss uconsole-defaults",
         exit_code=0)
    case("Kali's newer nexmon driver package is installed",
         set_cmd(NEXMON_POLICY, nexmon_policy(
             "6.12.6", "(none)", ("6.12.6", -1, FROM_KALI + INSTALLED), ("6.12.5+uconsole1", 500, FROM_UCONSOLE))),
         {"wifi.driver-package": "WARNING 6.12.6 is installed, not the uConsole repository's 6.12.5+uconsole1"},
         "WARNING     Wi-Fi: the nexmon driver package 6.12.6 is installed, not the uConsole repository's "
         "(6.12.5+uconsole1), which is built for the uConsole kernel. Go back to that one: "
         "sudo apt install brcmfmac-nexmon-dkms=6.12.5+uconsole1", exit_code=0)
    case("the uConsole repository has a newer nexmon driver package than Kali's newer one",
         set_cmd(NEXMON_POLICY, nexmon_policy(
             "6.12.5+uconsole1", "6.12.6+uconsole1", ("6.12.6+uconsole1", 500, FROM_UCONSOLE),
             ("6.12.6", -1, FROM_KALI), ("6.12.5+uconsole1", 100, INSTALLED))),
         {"wifi.driver-package": "OK the uConsole repository has the newest nexmon driver package (6.12.6+uconsole1)"},
         exit_code=0)
    case("Kali has a newer nexmon driver package than the uConsole repository's candidate",
         set_cmd(NEXMON_POLICY, nexmon_policy(
             "6.12.5+uconsole1", "6.12.5+uconsole1", ("6.12.6", -1, FROM_KALI),
             ("6.12.5+uconsole2", 1, FROM_CANDIDATES), ("6.12.5+uconsole1", 500, FROM_UCONSOLE + INSTALLED),
             ("6.12.5", -1, FROM_KALI))),
         {"wifi.driver-package": "WARNING Kali has 6.12.6, the uConsole repository 6.12.5+uconsole2"},
         "WARNING     Wi-Fi: Kali has a newer nexmon driver package (6.12.6) than the uConsole repository "
         "(6.12.5+uconsole2). The uConsole keeps the repository's, which is built for its kernel, until the "
         "repository follows. Nothing to do here.", exit_code=0)
    case("the uConsole repository's candidate is newer than Kali's newer nexmon driver package",
         set_cmd(NEXMON_POLICY, nexmon_policy(
             "6.12.5+uconsole1", "6.12.5+uconsole1", ("6.12.6+uconsole1", 1, FROM_CANDIDATES),
             ("6.12.6", -1, FROM_KALI), ("6.12.5+uconsole1", 500, FROM_UCONSOLE + INSTALLED),
             ("6.12.5", -1, FROM_KALI))),
         {"wifi.driver-package": "OK the uConsole repository has the newest nexmon driver package (6.12.6+uconsole1)"},
         exit_code=0)
    case("Kali's older nexmon driver package is installed, as in Kali's own image",
         set_cmd(NEXMON_POLICY, nexmon_policy(
             "6.12.5", "6.12.5+uconsole1", ("6.12.5+uconsole1", 500, FROM_UCONSOLE),
             ("6.12.5", -1, FROM_KALI + INSTALLED))),
         {}, exit_code=0)
    case("no nexmon driver package is installed",
         set_cmd(NEXMON_POLICY, nexmon_policy(
             "(none)", "6.12.5+uconsole1", ("6.12.5+uconsole1", 500, FROM_UCONSOLE), ("6.12.5", -1, FROM_KALI))),
         {}, exit_code=0)
    case("apt knows the nexmon driver package from Kali alone",
         set_cmd(NEXMON_POLICY, nexmon_policy("6.12.5", "6.12.5", ("6.12.5", 500, FROM_KALI + INSTALLED))),
         {"wifi.driver-package": "OK apt knows no nexmon driver package of the uConsole repository"}, exit_code=0)
    case("apt knows no nexmon driver package", set_cmd(NEXMON_POLICY, ""),
         {"wifi.driver-package": "OK apt knows no nexmon driver package of the uConsole repository"}, exit_code=0)
    case("Bluetooth is switched off", set_cmd("bluetoothctl show", BLUETOOTH_SHOW.replace("Powered: yes", "Powered: no")),
         {"bluetooth.adapter": "WARNING the adapter is off"}, exit_code=0)
    case("the 4G modem is on", set_cmd("lsusb", "Bus 001 Device 004: ID 1e0e:9001 Qualcomm / Option SimTech, Incorporated\n"),
         {"fourg.modem": "OK the modem is switched on: (not yet listed by ModemManager)"}, exit_code=0)
    case("no 4G software", set_cmd(f"{PKG_FMT} uconsole-4g-util-cm4", "", 1),
         {"fourg.modem": "NOT CHECKED uconsole-4g-util-cm4 is not installed"}, exit_code=0)
    case("the start took long",
         set_cmd("systemd-analyze", "Startup finished in 5.101s (kernel) + 36.111s (userspace) = 41.212s \n"),
         {"system.startup": "WARNING the start took 41.2 s"}, exit_code=0)
    case("a service failed", set_cmd("systemctl --failed --no-legend --plain",
                                     "networking.service loaded failed failed Raise network interfaces\n"),
         {"system.failed-units": "PROBLEM failed: networking.service"}, exit_code=1)
    case("an invalid phandle in the kernel log",
         set_cmd("journalctl -k -b --no-pager -o short-monotonic", KERNEL_LOG
                 + "[    6.700000] kali-raspberrypi kernel: spi-bcm2835 fe204000.spi: prop pinctrl-0 index 1 invalid phandle\n"),
         {"system.kernel-log": "PROBLEM 1 x A device has broken pin settings in the device tree and gets no driver"},
         exit_code=1)
    case("an unknown kernel error",
         set_cmd("journalctl -k -b -p err --no-pager -o short-monotonic", KERNEL_ERRORS
                 + "[   12.000000] kali-raspberrypi kernel: usb 1-1.2: device descriptor read/64, error -71\n"),
         {"system.kernel-log": "WARNING 1 x The kernel logged 1 errors that uconsole-check does not know"},
         exit_code=0)
    case("under-voltage", set_cmd("vcgencmd get_throttled", "throttled=0x50005\n"),
         {"power.supply": "PROBLEM under-voltage (0x50005)"}, exit_code=1)
    case("the previous run did not shut down cleanly",
         set_cmd("journalctl -b -1 -n 40 --no-pager -o short-monotonic",
                 "[  100.000000] kali-raspberrypi kernel: usb 1-1: new device\n"),
         {"system.last-shutdown": "WARNING the previous run did not shut down cleanly"}, exit_code=0)
    case("the user's own xfwm4 setting is auto",
         set_file(f"/home/kali/.config/{XFCONF}/xfwm4.xml",
                  xfconf_file("xfwm4", {"/general/vblank_mode": ("string", "auto")})),
         {"desktop.vsync": "WARNING kali uses auto"},
         "WARNING     Window manager: for kali it is set to a mode that fails with the current graphics library, so "
         "after login windows may have no title bars. Fix it as that user, in a terminal on the desktop, without "
         "sudo: xfconf-query -c xfwm4 -p /general/vblank_mode -s xpresent", exit_code=0)
    case("the user's own xfwm4 setting is xpresent", set_file(
         f"/home/kali/.config/{XFCONF}/xfwm4.xml", xfconf_file("xfwm4", {"/general/vblank_mode": ("string", "xpresent")})),
         {}, exit_code=0)
    case("Kali's default sets another vsync method: the uConsole's comes first",
         set_file(f"/etc/xdg/{XFCONF}/xfwm4.xml", KALI_XFCONF["xfwm4.xml"].replace(
             '    <property name="button_layout"', '    <property name="vblank_mode" type="string" value="glx"/>\n'
             '    <property name="button_layout"')), {}, exit_code=0)
    case("uconsole-defaults' vsync file is missing", drop_file(f"/etc/uconsole/xdg/{XFCONF}/xfwm4.xml"),
         {"desktop.vsync": "WARNING system default auto"},
         "WARNING     Window manager: its default mode fails with the current graphics library, so after login "
         "windows may have no title bars. Restore the uConsole's desktop defaults: sudo apt install --reinstall -o "
         "Dpkg::Options::=--force-confmiss uconsole-defaults.", exit_code=0)
    case("uconsole-defaults' vsync file names another method",
         set_file(f"/etc/uconsole/xdg/{XFCONF}/xfwm4.xml", xfconf_file("xfwm4", {"/general/vblank_mode": ("string", "glx")})),
         {"desktop.vsync": "WARNING system default glx"},
         "WARNING     Window manager: its default mode fails with the current graphics library, so after login "
         f"windows may have no title bars. /etc/uconsole/xdg/{XFCONF}/xfwm4.xml sets glx; set xpresent there.",
         exit_code=0)

    # Whether the screen goes dark: xfce4-screensaver 4.20 starts after 5
    # minutes by itself, and xfce4-power-manager 4.20 puts the screen to
    # sleep after 10 minutes on the charger and 5 on battery, switches it
    # off after 15 and 10, and dims it after 300 seconds on battery.
    kali_blanking = ("the screen saver starts after 5 min, the screen goes dark after 10 min on the charger, "
                     "the screen goes dark after 5 min on battery, the screen dims after 300 s on battery")

    def without_defaults(system):
        for name in KALI_XFCONF:
            del system.files[f"/etc/uconsole/xdg/{XFCONF}/{name}"]
        del system.files["/etc/X11/Xsession.d/45uconsole-defaults"]

    case("uconsole-defaults is not installed",
         all_of(without_defaults,
                set_cmd(UCONSOLE_QUERY, "gaborgsomogyi-uconsole-archive-keyring\t2026.12.21\tii \n"
                                        f"linux-headers-uconsole-rpi-v8\t{PKGVER}\tii \n"
                                        f"linux-image-uconsole-rpi-v8\t{PKGVER}\tii \npinctrl\t20261215-1\tii \n"
                                        "uconsole-audio\t1.0\tii \nuconsole-check\t1.0\tii \n", 1)),
         {"packages.uconsole": "PROBLEM not installed: uconsole-defaults",
          "screen.blanking": f"WARNING {kali_blanking}",
          "desktop.vsync": "WARNING system default auto",
          "desktop.defaults": "NOT CHECKED uconsole-defaults is not installed"},
         f"WARNING     Screen: when the uConsole is left alone, {kali_blanking}. Install the uConsole's desktop "
         "defaults: sudo apt install uconsole-defaults.", exit_code=1)
    case("Kali's default turns the screen saver on: the uConsole's comes first",
         set_file(f"/etc/xdg/{XFCONF}/xfce4-screensaver.xml",
                  xfconf_file("xfce4-screensaver", {"/saver/idle-activation/enabled": ("bool", "true"),
                                                    "/saver/idle-activation/delay": ("int", "2")})), {}, exit_code=0)
    case("uconsole-defaults' power settings were changed",
         set_file(f"/etc/uconsole/xdg/{XFCONF}/xfce4-power-manager.xml",
                  xfconf_file("xfce4-power-manager", {"/xfce4-power-manager/dpms-enabled": ("bool", "true"),
                                                      "/xfce4-power-manager/brightness-on-battery": ("uint", "9")})),
         {"screen.blanking": "WARNING the screen goes dark after 10 min on the charger, the screen goes dark after "
                             "5 min on battery"},
         "WARNING     Screen: when the uConsole is left alone, the screen goes dark after 10 min on the charger, the "
         "screen goes dark after 5 min on battery. The uConsole's desktop defaults in /etc/uconsole/xdg do not say so "
         "any more; the details show which file sets what.", exit_code=0)
    case("the user turned the screen saver and dimming back on",
         all_of(set_file(f"/home/kali/.config/{XFCONF}/xfce4-screensaver.xml",
                         xfconf_file("xfce4-screensaver", {"/saver/idle-activation/enabled": ("bool", "true"),
                                                           "/saver/idle-activation/delay": ("int", "10")})),
                set_file(f"/home/kali/.config/{XFCONF}/xfce4-power-manager.xml",
                         xfconf_file("xfce4-power-manager",
                                     {"/xfce4-power-manager/brightness-on-ac": ("uint", "120")}))),
         {"screen.blanking": "OK the screen saver does not start by itself, and the screen does not go dark or dim; "
                             "kali's own settings: the screen saver starts after 10 min, the screen dims after 120 s "
                             "on the charger"}, exit_code=0)
    case("the user switched the screen saver off but left idle activation on",
         set_file(f"/home/kali/.config/{XFCONF}/xfce4-screensaver.xml",
                  xfconf_file("xfce4-screensaver", {"/saver/enabled": ("bool", "false"),
                                                    "/saver/idle-activation/enabled": ("bool", "true")})),
         {}, exit_code=0)
    case("the desktop started before uconsole-defaults was installed",
         set_file("/proc/1500/environ", "HOME=/home/kali\0XDG_CONFIG_DIRS=/etc/xdg\0"),
         {"desktop.defaults": "WARNING the desktop of kali started without the uConsole's defaults"},
         "WARNING     Desktop: the uConsole's desktop defaults (no screen saver, a screen that stays on, XPresent "
         "for the window manager) apply from the next login of kali. Log out and in again.", exit_code=0)
    case("the desktop's settings service has no XDG_CONFIG_DIRS",
         set_file("/proc/1500/environ", "HOME=/home/kali\0"),
         {"desktop.defaults": "WARNING the desktop of kali started without the uConsole's defaults"}, exit_code=0)
    # xfconfd quits after five minutes without use; the session's own
    # environment says what D-Bus starts it with.
    case("xfconfd quit after five minutes without use", set_cmd("pgrep -u 1000 -x xfconfd", "", 1), {}, exit_code=0)
    case("xfconfd quit, and the session started before uconsole-defaults was installed",
         all_of(set_cmd("pgrep -u 1000 -x xfconfd", "", 1),
                set_file("/proc/1183/environ", "HOME=/home/kali\0XDG_CONFIG_DIRS=/etc/xdg\0")),
         {"desktop.defaults": "WARNING the desktop of kali started without the uConsole's defaults"}, exit_code=0)
    case("neither xfconfd nor the session runs",
         all_of(set_cmd("pgrep -u 1000 -x xfconfd", "", 1), set_cmd("pgrep -u 1000 -x xfce4-session", "", 1)),
         {"desktop.defaults": "NOT CHECKED neither xfconfd nor xfce4-session runs"}, exit_code=0)
    case("the window manager is not running", set_cmd("pgrep -u 1000 -x xfwm4", "", 1),
         {"desktop.running": "PROBLEM xfwm4 is not running for kali"},
         "PROBLEM     Window manager: it is not running in the desktop of kali, so windows have no title bars. "
         "Start it from a terminal there: xfwm4 &", exit_code=1)
    case("Mesa offers texture_from_pixmap",
         set_cmd("glxinfo", GLXINFO.replace("GLX_ARB_create_context, GLX_MESA_copy_sub_buffer",
                                            "GLX_ARB_create_context, GLX_EXT_texture_from_pixmap")),
         {"desktop.glx": "OK Mesa offers GLX_EXT_texture_from_pixmap"}, exit_code=0)
    case("nobody is logged in", set_cmd("loginctl list-sessions --no-legend", ""),
         {"desktop.running": "NOT CHECKED no desktop session", "desktop.glx": "NOT CHECKED no desktop session",
          "desktop.defaults": "NOT CHECKED no desktop session"}, exit_code=0)
    case("a uConsole package is missing",
         set_cmd(UCONSOLE_QUERY, f"linux-headers-uconsole-rpi-v8\t{PKGVER}\tii \n"
                                 f"linux-image-uconsole-rpi-v8\t{PKGVER}\tii \npinctrl\t20261215-1\tii \n"
                                 "uconsole-check\t1.0\tii \nuconsole-defaults\t1.0\tii \n", 1),
         {"packages.uconsole": "PROBLEM not installed: uconsole-audio"},
         "PROBLEM     Software: these uConsole packages are not installed: uconsole-audio. Install them: "
         "sudo apt install uconsole-audio", exit_code=1)
    case("half-installed packages", set_cmd("dpkg --audit", "The following packages are only half configured\n"),
         {"packages.uconsole": "PROBLEM dpkg reports half-installed packages"}, exit_code=1)
    case("the repository key expires soon",
         set_cmd("gpg --homedir * --show-keys --with-colons *",
                 GPG_KEY.replace("1892502639", "1799000000").replace("1892502641", "1799000002")),
         {"packages.repository": "WARNING the repository key expires on 2027-01-03"}, exit_code=0)
    case("the repository key has expired",
         set_cmd("gpg --homedir * --show-keys --with-colons *",
                 GPG_KEY.replace("1892502639", "1797000000").replace("1892502641", "1797000002")),
         {"packages.repository": "PROBLEM the repository key expired on 2026-12-11"}, exit_code=1)
    case("ifupdown sets up eth0", set_file("/etc/network/interfaces.d/eth0",
                                           "auto eth0\n    allow-hotplug eth0\n    iface eth0 inet dhcp\n"),
         {"network.ifupdown": "WARNING ifupdown sets up eth0"},
         "WARNING     Start: each start waits up to 30 seconds for an Ethernet cable, because ifupdown sets up eth0. "
         "Remove those lines (/etc/network/interfaces.d/eth0).", exit_code=0)
    case("the boot partition is almost full",
         set_cmd("df -B1 --output=target,size,avail / /boot/firmware",
                 "Mounted on       1B-blocks       Avail\n/              62483226624 43969626112\n"
                 "/boot/firmware   263240192    41943040\n"),
         {"system.disk": "WARNING the boot partition has only 40.0 MiB free"}, exit_code=0)
    case("the time zone has no name, as the Time and Date window leaves it",
         all_of(set_cmd("timedatectl show -p Timezone -p NTP -p NTPSynchronized",
                        "Timezone=\nNTP=yes\nNTPSynchronized=yes\n"), set_file("/etc/timezone", "Europe/Budapest\n")),
         {"system.clock": "WARNING the time zone has no name"},
         "WARNING     Clock: /etc/localtime is a copy of a time zone file instead of a link to one, as the Time and Date "
         "window leaves it, so systemd cannot name the time zone. Set it again: sudo timedatectl set-timezone "
         "Europe/Budapest", exit_code=0)
    case("the clock is not synchronised", set_cmd("timedatectl show -p Timezone -p NTP -p NTPSynchronized",
                                                  "Timezone=Europe/Budapest\nNTP=yes\nNTPSynchronized=no\n"),
         {"system.clock": "WARNING NTPSynchronized=no"}, exit_code=0)

    # The encryption of the system with uconsole-encrypt: set up for the
    # next start, then done. What the next start can do with the initramfs
    # is uconsole-encrypt's own check (its tests cover it); uconsole-check
    # reports what it says.
    def next_start(level, summary, rc=0):
        def change(system):
            system.files["/usr/sbin/uconsole-encrypt"] = "#!/usr/bin/python3\n"
            system.commands["uconsole-encrypt --check-initramfs"] = ok(f"{level}: {summary}\n  details\n", rc)
        return change

    pending = all_of(set_file("/etc/uconsole-encrypt/request", ENCRYPT_REQUEST),
                     set_file("/boot/firmware/cmdline.txt", CMDLINE_ENCRYPTED),
                     next_start("ok", "the next start encrypts the system"))

    def encrypted(*more):
        return all_of(set_cmd(FINDMNT, f'SOURCE="/dev/mapper/root_crypt" FSTYPE="ext4" UUID="{FS_UUID}"\n'),
                      set_cmd("cryptsetup status root_crypt", CRYPT_STATUS),
                      set_cmd("cryptsetup luksDump /dev/mmcblk0p2", LUKS_DUMP),
                      set_file("/boot/firmware/cmdline.txt", CMDLINE_ENCRYPTED),
                      next_start("ok", "the next start unlocks the system"), *more)

    # On an encrypted system, and at a start that uconsole-encrypt's script
    # had work at, the kernel's part of the start waits for a person, and
    # the start is judged by the part after it.
    prompted_start = "OK the last start took 12.9 s; 8.0 s after the unlock prompt"

    def prompted_case(name, change, expected, *more, **options):
        case(name, change, dict({"system.startup": prompted_start}, **expected), *more, **options)

    case("uconsole-encrypt --start set up the encryption for the next start", pending,
         {"system.encryption": "WARNING the system is encrypted at the next start"},
         "WARNING     Encryption: the system is encrypted at the next start, which reads and writes the whole "
         "partition, about a minute per GB; keep the charger connected. Undo it with: sudo uconsole-encrypt --cancel",
         exit_code=0)
    case("uconsole-encrypt finds that the next start could not encrypt the system",
         all_of(pending, next_start("problem", "the next start cannot encrypt the system: /boot/firmware/initramfs8 "
                                    "lacks the request of uconsole-encrypt --start", 1)),
         {"system.encryption": "PROBLEM the next start cannot encrypt the system"},
         "PROBLEM     Encryption: the next start cannot encrypt the system: /boot/firmware/initramfs8 lacks the request "
         "of uconsole-encrypt --start. Do not restart before that is cleared up. Set it up again: sudo uconsole-encrypt "
         "--cancel, then sudo uconsole-encrypt --start.", exit_code=1)
    prompted_case("a start could not encrypt the system", all_of(pending, set_file(
            "/run/initramfs/uconsole-encrypt.log", "checking the filesystem\n"
            "result: failed: resize2fs failed; nothing encrypted.\n")),
         {"system.encryption": "PROBLEM this start could not encrypt the system"},
         "PROBLEM     Encryption: this start could not encrypt the system: resize2fs failed; nothing encrypted. The next "
         "start tries again; the messages are in /run/initramfs/uconsole-encrypt.log.", exit_code=1)
    prompted_case("a start left without a passphrase",
         all_of(pending, set_file("/run/initramfs/uconsole-encrypt.log", "result: skipped: no passphrase given.\n")),
         {"system.encryption": "WARNING the system is encrypted at the next start"}, exit_code=0)
    prompted_case("the encrypted system", encrypted(),
         {"system.encryption": "OK the system is encrypted (LUKS2, xchacha12,aes-adiantum-plain64)"}, exit_code=0)
    unfinished = ("the setup of the encryption is not finished: uconsole-encrypt's own script opens root_crypt, as "
                  "cryptroot has no entry for it yet")
    without_key = ("the next start asks for the passphrase and not for the security key: /boot/firmware/initramfs8 "
                   "lacks fido2-token")
    encrypted_line = "WARNING the system is encrypted (LUKS2, xchacha12,aes-adiantum-plain64); "
    prompted_case("the encrypted system, opened by uconsole-encrypt's own script",
         encrypted(next_start("warning", unfinished), set_file("/etc/uconsole-encrypt/request", ENCRYPT_REQUEST)),
         {"system.encryption": encrypted_line + "the setup of the encryption is not finished"},
         f"WARNING     Encryption: the system is encrypted, but {unfinished}. uconsole-encrypt.service finishes the "
         "setup at a start, and its log says why it did not: journalctl -b -u uconsole-encrypt.service.",
         exit_code=0)
    prompted_case("the encrypted system, whose next start cannot use its security key",
         encrypted(next_start("warning", without_key)),
         {"system.encryption": encrypted_line + "the next start asks for the passphrase and not for the security key"},
         f"WARNING     Encryption: the system is encrypted, but {without_key}. Rebuild the initramfs: "
         "sudo update-initramfs -u -k all; then run uconsole-check again.", exit_code=0)
    prompted_case("the encrypted system with both, unfinished and without what its security key needs",
         encrypted(next_start("warning", unfinished + "; " + without_key),
                   set_file("/etc/uconsole-encrypt/request", ENCRYPT_REQUEST)),
         {"system.encryption": encrypted_line + "the setup of the encryption is not finished"},
         f"WARNING     Encryption: the system is encrypted, but {unfinished}; {without_key}. uconsole-encrypt.service "
         "finishes the setup at a start, and its log says why it did not: journalctl -b -u "
         "uconsole-encrypt.service.", exit_code=0)
    prompted_case("uconsole-encrypt finds that the next start could not unlock the system",
         encrypted(next_start("problem", "the next start cannot unlock the system: /boot/firmware/initramfs8 lacks "
                              "the panel driver panel-cwu50", 1)),
         {"system.encryption": "PROBLEM the next start cannot unlock the system"},
         "PROBLEM     Encryption: the next start cannot unlock the system: /boot/firmware/initramfs8 lacks the panel "
         "driver panel-cwu50. Do not restart before that is cleared up. Rebuild the initramfs: sudo update-initramfs "
         "-u -k all; then run uconsole-check again.", exit_code=1)
    prompted_case("uconsole-encrypt gives no answer about the initramfs",
         encrypted(next_start("", "", 1)),
         {"system.encryption": "NOT CHECKED uconsole-encrypt could not check the initramfs"}, exit_code=0)
    prompted_case("the encrypted system without uconsole-encrypt",
         encrypted(drop_file("/usr/sbin/uconsole-encrypt")),
         {"system.encryption": "NOT CHECKED uconsole-encrypt is not installed"},
         "NOT CHECKED Encryption: whether the next start can unlock the system was not checked: uconsole-encrypt, "
         "which checks it, is not installed.", exit_code=0)
    prompted_case("the encryption is not finished",
         encrypted(set_cmd("cryptsetup luksDump /dev/mmcblk0p2", LUKS_DUMP + "Requirements:\tonline-reencrypt-v2 \n")),
         {"system.encryption": "PROBLEM the encryption is not finished"},
         "PROBLEM     Encryption: the encryption of the system is not finished; restart the uConsole, with the "
         "charger connected, and it continues.", exit_code=1)

    def not_root(system):
        system.euid = 1000

    case("without root", not_root,
         {"boot.firmware-log": "NOT CHECKED needs root to read the firmware's log",
          "audio.lines": "NOT CHECKED needs root to read the GPIO lines",
          "gpio.lines": "NOT CHECKED needs root to read the GPIO lines"},
         "NOT CHECKED Speaker and headphones: not checked, it needs root. Run: sudo uconsole-check", exit_code=0)
    prompted_case("the encrypted system, without root", all_of(encrypted(), not_root),
         {"boot.firmware-log": "NOT CHECKED needs root to read the firmware's log",
          "audio.lines": "NOT CHECKED needs root to read the GPIO lines",
          "gpio.lines": "NOT CHECKED needs root to read the GPIO lines",
          "system.encryption": "NOT CHECKED needs root to read the encryption's state"},
         "NOT CHECKED Encryption: not checked, it needs root. Run: sudo uconsole-check", exit_code=0)

    # The start time, with the numbers of a uConsole whose 59 GB card was
    # encrypted in place and then started twice.
    def start_took(first_line, blame=None):
        changes = [set_cmd("systemd-analyze", first_line + " \ngraphical.target reached after 8.001s in userspace.\n")]
        if blame:
            changes.append(set_cmd("systemd-analyze blame --no-pager", blame))
        return all_of(*changes)

    case("an encrypted system whose passphrase took 19 seconds to type",
         encrypted(start_took("Startup finished in 23.678s (kernel) + 8.003s (userspace) = 31.682s")),
         {"system.encryption": "OK the system is encrypted (LUKS2, xchacha12,aes-adiantum-plain64)",
          "system.startup": "OK the last start took 31.7 s; 8.0 s after the unlock prompt"}, exit_code=0)
    case("an encrypted system that took long after its unlock prompt",
         encrypted(start_took("Startup finished in 23.678s (kernel) + 36.111s (userspace) = 59.789s")),
         {"system.encryption": "OK the system is encrypted (LUKS2, xchacha12,aes-adiantum-plain64)",
          "system.startup": "WARNING the start took 36.1 s after the unlock prompt"},
         "WARNING     Start: the last start took 36 seconds after the unlock prompt; the slowest step was "
         "dev-mmcblk0p2.device.", exit_code=0)
    encrypting = "Startup finished in 54min 3.350s (kernel) + 43.713s (userspace) = 54min 47.063s"
    finish_first = "37.807s uconsole-encrypt.service\n2.391s phpsessionclean.service\n"
    case("the start that encrypted the system",
         encrypted(start_took(encrypting, finish_first), set_file(
             "/run/initramfs/uconsole-encrypt.log", "encrypting /dev/mmcblk0p2 in sectors of 512 bytes\n"
             "result: encrypted: encrypted, and opened as root_crypt.\n")),
         {"system.encryption": "OK the system is encrypted (LUKS2, xchacha12,aes-adiantum-plain64)",
          "system.startup": "OK the last start finished the encryption of the system and took 3287 s"}, exit_code=0)
    case("the start that finished an encryption a power cut had stopped",
         encrypted(start_took(encrypting, finish_first), set_file(
             "/run/initramfs/uconsole-encrypt.log",
             "result: resumed: the encryption finished; /dev/mmcblk0p2 is open as root_crypt.\n")),
         {"system.encryption": "OK the system is encrypted (LUKS2, xchacha12,aes-adiantum-plain64)",
          "system.startup": "OK the last start finished the encryption of the system and took 3287 s"}, exit_code=0)
    case("the last result line of the start's log tells what the start did",
         encrypted(start_took(encrypting, finish_first), set_file(
             "/run/initramfs/uconsole-encrypt.log",
             "result: failed: cryptsetup could not open /dev/mmcblk0p2 (exit code 2); its message is above.\n"
             "result: encrypted: encrypted, and opened as root_crypt after asking for the passphrase.\n")),
         {"system.encryption": "OK the system is encrypted (LUKS2, xchacha12,aes-adiantum-plain64)",
          "system.startup": "OK the last start finished the encryption of the system and took 3287 s"}, exit_code=0)
    case("a start that waited five minutes for a new passphrase that did not come",
         all_of(pending, start_took("Startup finished in 5min 4.900s (kernel) + 8.020s (userspace) = 5min 12.920s"),
                set_file("/run/initramfs/uconsole-encrypt.log", "result: skipped: no answer in time: the uConsole "
                         "starts without encrypting, and asks again at the next start.\n")),
         {"system.encryption": "WARNING the system is encrypted at the next start",
          "system.startup": "OK the last start took 312.9 s; 8.0 s after the unlock prompt"}, exit_code=0)
    case("a start whose kernel part took long without an unlock prompt",
         start_took("Startup finished in 25.000s (kernel) + 8.020s (userspace) = 33.020s"),
         {"system.startup": "WARNING the start took 33.0 s"},
         "WARNING     Start: the last start took 33 seconds; the slowest step was dev-mmcblk0p2.device.", exit_code=0)
    case("systemd-analyze before the start is finished",
         set_cmd("systemd-analyze", "", rc=1, err="Bootup is not yet finished "
                 "(org.freedesktop.systemd1.Manager.FinishTimestampMonotonic=0).\n"),
         {"system.startup": "NOT CHECKED systemd-analyze gave no start time"},
         "NOT CHECKED Start: the start time was not checked (the start may not be finished yet).", exit_code=0)
    case("systemd-analyze without the part after the kernel's",
         set_cmd("systemd-analyze", "Startup finished in 12.880s (kernel) = 12.880s \n"),
         {"system.startup": "NOT CHECKED systemd-analyze gave no start time"},
         "NOT CHECKED Start: the start time was not checked (the start may not be finished yet).", exit_code=0)

    # --static checks installed files only.
    rc, out, err, _, _ = run(TestSystem(), "--static")
    got = check_lines(out)
    static = {"kernel.installed", "kernel.boot-files", "kernel.hooks", "kernel.kali-pin", "boot.config",
              "screen.rotation", "screen.blanking", "tools.pinctrl", "wifi.dkms", "desktop.vsync", "packages.uconsole",
              "packages.repository", "network.ifupdown", "system.disk"}
    wrong = [f"{cid}: {got.get(cid)!r}" for cid in HEALTHY
             if got.get(cid) != (HEALTHY[cid] if cid in static else "NOT CHECKED not checked with --static")]
    expect("--static runs exactly the static checks", not wrong and rc == 0 and "kernel (not running)" in out,
           "\n  ".join(wrong) + f"\nexit code {rc}\n" + out[:400])
    expect("--static sums up what it leaves out in one line",
           summary_lines(out) == [f"0 problems, 0 warnings, {len(HEALTHY) - len(static)} not checked.",
                                  f"NOT CHECKED The {len(HEALTHY) - len(static)} checks of the running system, "
                                  "which --static leaves out.", "Everything that was checked works."],
           repr(summary_lines(out)))

    # -i is --interactive, which needs a terminal to ask in.
    for option in ("-i", "--interactive"):
        rc, out, err, _, _ = run(TestSystem(), option)
        expect(f"{option} without a terminal", rc == 2 and err == "uconsole-check: --interactive needs a terminal.\n",
               f"exit code {rc}, stderr {err!r}")

    # The tone the interactive mode plays: 2 s of 16-bit mono at 48 kHz.
    import importlib.machinery
    import importlib.util
    loader = importlib.machinery.SourceFileLoader("uconsole_check", PROGRAM)
    spec = importlib.util.spec_from_loader("uconsole_check", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    where = tempfile.mkdtemp()
    try:
        path = os.path.join(where, "tone.wav")
        module.tone_wav(path)
        with wave.open(path) as w:
            params = (w.getnchannels(), w.getsampwidth(), w.getframerate(), w.getnframes())
            frames = w.readframes(w.getnframes())
        peak = max(abs(struct.unpack_from("<h", frames, i)[0]) for i in range(0, len(frames), 2))
        expect("the test tone is 2 s of 16-bit mono at 48 kHz", params == (1, 2, 48000, 96000)
               and 13000 <= peak <= 13107, f"{params}, peak {peak}")
    finally:
        shutil.rmtree(where)
    expect("start times parse", (module.seconds("12.880s"), module.seconds("1min 2.5s"), module.seconds("880ms"))
           == (12.88, 62.5, 0.88), "")

    # The report names the lock lights that are lit: in the details of every
    # check, and for a warning also under the list of what is wrong.
    for name, change, want, times in (
            ("none lit", lambda system: None, "none lit", 1),
            ("Caps Lock lit", lit("capslock"), "Caps Lock lit", 2),
            ("Num Lock and Caps Lock lit", lit("capslock", "numlock"), "Num Lock, Caps Lock lit", 2),
            ("Num Lock lit", lit("numlock"), "Num Lock lit", 1),
            ("no lights in /sys/class/leds",
             lambda system: [system.files.pop(f"/sys/class/leds/input1::{led}/brightness") for led in LOCK_LEDS],
             "not shown in /sys/class/leds", 1)):
        system = TestSystem()
        change(system)
        _, _, _, _, report = run(system)
        got = [line for line in report.splitlines() if line.startswith("    lock lights: ")]
        expect(f"the report's lock lights: {name}", got == [f"    lock lights: {want}"] * times, repr(got))

    # The guided test's questions: a question that starts a step shows that
    # Enter answers y; a question about what you saw or heard has no default
    # and asks again.
    import contextlib
    import io

    class NoMoreAnswers(Exception):
        pass

    def asking(question, *answers):
        """Asks with these answers typed; returns the answer, the prompts
        shown and what else was printed."""
        prompts, left, out = [], list(answers), io.StringIO()

        def fake_input(prompt):
            prompts.append(prompt)
            if not left:
                raise NoMoreAnswers()
            return left.pop(0)
        module.input = fake_input
        try:
            with contextlib.redirect_stdout(out):
                got = question()
        except NoMoreAnswers:
            got = "(asked again after the last answer)"
        except Exception as e:
            got = f"(failed: {type(e).__name__}: {e})"
        finally:
            del module.input
        return got, prompts, out.getvalue()

    guide = module.Guide(None)
    for answer, want in (("", True), ("y", True), ("s", False), ("skip", False)):
        got = asking(lambda: guide.start("Start?"), answer)
        expect(f"a start question answered {answer!r}", got == (want, ["  Start? [y/s, Enter = y] "], ""), repr(got))
    got = asking(lambda: guide.ask("Did you hear the tone?"), "", "x", "n")
    expect("Enter does not answer what you heard",
           got == ("n", ["  Did you hear the tone? [y/n/s] "] * 3, "  Type y, n or s.\n" * 2), repr(got))

    # The lock keys the keyboard step asks to switch off again.
    got = (module.locks_lit((26, ["Caps Lock", "Compose", "Kana"])), module.locks_lit((7, ["Num Lock", "Caps Lock",
           "Scroll Lock"])), module.locks_lit((0, [])), module.locks_lit(None))
    expect("lock keys among the lit lights", got == (["Caps Lock"], ["Num Lock", "Caps Lock", "Scroll Lock"], [], []),
           repr(got))

    # The guided Wi-Fi step, run on test systems: wlan0 with Kali's nexmon
    # firmware, and the USB adapter, tuned to wlan0's access point.
    def module_system(*changes):
        system = TestSystem()
        for change in changes:
            change(system)
        where = tempfile.mkdtemp(prefix="uconsole-check-test-")
        system.build(where)
        return module.System(root=os.path.join(where, "root"), path=os.path.join(where, "bin"), euid=0, now=NOW,
                             test=True), where

    def commands(**outputs):
        def change(system):
            for command, out in outputs.items():
                system.commands[command] = ok(out)
        return change

    # wlan0's connection, as nmcli names it on a uConsole, and the command
    # that brings it up again.
    uuid = "267252a7-ed76-4a36-8f74-7934dac8fbb5"
    connection_up = f"nmcli --wait 45 connection up uuid {uuid} ifname wlan0"
    activated = ("Connection successfully activated (D-Bus active path: "
                 "/org/freedesktop/NetworkManager/ActiveConnection/5)\n")
    not_found = "Error: Connection activation failed: (53) The Wi-Fi network could not be found.\n"
    wlan0_step = commands(**{"nmcli -g GENERAL.CON-UUID device show wlan0": uuid + "\n",
                             "nmcli device disconnect wlan0": "Device 'wlan0' successfully disconnected.\n",
                             "iw phy phy0 interface add uccmon0 type monitor": "",
                             "ip link set uccmon0 up": "", "ip link set uccmon0 down": "", "iw dev uccmon0 del": "",
                             connection_up: activated,
                             "nmcli -t -f DEVICE,STATE device": NM_STATES,
                             "journalctl -k --since * --no-pager":
                                 'Dec 23 13:13:15 kali-raspberrypi kernel: brcmfmac: brcmf_mon_add_vif: Adding vif '
                                 '"uccmon0"\n'})
    captured = set_file("/sys/class/net/uccmon0/statistics/rx_packets", "894\n")

    def entry(command, **fields):
        def change(system):
            system.commands[command] = dict(ok(), **fields)
        return change

    # The connection comes up at the second try: the stand-in counts its runs.
    second_try = entry(connection_up, out=activated, sh=(
        'n=$(cat "$D/tries" 2>/dev/null || echo 0); echo $((n + 1)) >"$D/tries"; '
        f'if [ "$n" -lt 1 ]; then echo {shell_quote(not_found.strip())} >&2; exit 4; fi'))
    for name, changes, want in (
            ("monitor mode with wlan0 disconnected", (wlan0_step, captured),
             ("OK", "monitor mode captured 894 frames in 5 s with wlan0 disconnected; Wi-Fi reconnected", None)),
            ("the connection comes up at the second try", (wlan0_step, captured, second_try),
             ("OK", "monitor mode captured 894 frames in 5 s with wlan0 disconnected; Wi-Fi reconnected at try 2",
              None)),
            ("the connection does not come up", (wlan0_step, captured, entry(connection_up, rc=4, err=not_found)),
             ("PROBLEM", "monitor mode captured 894 frames; Wi-Fi did not reconnect",
              "Wi-Fi: after the monitor mode test the Wi-Fi did not reconnect. Reconnect it from the network menu, "
              f"or with: nmcli connection up uuid {uuid}")),
            ("wlan0 was not connected", (wlan0_step, captured, entry("nmcli -g GENERAL.CON-UUID device show wlan0",
                                                                    out="\n")),
             ("OK", "monitor mode captured 894 frames in 5 s with wlan0 disconnected; Wi-Fi was not connected "
                    "before it", None)),
            ("the firmware crashed", (wlan0_step, captured, commands(**{
                "journalctl -k --since * --no-pager": f"Dec 23 13:12:49 {halted}"})),
             ("PROBLEM", "the Wi-Fi firmware crashed in monitor mode",
              "Wi-Fi: the Wi-Fi chip's firmware crashed in monitor mode, although wlan0 was disconnected.")),
            ("the driver refuses a second monitor interface", (wlan0_step, commands(**{
                "journalctl -k --since * --no-pager":
                    "Dec 23 16:38:35 kali-raspberrypi kernel: brcmfmac: brcmf_vif_add_validate: ... there is already "
                    "a monitor interface, returning EOPNOTSUPP\n"})),
             ("PROBLEM", "the driver refuses monitor mode until a restart",
              "Wi-Fi: Kali's nexmon driver allows monitor mode once per start, and it was used since this start. "
              "Restart the uConsole to test it.")),
            ("no monitor interface", (wlan0_step,),
             ("PROBLEM", "no monitor interface",
              "Wi-Fi: no monitor interface could be set up on the uConsole's Wi-Fi; the details show why.")),
            ("nothing captured", (wlan0_step, set_file("/sys/class/net/uccmon0/statistics/rx_packets", "0\n")),
             ("PROBLEM", "monitor mode captured nothing in 5 s",
              "Wi-Fi: monitor mode captured no traffic in 5 seconds."))):
        s, where = module_system(*changes)
        try:
            got = module.monitor_on_wlan0(s, "phy0")[:3]
            ran = [" ".join(c.argv) for c in s.commands]
        finally:
            shutil.rmtree(where)
        expect(f"guided Wi-Fi step on wlan0: {name}", got == want, repr(got))
        monitor = ["nmcli -g GENERAL.CON-UUID device show wlan0", "nmcli device disconnect wlan0",
                   "iw phy phy0 interface add uccmon0 type monitor", "ip link set uccmon0 up",
                   "ip link set uccmon0 down", "iw dev uccmon0 del"]
        # wlan0 is disconnected before the monitor interface comes up; after
        # it is gone the connection wlan0 had is brought up again, by its
        # UUID, for as many tries as it takes, and three at most. Without
        # a connection before the step there is none to bring up.
        ups = {"monitor mode with wlan0 disconnected": 1, "the connection comes up at the second try": 2,
               "the connection does not come up": 3, "wlan0 was not connected": 0}
        if name in ups:
            state = ["nmcli -t -f DEVICE,STATE device"] if ups[name] in (1, 2) else []
            expect(f"guided Wi-Fi step on wlan0: the commands, in order: {name}",
                   ran[:-1] == monitor + [connection_up] * ups[name] + state
                   and ran[-1].startswith("journalctl -k --since @"), repr(ran))

    adapter_step = commands(**{"ip link set wlan1 down": "", "iw phy phy2 interface add uccmon1 type monitor": "",
                               "ip link set uccmon1 up": "", "iw dev uccmon1 set freq 5240": "",
                               "ip link set uccmon1 down": "", "iw dev uccmon1 del": "",
                               f"aireplay-ng --test -a {AP_MAC} uccmon1": AIREPLAY_WORKING})
    adapter_rx = set_file("/sys/class/net/uccmon1/statistics/rx_packets", "2397\n")
    link = (AP_MAC, "5240")
    for name, changes, link_given, want in (
            ("monitor mode and injection", (usb_adapter(), adapter_step, adapter_rx), link,
             ("OK", "monitor mode captured 2397 frames in 5 s on 5240 MHz; injection works: 29 of 30 probe requests "
                    "answered", None)),
            ("injection without answers", (usb_adapter(), adapter_step, adapter_rx, commands(**{
                f"aireplay-ng --test -a {AP_MAC} uccmon1": AIREPLAY_SILENT})), link,
             ("PROBLEM", "monitor mode captured 2397 frames in 5 s on 5240 MHz; injection does not work: 0 of 30 probe "
                         "requests answered",
              "Wi-Fi: packet injection does not work on wlan1: wlan0's access point answered none of its probe "
              "requests.")),
            ("wlan0 not connected", (usb_adapter(), adapter_step, adapter_rx), None,
             ("OK", "monitor mode captured 2397 frames in 5 s; injection not tested, wlan0 has no access point to "
                    "aim at", None)),
            ("held by NetworkManager", (usb_adapter("disconnected"), adapter_step, adapter_rx), link,
             ("WARNING", "not tested, NetworkManager uses wlan1",
              "Wi-Fi: NetworkManager uses wlan1, so its monitor mode and packet injection were not tested. Plug it in "
              "again, or release it: sudo nmcli device set wlan1 managed no"))):
        s, where = module_system(*changes)
        try:
            result = module.monitor_on_adapter(s, "wlan1", "phy2", link_given)
            got = result[:3]
            ran = [" ".join(c.argv) for c in s.commands]
        finally:
            shutil.rmtree(where)
        expect(f"guided Wi-Fi step on a USB adapter: {name}", got == want, repr(got))
        if name == "monitor mode and injection":
            shown = [line for line in result[3] if "%" in line]
            expect("guided Wi-Fi step on a USB adapter: the details keep the last progress line only",
                   shown == ["  14:50:10  29/30:  96%"], repr(shown))
            # The adapter's own interface goes down, the monitor interface is
            # tuned to wlan0's access point, and is gone at the end.
            expect("guided Wi-Fi step on a USB adapter: the commands, in order", ran == [
                "nmcli -t -f DEVICE,STATE device", "ip link set wlan1 down",
                "iw phy phy2 interface add uccmon1 type monitor", "ip link set uccmon1 up",
                "iw dev uccmon1 set freq 5240", f"aireplay-ng --test -a {AP_MAC} uccmon1",
                "ip link set uccmon1 down", "iw dev uccmon1 del"], repr(ran))

    s, where = module_system(commands(**{"iw dev wlan0 link": IW_LINK}))
    try:
        got = module.wlan0_link(s)
    finally:
        shutil.rmtree(where)
    expect("wlan0's access point", got == (AP_MAC, "5240"), repr(got))
    # The guided 4G step: mmcli -m -K of the uConsole's SIM7600G-H without a
    # SIM card, and of one that is registered.
    mmcli_failed = """modem.generic.manufacturer                      : SIMCOM INCORPORATED
modem.generic.model                             : SIMCOM_SIM7600G-H
modem.generic.revision                          : LE20B04SIM7600G22
modem.generic.state                             : failed
modem.generic.state-failed-reason               : sim-missing
modem.generic.power-state                       : on
modem.generic.signal-quality.value              : 0
modem.generic.signal-quality.recent             : yes
modem.3gpp.registration-state                   : --
"""
    mmcli_registered = mmcli_failed.replace(": failed\n", ": registered\n").replace(": sim-missing\n", ": --\n")
    for name, args, want in (
            ("no SIM card", (5.2, 3.0, mmcli_failed),
             ("WARNING", "the modem appeared after 5 s and switched off again; ModemManager: failed, sim-missing",
              "4G extension: the modem switches on and off, but ModemManager reports it failed: there is no SIM card "
              "in it.")),
            ("registered", (5.2, 3.0, mmcli_registered),
             ("OK", "the modem appeared after 5 s and switched off again; ModemManager: registered", None)),
            ("failed without a reason", (5.2, 3.0, mmcli_failed.replace(": sim-missing\n", ": --\n")),
             ("WARNING", "the modem appeared after 5 s and switched off again; ModemManager: failed, no reason given",
              "4G extension: the modem switches on and off, but ModemManager reports it failed: it gives no reason.")),
            ("no modem", (None, None, ""),
             ("PROBLEM", "the modem did not appear in 60 s",
              "4G extension: the modem did not appear after switching it on.")),
            ("still on", (5.2, None, mmcli_registered),
             ("WARNING", "the modem appeared, but did not switch off",
              "4G extension: the modem works but did not switch off when asked."))):
        got = module.fourg_result(*args)
        expect(f"guided 4G step: {name}", got == want, repr(got))
    # The report is plain text: nmcli's line-erasing code and mmcli's colours
    # are left out of command output.
    for raw in ("\r\x1b[2KDevice 'wlan0' successfully activated.\n", "\x1b[2K\rDevice 'wlan0' successfully activated.\n"):
        got = module.Command(["nmcli", "device", "connect", "wlan0"], 0, raw, "").describe()
        expect(f"terminal codes out of the report: {raw[:6]!r}",
               got == ["$ nmcli device connect wlan0", "  Device 'wlan0' successfully activated."], repr(got))
    got = module.Command(["mmcli", "-m", "0"], 0, "  Status   |             state: \x1b[31mfailed\x1b[0m\n", "").describe()
    expect("colour codes out of the report", got == ["$ mmcli -m 0", "  Status   |             state: failed"], repr(got))

    # What identifies the modem stays out of the report. The guided 4G step
    # reads the modem's state with mmcli -m -K, which also names its IMEI,
    # its device identifier, the SIM card's numbers and the mobile network's
    # sign-in data. Here a stand-in for the guided steps runs that command
    # and returns a step whose details repeat the IMEI; everything else is
    # the program's own run on a terminal.
    imei, device_id, number = "867584031234567", "0123456789abcdef0123456789abcdef01234567", "+36301234567"
    mmcli_k = f"""modem.dbus-path                                 : /org/freedesktop/ModemManager1/Modem/0
modem.generic.device-identifier                 : {device_id}
modem.generic.manufacturer                      : SIMCOM INCORPORATED
modem.generic.model                             : SIMCOM_SIM7600G-H
modem.generic.revision                          : LE20B04SIM7600G22
modem.generic.equipment-identifier              : {imei}
modem.generic.own-numbers.length                : 1
modem.generic.own-numbers.value[1]              : {number}
modem.generic.state                             : registered
modem.3gpp.imei                                 : {imei}
modem.3gpp.eps.initial-bearer.settings.apn      : net
modem.3gpp.eps.initial-bearer.settings.user     : web
modem.3gpp.eps.initial-bearer.settings.password : --
modem.cdma.meid                                 : --
"""

    class Terminal:
        def isatty(self):
            return True

    def guided_steps(s):
        s.run(["mmcli", "-m", "0", "-K"])
        return [module.Result("ask.4g", "4G extension", module.OK, "the modem answered", details=[f"IMEI {imei}"])]

    system = TestSystem()
    system.commands["mmcli -m 0 -K"] = ok(mmcli_k)
    where = tempfile.mkdtemp(prefix="uconsole-check-test-")
    printed = io.StringIO()
    real = module.interactive, sys.stdin
    module.interactive, sys.stdin = guided_steps, Terminal()
    try:
        system.build(where)
        with contextlib.redirect_stdout(printed):
            module.main(["--test-system", where, "--interactive"])
        with open(os.path.join(where, "reports", "latest.txt"), encoding="utf-8") as f:
            report = f.read()
    finally:
        module.interactive, sys.stdin = real
        shutil.rmtree(where)
    printed = printed.getvalue()
    for secret in (imei, device_id, number):
        expect(f"the modem's {secret} is hidden in the output and the report",
               secret not in printed and secret not in report, "found it")
    got = [line.strip() for line in report.splitlines() if line.strip().startswith("modem.")]
    expect("the modem's lines in the report", got == [
        "modem.dbus-path                                 : /org/freedesktop/ModemManager1/Modem/0",
        "modem.generic.device-identifier                 : <hidden>",
        "modem.generic.manufacturer                      : SIMCOM INCORPORATED",
        "modem.generic.model                             : SIMCOM_SIM7600G-H",
        "modem.generic.revision                          : LE20B04SIM7600G22",
        "modem.generic.equipment-identifier              : <hidden>",
        "modem.generic.own-numbers.length                : 1",
        "modem.generic.own-numbers.value[1]              : <hidden>",
        "modem.generic.state                             : registered",
        "modem.3gpp.imei                                 : <hidden>",
        "modem.3gpp.eps.initial-bearer.settings.apn      : <hidden>",
        "modem.3gpp.eps.initial-bearer.settings.user     : <hidden>",
        "modem.3gpp.eps.initial-bearer.settings.password : --",
        "modem.cdma.meid                                 : --"], repr(got))
    # The IMEI is hidden wherever the report repeats it; the short sign-in
    # values, which could be everyday words, only on mmcli's own lines.
    expect("the IMEI is hidden in a step's details", "    IMEI <hidden>" in report.splitlines(), report[-600:])
    expect("the report says what it hides, and hides no part of other words",
           "(Wi-Fi network names, MAC addresses, serial numbers and the modem's identifiers hidden)" in printed,
           printed[-400:])
    got = module.modem_identifiers([module.Command(["mmcli", "-m", "0", "-K"], 0, mmcli_k, ""),
                                    module.Command(["lsusb"], 0, f"modem.3gpp.imei : {imei[::-1]}\n", "")])
    expect("the modem's identifiers come from mmcli's output", got == {imei, device_id, number}, repr(got))

    # The headphone jack step's outcome: the plug shows on GPIO 10, and the
    # speaker's amplifier then goes off.
    for name, args, want in (
            ("plugged in, speaker off", (20.2, 0.6),
             ("OK", "headphones seen after 20.2 s, speaker off 0.6 s later", None)),
            ("nothing plugged in", (None, None),
             ("PROBLEM", "no plug-in seen on GPIO 10 in 30 s",
              "Speaker and headphones: plugging in headphones was not detected.")),
            ("the speaker stays on", (3.0, None),
             ("PROBLEM", "headphones seen after 3.0 s, but the speaker stayed on",
              "Speaker and headphones: with headphones plugged in, the speaker stays on."))):
        got = module.jack_result(*args)
        expect(f"guided headphone jack step: {name}", got == want, repr(got))

    # A skipped step's summary names what was not tested.
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        got = [r.summary for r in (guide.skipped("ask.keyboard", "Keyboard and trackball"),
                                   guide.skipped("ask.jack-in", "Speaker and headphones"),
                                   guide.skipped("ask.monitor.wlan1", "Wi-Fi"),
                                   guide.skipped("ask.4g", "4G extension", "it needs root"))]
    expect("skipped steps' summaries", got == [
        "Keyboard and trackball: the test of the keys was skipped.",
        "Speaker and headphones: the test of the headphone jack was skipped.",
        "Wi-Fi: the test of monitor mode and packet injection on wlan1 was skipped.",
        "4G extension: the test of the 4G modem was not run: it needs root."], repr(got))
    expect("aireplay-ng stopped early",
           module.parse_aireplay("14:50:08  Injection is working!\n\n 6/ 7:  85%\n\n 7/ 8:  87%\n") == (True, 7, 8), "")
    expect("aireplay-ng's answers", (module.parse_aireplay(AIREPLAY_WORKING), module.parse_aireplay(AIREPLAY_SILENT))
           == ((True, 29, 30), (False, 0, 30)), "")

    # The events of the trackball or trackpad step, as Linux sends them
    # (linux/input-event-codes.h: EV_KEY 1, EV_REL 2, REL_X 0, REL_Y 1,
    # REL_HWHEEL 6, REL_WHEEL 8, REL_WHEEL_HI_RES 11, REL_HWHEEL_HI_RES 12,
    # BTN_LEFT 0x110, BTN_RIGHT 0x111); a wheel step comes as a high
    # resolution event and a plain one.
    need = dict.fromkeys(("left", "right", "up", "down", "left button", "right button"), False)
    events = ((2, 11, -120), (2, 8, -1), (2, 12, 120), (2, 6, 1), (1, 0x110, 1), (1, 0x110, 0), (2, 0, -3),
              (2, 1, 2), (1, 0x111, 0))
    scrolls = sum(module.pointer_event(need, *e) for e in events)
    expect("trackball or trackpad events", (scrolls, [k for k, v in need.items() if v])
           == (2, ["left", "down", "left button"]), repr((scrolls, need)))

    # The trackball or trackpad step's outcome.
    keys = ("left", "right", "up", "down", "left button", "right button")
    none, every = dict.fromkeys(keys, False), dict.fromkeys(keys, True)
    moved = dict(every, **{"left button": False, "right button": False})
    for name, args, want in (
            ("everything came", (every, 0, "trackpad", []),
             ("OK", "all four directions and both buttons work", None)),
            ("Caps Lock made the trackpad scroll", (none, 12, "trackpad", ["Caps Lock"]),
             ("PROBLEM", "not seen: left, right, up, down, left button, right button; 12 scroll events came instead",
              "Keyboard and trackball: the trackpad scrolled instead of moving the pointer, because Caps Lock was "
              f"on. To move the pointer, {caps_advice}, then run the test again.")),
            ("the trackball scrolled", (none, 3, "trackball", []),
             ("PROBLEM", "not seen: left, right, up, down, left button, right button; 3 scroll events came instead",
              "Keyboard and trackball: the trackball scrolled instead of moving the pointer.")),
            ("no buttons, with scrolling", (moved, 5, "trackpad", ["Caps Lock"]),
             ("PROBLEM", "not seen: left button, right button",
              "Keyboard and trackball: the trackpad or its buttons did not report: left button, right button.")),
            ("nothing came", (none, 0, "trackball", []),
             ("PROBLEM", "not seen: left, right, up, down, left button, right button",
              "Keyboard and trackball: the trackball or its buttons did not report: left, right, up, down, left "
              "button, right button."))):
        got = module.pointer_result(*args)
        expect(f"trackball or trackpad step: {name}", got == want, repr(got))

    print()
    if FAILURES:
        print(f"{len(FAILURES)} tests failed: " + "; ".join(FAILURES))
        sys.exit(1)
    print("All tests passed.")


if __name__ == "__main__":
    main()
