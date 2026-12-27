# Kali Linux for the uConsole CM4

This repository builds a Kali Linux image for the ClockworkPi uConsole
with a Raspberry Pi CM4 core, together with the uConsole kernel it runs.

The official Kali Raspberry Pi image doesn't know the uConsole's screen,
keyboard, battery and backlight; that needs a kernel with the uConsole
drivers and device tree overlays. ClockworkPi publishes one as the package
`uconsole-kernel-cm4-rpi`, but its install script deletes raspi-firmware's
kernel hooks and every kernel header directory on the system. On Kali
that breaks `apt upgrade` the next time raspi-firmware is updated, and
DKMS can't build modules such as Kali's nexmon Wi-Fi driver.

Here the uConsole kernel, Raspberry Pi's kernel with the community's
uConsole drivers on top, is built as standard `linux-image` and
`linux-headers` packages, which raspi-firmware's hooks install like Kali's
own kernels. Six packages the uConsole needs and Kali lacks are built
alongside: `pinctrl`, Raspberry Pi's tool that switches the GPIO lines,
through which the uConsole switches its speaker amplifier and the power of
its 4G extension; `uconsole-audio`, which switches the sound between the
speaker and the headphone jack; `uconsole-check`, which checks that the
uConsole works and says in plain words what does not, by itself after
every apt run; `uconsole-defaults`, the desktop's default settings for
the uConsole; `uconsole-encrypt`, which encrypts the system in place
against loss or theft, and can unlock it with a FIDO2 security key as
well as with the passphrase; and `brcmfmac-nexmon-dkms`, Kali's nexmon Wi-Fi
driver, for monitor mode and packet injection on the uConsole's own
Wi-Fi, in a version that builds for the kernel. All of them are published in a signed apt repository, from
which the image gets them and the uConsole later gets new versions.

## What is where

| Folder | What it does |
|---|---|
| [kernel/](kernel/) | Builds the kernel packages from a pinned source, patches and configuration, and checks them |
| [packages/](packages/) | Builds the support packages, `pinctrl`, `brcmfmac-nexmon-dkms`, `uconsole-audio`, `uconsole-check`, `uconsole-defaults` and `uconsole-encrypt`, and checks them |
| [image/](image/) | Turns the official Kali image into the uConsole image with those packages, checks the result, and publishes releases |
| [apt/](apt/) | Makes the signed apt repository from which a uConsole installs and upgrades the kernel and support packages, with a list of candidates to try before a release, and tests it |

## Building an image

Everything runs in Docker: Docker Desktop on Windows and macOS, Docker
Engine on Linux.

1. Build the image: `image\kali-build-docker\build.cmd build --with-4g` on
   Windows, `image/kali-build-docker/build.sh build --with-4g` on Linux and
   macOS. Leave out `--with-4g` for an image without 4G extension support.
   The kernel and the support packages come from the published apt
   repository; see
   [image/kali-build-docker/README.md](image/kali-build-docker/README.md)
   for disk space and options.
2. Write the image to a microSD card, boot the uConsole and run
   `sudo uconsole-check -i` in a terminal. It checks the system,
   then guides you through the tests that need eyes, ears and hands, and
   saves a report in `/var/log/uconsole-check`. Then run
   `sudo apt full-upgrade`, restart, and run it once more.

A new kernel version is built in [kernel/](kernel/), new support packages
in [packages/](packages/), and both are published with [apt/](apt/): first
as candidates, to try on a uConsole, and then released as the files that
were tried.

## Open work

- The window manager runs with XPresent vsync (set by `uconsole-defaults`),
  because Mesa 26.3 does not offer `GLX_EXT_texture_from_pixmap` on the CM4, whose display device has
  no render node (Mesa commit `bfd87ea6`, "loader: Split
  `loader_get_user_preferred_{device,fd}`"). The fix belongs in Mesa; xfwm4
  should also check for the extension before it uses it.
- Kali's `/etc/lightdm/Xsession` runs Debian's scripts in
  `/etc/X11/Xsession.d` without defining `has_option`, which four of them
  call, so a login skips the user's X resources, `~/.xsession` and
  ssh-agent. The fix belongs in Kali.
- The uConsole's own Wi-Fi drops out again and again near some mesh
  routers: its firmware (Kali's nexmon 7.45.206) crashes when the access
  point asks it for a radio measurement (802.11k), which a mesh does to
  move a device to another unit. The driver starts the firmware again, the
  router asks again, and so on, about every 12 seconds. `uconsole-check`
  counts the crashes at every start. The vendor corrected this in later
  firmware ([raspberrypi/linux#3849](https://github.com/raspberrypi/linux/issues/3849)),
  but nexmon's monitor mode exists for no later one. Two things help:
  switching the mesh off for the uConsole in the router; or switching to
  the vendor's firmware, which is installed too and has no monitor mode,
  and then restarting:

  ```
  sudo update-alternatives --set cyfmac43455-sdio.bin /lib/firmware/cypress/cyfmac43455-sdio-minimal.bin
  ```

  Not known yet is whether the driver can switch the measurements off in
  the nexmon firmware, which would keep both.
- Monitor mode on the uConsole's own Wi-Fi works only with wlan0
  disconnected: Kali's nexmon firmware 7.45.206 halts as soon as monitor
  mode comes up while wlan0 is connected (here to a 5 GHz access point,
  80 MHz wide), and the driver restarts it. The fix belongs in Kali's
  `firmware-nexmon`. `uconsole-check`'s guided test disconnects wlan0
  first, and its check says which crashes monitor mode caused.
- Kali's nexmon driver (`brcmfmac-nexmon-dkms`) allows monitor mode on the
  uConsole's own Wi-Fi once per firmware load: its `brcmf_net_mon_attach`
  registers the monitor interface without the destructor that
  `brcmf_net_attach` sets, so a deleted monitor interface stays on the
  driver's list, and it refuses the next one until a restart. The fix
  belongs in Kali; `uconsole-check` warns when monitor mode was used up.
- Kali's Time and Date window (`time-admin`, from `gnome-system-tools`,
  which `kali-desktop-xfce` recommends) knows only `ntpd`: it shows the
  clock as set by hand although `systemd-timesyncd` keeps it synchronised,
  and setting a time zone in it replaces the `/etc/localtime` link with a
  copy, whose zone systemd cannot name. The fix belongs in Kali;
  `uconsole-check` warns about such a copy and gives the command that
  sets the zone again.
- ClockworkPi's 4G helper reports that the modem is off before it is.
- While an encrypted uConsole waits for its passphrase or a security
  key's PIN for more than about 10 seconds, the kernel logs
  `axp20x-battery-power-supply: deferred probe pending`. The battery's
  driver needs the power chip's ADC driver, `axp20x_adc`, and names no
  dependency on it, so the initramfs holds the first without the second.
  The battery and the charger work once the system is up, and the message
  stays off the screen, as cryptsetup's askpass switches the kernel's
  console messages off while it asks. The fix belongs in the kernel: a
  soft dependency in the battery's driver.
