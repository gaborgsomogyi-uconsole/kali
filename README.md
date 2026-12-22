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
own kernels. Two programs the uConsole needs and Kali lacks are packaged
alongside: `pinctrl`, Raspberry Pi's tool that switches the GPIO lines,
through which the uConsole switches its speaker amplifier and the power of
its 4G extension, and `uconsole-audio`, which switches the sound between
the speaker and the headphone jack. All of them are published in a signed
apt repository, from which the image gets them and the uConsole later gets
new versions.

## What is where

| Folder | What it does |
|---|---|
| [kernel/](kernel/) | Builds the kernel packages from a pinned source, patches and configuration, and checks them |
| [packages/](packages/) | Builds the support packages, `pinctrl` and `uconsole-audio`, and checks them |
| [image/](image/) | Turns the official Kali image into the uConsole image with those packages, checks the result, and publishes releases |
| [apt/](apt/) | Makes the signed apt repository from which a uConsole installs and upgrades the kernel and support packages, and tests it |
| [hw-test/](hw-test/) | What to check on the uConsole itself, and a script that records the running system for comparing two images |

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
2. Write the image to a microSD card, boot the uConsole and go through
   [hw-test/CHECKLIST.md](hw-test/CHECKLIST.md).

A new kernel version is built in [kernel/](kernel/), new support packages
in [packages/](packages/), and both are published with [apt/](apt/).

## Open work

- Speaker and headphone switching, and switching the 4G extension's modem
  on and off: `pinctrl` and `uconsole-audio` are in the image, but neither
  has been tried on a uConsole yet ([hw-test/CHECKLIST.md](hw-test/CHECKLIST.md)).
