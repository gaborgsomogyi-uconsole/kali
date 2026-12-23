# uConsole support packages

Besides its kernel, the uConsole needs a few small programs that Kali
does not have. This folder builds them as Debian packages. The apt
repository ([`../apt`](../apt)) publishes them, and the image build
([`../image`](../image)) installs them.

| Package | What it does | Built from |
|---|---|---|
| `pinctrl` | Shows and switches the GPIO lines of a Raspberry Pi. The uConsole switches its speaker amplifier and the power of its 4G extension through GPIO lines, and ClockworkPi's helper for the 4G extension (`uconsole-4g-cm4`) calls `pinctrl`. | Raspberry Pi's [utils](https://github.com/raspberrypi/utils) at the commit in [pinctrl/source.env](pinctrl/source.env), packaged by [pinctrl/debian](pinctrl/debian) |
| `uconsole-audio` | A service that switches the sound between the speaker and the headphone jack: GPIO 10 reads the jack (high with headphones plugged in), GPIO 11 switches the speaker amplifier. It checks the jack every second; when it stops, as at shutdown, it switches the amplifier off, which keeps the speaker from popping. | [uconsole-audio/uconsole-audio](uconsole-audio/uconsole-audio), with the GPIO lines of ClockworkPi's `clockworkpi-audio` |
| `uconsole-check` | Checks that the uConsole works and says in plain words what does not, and how to fix it; see [uconsole-check](#uconsole-check). | [uconsole-check/uconsole-check](uconsole-check/uconsole-check) |
| `uconsole-defaults` | The desktop's default settings for the uConsole: the window manager's vsync method is XPresent, the screen saver does not start by itself, and the screen does not go dark or dim. NetworkManager leaves USB Wi-Fi adapters alone, for monitor mode and packet injection; see [uconsole-defaults](#uconsole-defaults). | [uconsole-defaults](uconsole-defaults) |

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
names, MAC addresses and serial numbers are hidden in it, so it can be
shared to get help.

| Run | How |
|---|---|
| Every check | `sudo uconsole-check`; without root, the checks that need it say so |
| After every apt run that installs or removes packages | by itself: `/etc/apt/apt.conf.d/90uconsole-check`. It never makes apt fail, and it does not run in a chroot. apt reads its configuration before it unpacks a package, so the apt run that first installs uconsole-check ends with a note on how to check at once instead |
| With a person at the uConsole | `sudo uconsole-check -i` (`--interactive`): after the checks it guides through the tests that need eyes, ears and hands (picture, brightness, keys, trackball or trackpad, speaker, headphones and the jack, charger, Bluetooth search, Wi-Fi monitor mode, with wlan0 disconnected as Kali's nexmon firmware needs, and monitor mode and packet injection on every other Wi-Fi adapter, the 4G modem). Kali's nexmon driver allows monitor mode on the uConsole's own Wi-Fi once per start, so that step asks first and, once it is used, says that a restart is needed, measures what it can, asks about the rest, and puts the answers into the report |
| On an image, not running | `uconsole-check --static`: only the installed files and packages, as the image build does |

What it checks: the kernel (the uConsole's, its package, whether a newer
one waits for a restart or is available, no Kali kernel, the pin that
keeps them away),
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
loaded, other Wi-Fi adapters, the DKMS driver for every kernel), Bluetooth, the 4G modem, the start time, failed
services, the kernel log (known harmless messages are named as such),
under-voltage and throttling, the previous shutdown, the window manager
(XPresent vsync, running, and whether Mesa offers the GLX extension that
GLX vsync needs), whether the desktop reads the uConsole's defaults, the
uConsole packages and their updates, the repository
and its key's expiry, eth0's ifupdown setup, free space, and the clock
and its time zone.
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
`build.log` go to `packages/out` (`--out` names another folder). The build
runs in a container of Kali rolling for arm64; on an x86 host Docker runs
it under qemu emulation, which Docker Desktop has set up already and
Docker Engine on Linux gets with
`docker run --privileged --rm tonistiigi/binfmt --install arm64`. A
build takes about six minutes on an x86 Windows PC, most of it
uconsole-check's tests under emulation; the first one takes about two
minutes more, to install the build tools in the container.
Docker Desktop may ask whether it may share this folder and the output
folder with the container; the build waits until you answer yes.

## What the build checks

Each package is built twice, in two folders, and the two builds have to
give the same package byte for byte. Then:

- **Versions:** the commit checked out is the one in `source.env`, and
  pinctrl's version is that commit's date (`20261215-1` for a commit of
  2026-12-15), as Raspberry Pi OS versions its `raspi-utils`. The
  changelog entry names the same commit and is not dated in the future,
  which would keep build times in the packages.
- **Control fields and files:** each package's name, version,
  architecture, maintainer (a GitHub no-reply address), dependencies
  (`pinctrl`: only libc6; `uconsole-audio`: pinctrl) and the exact list of
  its files with their modes. pinctrl's library and header stay out of the
  package.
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
  postinst changes nothing without a running udev; and purging removes
  the files.

The image build checks the installed result: `/usr/bin/pinctrl` comes
from the `pinctrl` package, `systemctl` reports `uconsole-audio.service`
as enabled, and `uconsole-check --static` finds no problem. The apt
repository's `upgrade-test` installs the packages on an existing image
from the repository and checks the same.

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
