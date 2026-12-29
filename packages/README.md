# uConsole support packages

Besides its kernel, the uConsole needs a few small programs that Kali
does not have. This folder builds them as Debian packages. The apt
repository ([`../apt`](../apt)) publishes them, and the image build
([`../image`](../image)) installs them.

| Package | What it does | Built from |
|---|---|---|
| `pinctrl` | Shows and switches the GPIO lines of a Raspberry Pi. The uConsole switches its speaker amplifier and the power of its 4G extension through GPIO lines, and ClockworkPi's helper for the 4G extension (`uconsole-4g-cm4`) calls `pinctrl`. | Raspberry Pi's [utils](https://github.com/raspberrypi/utils) at the commit in [pinctrl/source.env](pinctrl/source.env), packaged by [pinctrl/debian](pinctrl/debian) |
| `brcmfmac-nexmon-dkms` | Kali's nexmon Wi-Fi driver for the uConsole's own Wi-Fi, which gives it monitor mode and packet injection, in a version that also builds for Linux 7.3 and keeps the Wi-Fi up near a mesh router. DKMS builds it for each kernel. It takes the place of Kali's own package, whose later versions `uconsole-defaults` keeps away; see [brcmfmac-nexmon-dkms](#brcmfmac-nexmon-dkms). | Kali's [packaging of it](https://gitlab.com/kalilinux/packages/brcmfmac-nexmon-dkms) at the commit in [brcmfmac-nexmon-dkms/source.env](brcmfmac-nexmon-dkms/source.env), with the patches in [brcmfmac-nexmon-dkms/patches](brcmfmac-nexmon-dkms/patches) |
| `uconsole-audio` | A service that switches the sound between the speaker and the headphone jack: GPIO 10 reads the jack (high with headphones plugged in), GPIO 11 switches the speaker amplifier. It checks the jack every second; when it stops, as at shutdown, it switches the amplifier off, which keeps the speaker from popping. | [uconsole-audio/uconsole-audio](uconsole-audio/uconsole-audio), with the GPIO lines of ClockworkPi's `clockworkpi-audio` |
| `uconsole-check` | Checks that the uConsole works and says in plain words what does not, and how to fix it; see [uconsole-check](#uconsole-check). | [uconsole-check/uconsole-check](uconsole-check/uconsole-check) |
| `uconsole-defaults` | The desktop's default settings for the uConsole: the window manager's vsync method is XPresent, the screen saver does not start by itself, and the screen does not go dark or dim. NetworkManager leaves USB Wi-Fi adapters alone, for monitor mode and packet injection, and apt leaves Kali's own nexmon driver package alone; see [uconsole-defaults](#uconsole-defaults). | [uconsole-defaults](uconsole-defaults) |
| `uconsole-encrypt` | Encrypts the uConsole's system in place, at the next start, with a passphrase it then asks for at every start, so that a lost or stolen uConsole gives nothing away while it is switched off. A FIDO2 security key, with its PIN and a touch, can unlock it as well; see [uconsole-encrypt](#uconsole-encrypt). | [uconsole-encrypt](uconsole-encrypt) |
| `uconsole-wifi-firmware` | The program that runs in the uConsole's Wi-Fi chip: the vendor's firmware 7.45.265 with nexmon's monitor mode and packet injection. It takes the place of Kali's, which is from 2020 and lacks the vendor's later security corrections; see [uconsole-wifi-firmware](#uconsole-wifi-firmware). | The vendor's file and nexmon's changes at the commit in [uconsole-wifi-firmware/source.env](uconsole-wifi-firmware/source.env), with the patches in [uconsole-wifi-firmware/patches](uconsole-wifi-firmware/patches) |

Kali starts a newly installed service only if a systemd preset enables
it: its `base-files` package disables every other one
(`99-default.preset`: `disable *.service`). `uconsole-audio` ships the
preset [50-uconsole-audio.preset](uconsole-audio/50-uconsole-audio.preset),
read before Kali's own, so installing the package enables the service. A
file of the same name in `/etc/systemd/system-preset` overrides it.

Raspberry Pi OS ships `pinctrl` in its `raspi-utils-core` package; Kali
has no package with it. Kali's Raspberry Pi image has Raspberry Pi's
utilities built from source in `/usr/local`, outside any package, and
their `pinctrl` would come first in the PATH, so the image build removes
it. ClockworkPi's own `clockworkpi-audio` package does
not depend on `pinctrl`, puts its scripts into `/usr/local`, which belongs
to the local administrator, and recognizes the jack by the exact text that
`pinctrl` prints for GPIO 10, the line's name included. `uconsole-audio`
depends on `pinctrl` and reads only the level (`pinctrl lev 10`).

## brcmfmac-nexmon-dkms

Kali's nexmon driver is Broadcom's brcmfmac driver with nexmon's changes,
built by DKMS. Its 6.12.5 does not build for Linux 7.3: cfg80211, the
kernel's wireless configuration layer, declares many of the operations a
driver provides differently, and Linux 7.3 no longer has some of the
timer and string functions the driver calls. Near the router of a mesh
the Wi-Fi also drops out again and again. Three patches go on top of
Kali's 6.12.5:

| Patch | What it does |
|---|---|
| [0001-build-for-linux-7.3.patch](brcmfmac-nexmon-dkms/patches/0001-build-for-linux-7.3.patch) | Adapters with cfg80211's new declarations call the driver's own functions, each from the kernel release that changed the declaration, and the driver calls `timer_container_of()`, `timer_delete_sync()` and `strscpy()`. Built for Linux 6.12.123 the module's code is the same as without the patch, apart from the two functions that name interfaces, where `strscpy()` replaces `strncpy()`. |
| [0002-uconsole-package.patch](brcmfmac-nexmon-dkms/patches/0002-uconsole-package.patch) | Version `6.12.5+uconsole2` and the maintainer of these packages, with Kali's changelog kept below |
| [0003-offer-no-radio-measurements.patch](brcmfmac-nexmon-dkms/patches/0003-offer-no-radio-measurements.patch) | The driver tells the Wi-Fi firmware to offer an access point no radio measurements (802.11k), each time it has loaded it. |

The third patch is for the router of a mesh. It asks a device how well
the device hears the access points around it, to move it to a better one.
The program that runs in the Wi-Fi chip, the firmware 7.45.206 of Kali's
`firmware-nexmon`, crashes on such a request
([raspberrypi/linux#3849](https://github.com/raspberrypi/linux/issues/3849)).
The driver loads it again, the router asks again, and the Wi-Fi drops out
about every 12 seconds. A router asks a device only for what the device
offered when it joined. The firmware has a setting for that, `rrm`, and
the driver empties it. The uConsole then chooses its access point by
itself.

The driver runs on the uConsole. The program that runs in the Wi-Fi chip,
the firmware, is a package of its own,
[uconsole-wifi-firmware](#uconsole-wifi-firmware).

The uConsole kernel's packages name older versions in their `Breaks`
field, so apt upgrades the driver before it installs a kernel it would not
build for.

Kali goes on with its own package, for its own kernel. Sooner or later
its version is higher than this one's, and apt would take it, whether or
not it builds for the uConsole kernel. An apt preference of
[uconsole-defaults](#uconsole-defaults) refuses it, so Kali's changes to
the driver reach a uConsole only through this package. `uconsole-check`
tells when Kali has a newer version (`wifi.driver-package`). To follow it:

1. Set `NEXMON_COMMIT` in [source.env](brcmfmac-nexmon-dkms/source.env)
   to the commit of Kali's new tag. The package's version is Kali's new
   one with `+uconsole1`: the second patch sets it, and
   [build-packages.sh](build-packages.sh) names the one it expects.
2. Build it without the first patch, by leaving its name out of
   `NEXMON_PATCHES`. When the driver builds for Linux 7.3, Kali's source
   does not need the patch: delete it. Otherwise make the patch anew for
   the new source.
3. Release it as every package, through the candidates' list; see
   [`../apt`](../apt/README.md#releasing-a-package).

## uconsole-defaults

Xfce keeps its settings in xfconf. Its settings service, `xfconfd`,
reads each channel's file from every folder of `XDG_CONFIG_DIRS` and
takes each property from the first folder whose file sets it; a user's
own settings, from the Settings windows or `xfconf-query`, come before
all of them. Kali's own defaults are in `/etc/xdg`, in files that its
`kali-themes` package installs and may install again when it is upgraded.

`uconsole-defaults` does not touch them. Its settings are in
`/etc/uconsole/xdg`, and its X session script,
`/etc/X11/Xsession.d/45uconsole-defaults`, puts that folder ahead of
`/etc/xdg`, as Xfce's own `55xfce4-session` does for `XDG_DATA_DIRS`. So
they take effect from the next login, and a user can still change them.

| Setting | Value | Xfce's default |
|---|---|---|
| `xfwm4` `/general/vblank_mode` | `xpresent` | `auto`, which takes GLX; with Mesa 26.3 it aborts the window manager on the CM4 |
| `xfce4-screensaver` `/saver/idle-activation/enabled` | `false`: the screen saver does not start by itself | `true`, after 5 minutes, and it locks the screen |
| `xfce4-power-manager` `/xfce4-power-manager/dpms-enabled` | `false`: the screen is never put to sleep or switched off | `true`: sleep after 10 minutes and off after 15 on the charger, 5 and 10 on battery |
| `xfce4-power-manager` `/xfce4-power-manager/brightness-on-battery` | `9`, which means never: the screen does not dim on battery | `300`: dims to 20% after 5 minutes on battery |

The screen saver program keeps running: it also turns off the X server's
own blanking, which would otherwise darken the screen after 10 minutes.
The files are configuration files, so dpkg keeps a local change to them.
`uconsole-check` reports the settings a new desktop session gets
(`screen.blanking`, `desktop.vsync`) and whether the running one reads
this folder (`desktop.defaults`).

Its udev rule, `/usr/lib/udev/rules.d/85-uconsole-usb-wifi.rules`, gives
every Wi-Fi adapter on USB the property `NM_UNMANAGED=1`, so NetworkManager
leaves it alone: it stays free for monitor mode and packet injection, on
any channel, while the uConsole's own Wi-Fi, on SDIO, keeps the network
connection. The package's postinst applies the rule to adapters plugged
in already. A file of the same name in `/etc/udev/rules.d` replaces the
rule. `uconsole-check` lists the adapters and whether NetworkManager
leaves them alone (`wifi.adapters`).

Its apt preference, `/etc/apt/preferences.d/uconsole-nexmon`, gives Kali's
own `brcmfmac-nexmon-dkms` the priority -1, with which apt never installs
a version by itself, whatever its number: the uConsole repository's
package is the one for the uConsole kernel. The image has the same kind
of preference for Kali's kernels. `apt install
brcmfmac-nexmon-dkms=<version>` still installs a version of Kali's that
is asked for by its number. The file is a configuration file too: dpkg
does not bring it back once it is deleted, unless it is told to
(`--force-confmiss`).

The package recommends [uconsole-wifi-firmware](#uconsole-wifi-firmware),
so apt installs that one along with it.

## uconsole-wifi-firmware

The uConsole's Wi-Fi chip, the BCM43455 of the CM4, is a small computer of
its own. The driver loads its program, the firmware, from a file into the
chip at every start; nothing is written into the chip for good. The
vendor (Broadcom, then Cypress, now Infineon) gives out the firmware as a
file without source. nexmon, open source from TU Darmstadt's Secure Mobile
Networking Lab, hooks into it at a few places and adds monitor mode and
packet injection.

Kali's `firmware-nexmon` has nexmon's changes on the vendor's version
7.45.206 of March 2020. In May 2021 weaknesses became known in the Wi-Fi
standard and in every Wi-Fi device that was tried,
[FragAttacks](https://www.fragattacks.com/), through which someone within
radio range can slip data into a protected connection. The vendor's
corrections came with version 7.45.234
([linux-firmware](https://gitlab.com/kernel-firmware/linux-firmware/-/commit/f97e316775237ca5d46a4bc0614a3073ebec5a9e)).
This package has nexmon's changes on the vendor's 7.45.265 of August 2023,
a later version of the same line and the file that Raspberry Pi OS has.
The changes are the same code as in Kali's file, at other addresses; the
pwnagotchi project moved them
([jayofelony/nexmon](https://github.com/jayofelony/nexmon)). Three patches
go on top:

| Patch | What it does |
|---|---|
| [0001-build-with-gcc-15.patch](uconsole-wifi-firmware/patches/0001-build-with-gcc-15.patch) | The compiler takes the C dialect that nexmon is written in; GCC 15's own choice is a later one. |
| [0002-build-tools-without-known-warnings.patch](uconsole-wifi-firmware/patches/0002-build-tools-without-known-warnings.patch) | Three known kinds of compiler warnings about the tools that build the firmware are left out. |
| [0003-inject-every-frame-of-a-chain.patch](uconsole-wifi-firmware/patches/0003-inject-every-frame-of-a-chain.patch) | Every frame that a program injects is sent, also when several come together. |

The third patch is for packet injection. A program such as `aireplay-ng`
sends several frames in quick succession, and they reach the chip
together, one linked to the next. nexmon takes only the first one. The
others stay linked to it, and the firmware stops at the second; the Wi-Fi
is gone until the driver has loaded the firmware again. Kali's 7.45.206
does the same, and
[seemoo-lab/nexmon#383](https://github.com/seemoo-lab/nexmon/issues/383)
reports it for an older version. With the patch nexmon takes each frame
off the chain and sends it on its own.

| File in `/lib/firmware/cypress` | From | Priority |
|---|---|---|
| `cyfmac43455-sdio-nexmon.bin` | this package: 7.45.265 with monitor mode | 60 |
| `cyfmac43455-sdio-standard.bin` | `firmware-nexmon`: 7.45.206 with monitor mode | 50 |
| `cyfmac43455-sdio-minimal.bin` | `firmware-nexmon`: the vendor's 7.45.241, without monitor mode | 10 |

The files are alternatives of one another (`update-alternatives`), and the
driver gets the one with the highest priority, from the next start on.
To choose another one, and to leave the choice to the priorities again:

```
sudo update-alternatives --config cyfmac43455-sdio.bin
sudo update-alternatives --auto cyfmac43455-sdio.bin
```

Kali's package stays as it is: it has the links by which the driver finds
the file for each board, and the settings that go with the chip. When this
package is removed, the driver gets Kali's file again. The kernel log
names the firmware that runs: `journalctl -k -b | grep Firmware`.

The package's `copyright` file has the vendor's licence and nexmon's.

## uconsole-encrypt

It protects what is on the uConsole if the uConsole is lost or stolen:
switched off, everything on its system partition can only be read with
the passphrase. While the uConsole is on, the system is open, and only
the screen lock protects it.

    sudo uconsole-encrypt --start             sets it up for the next start
    sudo reboot                               encrypts it, at that start
    sudo uconsole-encrypt                     tells whether the system is encrypted
    sudo uconsole-encrypt --cancel            undoes --start before that start
    sudo uconsole-encrypt --add-key NAME      adds the security key that is plugged in
    sudo uconsole-encrypt --list-keys         lists the security keys
    sudo uconsole-encrypt --test-key          tries the key that is plugged in
    sudo uconsole-encrypt --remove-key NUMBER removes a security key
    sudo uconsole-encrypt --remove-key all    removes every security key

`--start` needs the charger connected, the battery at 50% or more, and
1 GiB free. It shows what happens and asks for a "yes". At the next start,
before the system is mounted, the uConsole asks for the new passphrase
twice on its own screen, after Enter: without Enter in 5 minutes, or
with the passphrase left empty, the uConsole starts without encrypting,
and asks again at the next start. Then it encrypts the
system partition in place and shows the progress. That reads and writes
the whole partition: about a minute per GB, so about an hour for a 64 GB
card; the screen stays lit meanwhile. From then on it asks for the
passphrase at every start, again after a wrong one, for as long as it
takes. Nobody can recover a forgotten passphrase.

A power cut does not lose the system: cryptsetup's in-place encryption
records each step in the LUKS2 header, and the next start opens the
partition, which recovers an unfinished step, and continues. Back up
first all the same, as cryptsetup's manual asks.

The boot partition, with the kernel, the firmware and the initramfs,
stays unencrypted: the Raspberry Pi firmware cannot read an encrypted
one. Whoever has the uConsole could therefore change its kernel or
initramfs and catch the passphrase at a later start; the encryption
protects against losing the uConsole, not against getting it back
changed. Encrypting in place also leaves old data in the SD card's spare
flash blocks, out of reach of the card's normal reads; a new card with a
fresh system has none.

### Unlocking with a security key

A FIDO2 security key, a YubiKey for one, can unlock the encrypted system
next to the passphrase. A start with the key plugged in asks for the
key's PIN, which is shorter than a good passphrase, and for a touch of
the key; a start without the key asks for the passphrase, which keeps
working. Whoever has the uConsole needs the key and its PIN, or the
passphrase: the key is a second, quicker way in, and adds no protection
beyond the passphrase's, which has to be as good as without a key. The
key needs FIDO2's hmac-secret extension and a PIN; a key without a PIN
gets one with `sudo fido2-token -S <device>`, which `--add-key` names.

`sudo uconsole-encrypt --add-key NAME`, in a terminal on the uConsole,
adds the key that is plugged in, under a name of your own that tells it
from the others: the serial number printed on a YubiKey, or where the key
is kept. It asks for the system's passphrase, for the key's PIN and for
two touches of the key, then opens the system's lock with the key as a
trial, for which the PIN and a touch are asked once more, and rebuilds
the initramfs. A second key is added the same way. `--test-key` makes the
same trial at any time, and tells which key it is. Keep the passphrase:
it is the only way in without a key.

`sudo uconsole-encrypt --list-keys` lists the keys, each with its number
and its name, and marks the one that is plugged in:

    2 security keys unlock the uConsole's encrypted system, /dev/mmcblk0p2, with the key's PIN and a touch:
      key 1  12345678     plugged in now
      key 2  in the safe

A key's number is that of its key slot in the LUKS2 header, which
`systemd-cryptenroll` and `cryptsetup luksDump` show as well, and stays
the same for as long as the key is added. `sudo uconsole-encrypt
--remove-key 2` removes the key of that number, and leaves the other keys
and the passphrase; `--remove-key all` removes every key. Neither needs a
key, so a lost one can be removed: its name tells it, and the keys that
are left tell their numbers when they are plugged in. Only the number of
a security key is taken, so the passphrase's key slot cannot be removed
this way.

The names are in `/etc/uconsole-encrypt/key-names`, on the encrypted
system, for root alone. The LUKS2 header and the initramfs, which anybody
who holds the card can read, tell that security keys are added, and how
many, and nothing of which keys they are: a key gives no serial number to
the FIDO2 tools, and its name stays out of both.

At a start, an empty answer changes between the PIN and the passphrase,
as a line before each question says: Enter at the PIN question asks for
the passphrase, and Enter at the passphrase question looks for a key
again, for one plugged in meanwhile. Neither the PIN nor the passphrase
shows while it is typed, not as asterisks either: cryptsetup's askpass
asks for both, as it asks for the passphrase of a system without a key.

A security key locks its PIN for good after 8 wrong ones in a row, and
only a reset that erases every login on the key makes it usable again. A
start therefore tells how many tries the key has left, asks for the PIN
only while more than 2 are left, and only with one key plugged in, so
that the PIN goes to that key alone. A wrong PIN costs one try, also
where the same key is added twice: the PIN goes to one token at a time,
and to none after a try that the key lost. The right PIN sets the tries
back to 8: `--test-key` does that for a key that a start no longer asks.

The PIN is typed by the person at the uConsole only: `--add-key` and
`--test-key` refuse to run without a terminal. When a key is added,
systemd-cryptenroll and cryptsetup ask for the passphrase and the PIN
themselves; `--test-key` and a start ask for the PIN and hand it to
cryptsetup on its standard input. No PIN or passphrase gets into a file,
a log or a command line.

Kali's nuke password (`cryptsetup-nuke-password`), where one is set,
works at both questions of a start, and erases the key slots of the
security keys with the passphrase's: it must not be the key's PIN.

How it works:

- The cipher is Adiantum (`xchacha12,aes-adiantum-plain64`). The CM4 has
  no AES instructions; on it `cryptsetup benchmark` gives Adiantum
  219 MiB/s and AES-XTS 90 MiB/s, and the SD card reads 45 MB/s and
  writes 34 MB/s, so the card, not the cipher, sets the pace.
- The encryption sectors are the largest, up to 4096 bytes, that the
  filesystem's block and the partition's size allow: cryptsetup encrypts
  only whole sectors. A partition that the first start grew to the end
  of the card is rarely a multiple of 4 KiB, and gets 512-byte sectors;
  through dm-crypt on a CM4 Adiantum then runs at about 130 MB/s, against
  190 MB/s with 4096, still well above the card.
- `--start` writes its request to `/etc/uconsole-encrypt/request`, names
  the root filesystem by its UUID in `cmdline.txt`, which finds it before
  and after the encryption, turns the text console the way the desktop
  turns the screen (`fbcon=rotate:1`) so the questions read the right way
  up, and rebuilds the initramfs. It checks that the new initramfs holds
  the script, the request, cryptsetup, resize2fs, dm-crypt, Adiantum with
  its algorithms, and the display driver, panel and backlight for the
  prompt, and undoes everything when it does not.
- The initramfs hook adds the tools, dm-crypt, Adiantum and the display
  modules by name, which keeps them with `MODULES=dep` or `list` in
  `initramfs.conf`; with the default, `MODULES=most`, cryptsetup's own
  hook adds every crypto module. The algorithms Adiantum is made of
  (XChaCha12, AES, NHPoly1305) the kernel loads by name when it opens the
  system, `crypto-xchacha12` for one, and the hook asks modprobe for those
  names: which modules stand behind them differs between kernel versions.
  Linux 6.12 has two modules for each; Linux 7.3 has one for XChaCha12,
  AES built in, and NHPoly1305 in a library that Adiantum's module depends
  on. `--check-initramfs` wants one module in the initramfs for each
  algorithm that the kernel's `modules.alias` names modules for.
- At the start, uconsole-encrypt's local-top script in the initramfs
  runs before cryptsetup's own (`cryptroot`). It works only on the device
  the system was on at `--start`, and only if that still holds the same
  partition: every card written from the same image has the same
  partition and filesystem UUIDs, so another such card, in a USB card
  reader for one, could be found first by those. It shrinks the filesystem
  by 32 MiB, the room LUKS2 needs for its header, and encrypts the
  partition with `cryptsetup reencrypt --encrypt`, then opens it as
  `root_crypt`. The initramfs has no clock (the CM4 has no RTC), so e2fsck
  does not record its check, and resize2fs would refuse to shrink; the
  script makes resize2fs's own checks itself (clean, no journal to
  recover, no orphan inodes, no bigalloc, not below the minimum size) and
  then shrinks with `resize2fs -f`.
- The script's messages and the result of each start go to
  `/run/initramfs/uconsole-encrypt.log`, never a passphrase;
  `uconsole-encrypt`, its service and `uconsole-check` tell when a start
  could not encrypt the system, and why.
- At the first start on the encrypted system, `uconsole-encrypt.service`
  adds `root_crypt` to `/etc/crypttab` and rebuilds the initramfs; from
  then on Kali's `cryptroot` asks for the passphrase. Until then, and
  whenever it could not, uconsole-encrypt's own script opens it.
- After each initramfs build, as for a kernel update, a hook in
  `/etc/initramfs/post-update.d` runs `uconsole-encrypt --check-initramfs`:
  when the next start could not unlock the system with it, it says so as
  plainly as it can, "DO NOT RESTART THE UCONSOLE", and never fails the
  update, as a wrong warning must not keep apt from working. Modules built
  into the kernel count as there.
- `uconsole-check` reports the encryption (`system.encryption`) with the
  same check, after every apt run too.
- A security key is added by `systemd-cryptenroll`, as a LUKS2 token and
  a key slot of its own; the passphrase's key slot stays as it is, and the
  volume key does not change. uconsole-encrypt adds no code that handles
  keys: `cryptsetup` opens the key slot through systemd's plugin for such
  tokens (`libcryptsetup-token-systemd-fido2.so`), `fido2-token` tells
  whether a key is plugged in and how many PIN tries it has left, and
  `fido2-assert` asks a key whether it holds the credential of a key in
  the list, which a key answers without its PIN and without a touch. They
  come with the packages `systemd-cryptsetup` and `fido2-tools`, which
  the package recommends: apt installs them with it, the encryption
  itself works without them, and the commands of a key name them when
  they are missing. `systemd-cryptsetup` is tied to the system's version
  of systemd, which a requirement would tie the package to as well. A
  token that would open without the PIN or without a touch is removed
  again.
- Where the LUKS2 header holds a key's token, the initramfs hook adds
  `fido2-token`, the plugin and libfido2, about 140 KB, and a file that
  names the device for the script. The plugin loads libfido2 by itself,
  which `ldd` does not show: the hook reads the library's name from the
  note that the plugin carries for it. The USB and HID drivers that a key
  needs are built into the uConsole's kernels. Without a key the
  initramfs holds none of this.
- At a start, uconsole-encrypt's script asks for the PIN and hands it to
  `cryptsetup open --token-only --token-id`, for one token after the
  other; cryptsetup makes one attempt with it, at the key of that token. A
  key that has a try less afterwards tells a wrong PIN from any other
  failure, such as a key that was not touched or a token of another key:
  cryptsetup's exit code is the same for all of them. After a lost try no
  other token gets the PIN. Kali's `cryptroot`, which runs next, leaves a
  device alone that is open already, and asks for the passphrase as
  before where the script could not ask.
- What the script shows starts on a line of its own. initramfs-tools
  leaves the line of its `Begin: ...` messages open while the scripts
  run, unless the kernel command line says `quiet`; those messages take
  75 of the 160 columns of the uConsole's console.
- `--check-initramfs` warns when a system with a key has an initramfs
  without what the key needs: the next start then asks for the
  passphrase. The update-initramfs hook says so as well.
- With `systemd-cryptsetup` installed, systemd makes a unit of every entry
  in `/etc/crypttab`, and stops it at a shutdown, which tries to close the
  system's device while the system is on it. The system's entry has the
  option `x-initrd.attach`, which systemd's crypttab(5) asks for on a
  device that the initramfs opens, and which Kali's `cryptroot` ignores.
  An entry without the option gets it when the package is installed.

Its tests: [uconsole-encrypt/tests/conversion-test.sh](uconsole-encrypt/tests/conversion-test.sh)
runs the initramfs script with cryptsetup on loop devices, with the clock
at 1970 as in the uConsole's initramfs and on filesystems last checked
before their last mount: it encrypts a filesystem in place, resumes after an encryption stopped with SIGINT and
after one killed as by a power cut, opens the encrypted device, leaves an
empty passphrase, another filesystem, a cipher the kernel lacks, a
bigalloc filesystem, one too full to shrink and a second card with the
same identifiers alone, checks every file against its SHA-256 from
before, and checks the result in its log, which never holds a
passphrase.
[uconsole-encrypt/tests/run-tests.py](uconsole-encrypt/tests/run-tests.py)
runs the command against test systems with stand-in commands, which
answer as the real ones do on a uConsole: for a security key,
`fido2-token`, `fido2-assert`, `systemd-cryptenroll` and cryptsetup's
trial opening.

A FIDO2 security key needs a person at the uConsole, with the key's PIN
and a finger, and the build's containers have no USB device to stand in
for it. In the conversion test,
[uconsole-encrypt/tests/key-plugin.c](uconsole-encrypt/tests/key-plugin.c)
stands in for systemd's plugin and for the keys: cryptsetup loads it for
a key's token and calls it as it calls systemd's, and it answers with
systemd's error codes. When cryptsetup lists the header, it sends all
that follows the first token to standard error, as the plugin of systemd
262 does. cryptsetup, the LUKS2 header with its key slots and tokens, and
the script are the real ones. The test checks that the key's PIN opens
the device, that of two keys added the one plugged in opens it, that a
wrong PIN reaches the key once and costs it one try, also where the key
is added twice, that no PIN goes out to a key with 2 tries left or with a
second key plugged in, that a second key that is added but not plugged in
gets no PIN, that a key opens the device whose token comes after one that
was removed, that an empty answer changes between the PIN and the
passphrase, and that the passphrase opens the device throughout. It
compares what the console shows with what is expected, line for line:
after the messages that initramfs-tools has begun on the console's line,
what the script shows starts on a line of its own, and with `quiet` it
adds no line.

With a real key, [uconsole-encrypt/tests/fido2-key-trial.sh](uconsole-encrypt/tests/fido2-key-trial.sh)
is run by hand: `sudo bash fido2-key-trial.sh`, with `systemd-cryptsetup`
and `fido2-tools` installed. It enrolls the key for a scratch LUKS2
volume, a 64 MiB file with the cipher of an encrypted uConsole, asks the
key without its PIN whether it holds the volume's credential, and one
that it does not hold, as `--list-keys` asks, opens the volume with the
key in the ways a start would, with the PIN at cryptsetup's prompt and on
its standard input, tries one wrong PIN when asked to, opens without the
key and with the passphrase, and removes the key again. It sends no PIN
to a key with fewer than 5 PIN tries left, and
writes what happened, without the PIN, to `fido2-key-trial-report.txt`
next to itself.

## uconsole-check

`uconsole-check` looks at everything this project sets up and everything
that broke on a uConsole so far, and prints:

1. a summary in plain words: what does not work, what to do about it,
   whether a restart is needed, and what it could not check and why;
2. one line per check: `OK`, `WARNING`, `PROBLEM` or `NOT CHECKED`;
3. the evidence for every problem and warning.

The full report, with the evidence of every check and the output of every
command it ran, goes to `/var/log/uconsole-check/<time>.txt`
(`latest.txt` links to the newest; the last 30 are kept). Wi-Fi network
names, MAC addresses, serial numbers and what identifies the 4G modem (its
IMEI, the SIM card's numbers, the mobile network's sign-in data) are
hidden in it, so it can be shared to get help.

| Run | How |
|---|---|
| Every check | `sudo uconsole-check`; without root, the checks that need it say so |
| After every apt run that installs or removes packages | by itself: `/etc/apt/apt.conf.d/90uconsole-check`. It never makes apt fail, and it does not run in a chroot. apt reads its configuration before it unpacks a package, so the apt run that first installs uconsole-check ends with a note on how to check at once instead |
| With a person at the uConsole | `sudo uconsole-check -i` (`--interactive`): after the checks it guides through the tests that need eyes, ears and hands (picture, brightness, keys, trackball or trackpad, speaker, headphones and the jack, charger, Bluetooth search, Wi-Fi monitor mode, with wlan0 disconnected as Kali's nexmon firmware needs, and monitor mode and packet injection on every other Wi-Fi adapter, the 4G modem). Kali's nexmon driver allows monitor mode on the uConsole's own Wi-Fi once per start, so that step asks first and, once it is used, says that a restart is needed, measures what it can, asks about the rest, and puts the answers into the report |
| On an image, not running | `uconsole-check --static`: only the installed files and packages, as the image build does |

What it checks: the kernel (the uConsole's, its package, whether the
build that runs is the one the package installed, whether a newer one
waits for a restart or is available, no Kali kernel, the pin that keeps
them away),
the boot partition (its files match the kernel package, raspi-firmware's
hooks are there), the hardware setup (config.txt's uConsole lines, no
SPI0, the overlays it loads exist; in the running device tree the
uConsole overlay is applied, SPI0 is off and every pinctrl reference
resolves; the firmware's log shows the overlays loaded), the screen,
rotation and backlight, whether the screen saver starts or the screen
goes dark by itself, battery and charger, keyboard and trackball (or
the BlackBerry 9900 trackpad, and whether a lock key makes it scroll), the
sound service, the jack and amplifier lines and the sound card, the GPIO
lines of SPI4, backlight and sound, which pinctrl services run, Wi-Fi
(driver, nexmon firmware, crashes and those that monitor mode caused,
connection, monitor mode and whether it was used up since the driver
loaded, other Wi-Fi adapters, the DKMS driver for every kernel, whether
its package is the uConsole repository's and whether Kali has a newer
one),
Bluetooth, the 4G modem, the start time (on an encrypted system the part
after the unlock prompt), failed services, the kernel log (known
harmless messages are named as such),
under-voltage and throttling, the previous shutdown, the window manager
(XPresent vsync, running, and whether Mesa offers the GLX extension that
GLX vsync needs), whether the desktop reads the uConsole's defaults, the
uConsole packages and their updates, the repository
and its key's expiry, eth0's ifupdown setup, free space, the encryption
of the system, whether the next start can encrypt or unlock it and
whether it can use a security key that is added, and the clock and its
time zone.
config.txt may load `clockworkpi-uconsole-cm4`, the kernel's other
uConsole overlay for a CM4, instead of `clockworkpi-uconsole`; a
hand-made copy works too, but gets a warning, as kernel updates do not
update it.

Its tests ([uconsole-check/tests/run-tests.py](uconsole-check/tests/run-tests.py))
run it against test systems: a folder standing for a uConsole's files and
stand-in commands, made from the outputs of a real uConsole CM4. The
healthy system has to give exactly the expected line for every check;
every other test changes one thing and states the line that has to change.

## Building

| Host | Command (from the repo root) |
|---|---|
| Windows (Docker Desktop) | `packages\build.cmd` |
| macOS (Docker Desktop), Linux (Docker Engine) | `packages/build.sh` |

The packages, `BUILDINFO`, `SHA256SUMS`, dpkg's `.buildinfo` files and
`build.log` go to `packages/out` (`--out` names another folder). After the
packages, the wrapper tests uconsole-encrypt's encryption, and its
unlocking with a security key, in a second
container, privileged, as it needs loop devices and device-mapper; its
log is `uconsole-encrypt-conversion-test.log` in the same folder. The build
runs in a container of Kali rolling for arm64; on an x86 host Docker runs
it under qemu emulation, which Docker Desktop has set up already and
Docker Engine on Linux gets with
`docker run --privileged --rm tonistiigi/binfmt --install arm64`. A
build takes about half an hour on an x86 Windows PC, more than half of it
the tests of uconsole-check and uconsole-encrypt under emulation; the
first one takes a few minutes more, to install the build tools in the
container.
Docker Desktop may ask whether it may share this folder and the output
folder with the container; the build waits until you answer yes.

## What the build checks

Each package is built twice, in two folders, and the two builds have to
give the same package byte for byte. Then:

- **Versions:** the commit checked out is the one in `source.env`, and
  brcmfmac-nexmon-dkms is `6.12.5+uconsole2`. pinctrl's version is that
  commit's date (`20261215-1` for a commit of 2026-12-15), as Raspberry Pi OS versions its `raspi-utils`. The
  changelog entry names the same commit and is not dated in the future,
  which would keep build times in the packages.
- **Control fields and files:** each package's name, version,
  architecture, maintainer (a GitHub no-reply address), dependencies
  (`pinctrl`: only libc6; `uconsole-audio`: pinctrl) and the exact list of
  its files with their modes. pinctrl's library and header stay out of the
  package.
- **The nexmon driver:** the package holds exactly the patched source,
  file by file, its DKMS version is the package version, and it depends on
  dkms. The driver is then built from the package for the builder's own
  Kali kernel headers (Linux 7.3): it must compile without an error and
  give a `brcmfmac.ko` for that kernel. Kali's 6.12.5 without the first
  patch does not compile there; the build does not try that. Symbols the
  module leaves unresolved are reported
  only, as they depend on the kernel's configuration; the image build
  builds it for the uConsole kernel with DKMS. The function that sets the
  Wi-Fi firmware up after each load is taken from the packaged source and
  runs against a stand-in for the firmware
  ([start-up.c](brcmfmac-nexmon-dkms/tests/start-up.c)): the firmware must
  offer no radio measurements afterwards, and firmware that has none must
  not stop the driver.
- **The Wi-Fi firmware:** compared with the vendor's own files by
  [check-firmware.py](uconsole-wifi-firmware/tests/check-firmware.py). At
  every place that nexmon's changes take hold of, the vendor's 7.45.265
  has to hold the same code as the 7.45.206 that the changes were made
  for; the vendor's 255 corrections of the chip's ROM, its microcode and
  its template RAM have to be in the built file unchanged, and everything
  else has to be the vendor's, byte for byte.
- **Packet injection in the Wi-Fi firmware:** the built file's own code
  runs in an emulator of the chip's processor
  ([check-injection.py](uconsole-wifi-firmware/tests/check-injection.py))
  and gets frames as the driver hands them over: one to inject, the four
  that `aireplay-ng`'s injection test sends together, an ordinary frame
  between two to inject, and ordinary frames with monitor mode off. Each
  frame to inject has to come out on its own, once and in its order, and
  the ordinary ones have to go the vendor's way. What the radio makes of
  them shows on the hardware only.
- **uconsole-wifi-firmware with Kali's `firmware-nexmon`:** the name by
  which the driver asks for a CM4's firmware leads to this package's file,
  a choice made by hand stays when the package is upgraded, and without
  the package the name leads to Kali's file again.
- **The pinctrl binary:** an arm64 executable that loads only libc6's
  libraries: libc, and the dynamic linker, which on arm64 holds the stack
  protector's guard value. It is built with Debian's hardening flags:
  position independent, relocations bound at start and read-only, the
  stack protector, and the checked libc functions of `_FORTIFY_SOURCE`.
  It runs, under emulation, and prints the
  BCM2711 alternate functions of GPIO 10, 11, 15 and 24 exactly as its
  tables have them.
- **uconsole-audio's script,** run from the package with a stand-in for
  pinctrl that plays back a list of jack levels: it sets GPIO 10 up as an
  input, switches the amplifier on and off exactly when the jack changes,
  switches it off with `off`, and stops with a message when the jack reads
  anything but 0 or 1. The service file in the package is the one in
  [uconsole-audio/debian](uconsole-audio/debian).
- **uconsole-check:** its control fields, recommended packages and files;
  the apt hook is a configuration file, and `apt-config` reads exactly its
  one command from it; `--version` prints the package's version; the
  postinst prints its note on the first install and nothing on an
  upgrade; purging removes the saved reports; and its tests pass, run on
  the program as the package installs it.
- **uconsole-defaults:** its control fields and files, which are all
  configuration files and the same as in [uconsole-defaults](uconsole-defaults);
  the X session script, sourced by `sh` as Xsession does, puts
  `/etc/uconsole/xdg` ahead of the folders it finds, or of `/etc/xdg`
  when there are none; with the package installed, `xfconfd` itself
  gives the package's values in a session with the script, over values
  in `/etc/xdg`, keeps what only `/etc/xdg` sets, and puts a user's own
  setting first, and without the script gives `/etc/xdg`'s values; the
  udev rule is the one in the folder and `udevadm verify` accepts it; the
  apt preference is the one in the folder, and what it does to apt is
  tried on an image, by the apt repository's
  [upgrade test](../apt/README.md#what-the-tests-check); the
  postinst changes nothing without a running udev; and purging removes
  the files.
- **uconsole-encrypt:** its control fields, dependencies and files, which
  are the ones in [uconsole-encrypt](uconsole-encrypt), that it recommends
  the two packages of a security key, and that it breaks a uconsole-check
  from before 1.14; installing it rebuilds the
  initramfs (its trigger), and its postinst runs the step that gives an
  encrypted system's entry in `/etc/crypttab` the option
  `x-initrd.attach`, which changes nothing on a system that is not
  encrypted; its postrm takes the names of the security keys at a purge,
  with their folder when nothing else is in it, and leaves them at an
  upgrade and a removal; the initramfs hook, run with stand-in hook
  functions, adds the tools, the modules and Adiantum's algorithms by
  name, the request of `--start` only when there is one, and never the
  names of the security keys next to it, and what a security key needs only
  where uconsole-encrypt tells of one, with the library that the plugin's
  note names, and does not fail where a part of that cannot be copied;
  the command's tests pass, run on the program as the package installs
  it. The encryption itself and the unlocking with a security key are
  tested in the privileged container (see [Building](#building)).

The image build checks the installed result: `/usr/bin/pinctrl` comes
from the `pinctrl` package, `systemctl` reports `uconsole-audio.service`
and `uconsole-encrypt.service` as enabled, the initramfs that the next
start loads holds what uconsole-encrypt needs and gives modprobe the
modules of its cipher, and `uconsole-check --static` finds no problem.
The apt repository's `upgrade-test` installs the packages on an existing
image from the repository and checks the same; it also builds an
initramfs with only the modules that the hooks ask for, for the old and
the new kernel, and checks the cipher's modules in each, and builds the
initramfs of a system with a security key and checks that, in it,
`fido2-token` runs and cryptsetup loads systemd's plugin and libfido2.

The build log's warning lines are listed in `warnings.txt` in the output
folder. pinctrl's build has one kind, about the build environment rather
than the package: `dpkg-shlibdeps: warning: diversions involved - output
may be incorrect`, each followed by a line about
`/lib/ld-linux-aarch64.so.1`. pinctrl loads the dynamic linker by name,
and libc6 itself diverts that file to a `.usr-is-merged` name, as part of
Debian's move of `/lib` into `/usr`. The dependency that dpkg-shlibdeps
works out is on libc6, the package that holds both libc and the dynamic
linker, and the build checks it.

## A new pinctrl version

Set `PINCTRL_COMMIT` in [pinctrl/source.env](pinctrl/source.env) to the
new commit, and add an entry at the top of
[pinctrl/debian/changelog](pinctrl/debian/changelog) whose version is the
commit's date (`<YYYYMMDD>-1`) and which names the commit. A rebuild of the
same source with changed packaging keeps the date and raises the revision
(`-2`). The apt repository refuses the same version with other content.
