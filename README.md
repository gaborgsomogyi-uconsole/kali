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
own kernels, and the image is built with those.

## What is where

| Folder | What it does |
|---|---|
| [kernel/](kernel/) | Builds the kernel packages from a pinned source, patches and configuration, and checks them |
| [image/](image/) | Turns the official Kali image into the uConsole image with those packages, checks the result, and publishes releases |
| [apt/](apt/) | Makes the signed apt repository from which a uConsole installs and upgrades the kernel packages, and tests it |
| [hw-test/](hw-test/) | What to check on the uConsole itself, and a script that records the running system for comparing two images |

## Building an image

Everything runs in Docker: Docker Desktop on Windows and macOS, Docker
Engine on Linux.

1. Build the kernel packages: `kernel\build.cmd` on Windows,
   `kernel/build.sh` on Linux and macOS. They go to `kernel/out/`.
2. Build the image: `image\kali-build-docker\build.cmd build --with-4g` on
   Windows, `image/kali-build-docker/build.sh build --with-4g` on Linux and
   macOS. Leave out `--with-4g` for an image without 4G extension support.
   See [image/kali-build-docker/README.md](image/kali-build-docker/README.md)
   for disk space and options.
3. Write the image to a microSD card, boot the uConsole and go through
   [hw-test/CHECKLIST.md](hw-test/CHECKLIST.md).

## Open work

- Speaker and headphone switching: ClockworkPi's `clockworkpi-audio`
  service is not installed. It drives GPIO 10 and 11 with `pinctrl`, which
  no Kali package provides.
- 4G extension: the `uconsole-4g-cm4` helper switches the modem on and off
  with `pinctrl` too, so it can't work on Kali as it is.
- Kernel updates through apt: the signed repository that [apt/](apt/)
  makes is published at https://gaborgsomogyi-uconsole.github.io/apt, and
  a uConsole moves over to it with one package. The image build still
  installs the kernel packages from local files; installing them from the
  repository is the next step.
