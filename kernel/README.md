# uConsole kernel packages

This folder builds the uConsole CM4 kernel as two standard Debian
packages, `linux-image-<release>` and `linux-headers-<release>`, from a
pinned source tree, patches and configuration.

The release name ends in `-rpi-v8`, so on Kali (and Raspberry Pi OS)
raspi-firmware's kernel hook installs it like any Raspberry Pi kernel: it
copies the kernel to `/boot/firmware/kernel8.img`, and the initramfs,
device trees and overlays next to it. No other package's files are
deleted or edited. The headers package lets DKMS build modules for the
kernel on the uConsole, for example Kali's nexmon Wi-Fi driver.

## What gets built

Everything is set in [source.env](source.env).

| Setting | Value | Why |
|---|---|---|
| Source | [cuu/ClockworkPi-linux](https://github.com/cuu/ClockworkPi-linux) at `03436f41` (Linux 6.12.62) | The source ClockworkPi's uConsole repository names for its 6.12.62 kernel (`Code/patch/cm4/20260414/README.md`), and the head of that branch |
| Configuration | [config/cm4.config](config/cm4.config) | The configuration that package ships as `/boot/config-6.12.62-v8+`, unchanged. The package it was taken from matches the SHA-256 in ClockworkPi's apt index (`dc22c215...f774`). |
| Patch 0001 | [patches/0001-remove-unused-panel-locals.patch](patches/0001-remove-unused-panel-locals.patch) | Removes five unused local variables from the panel driver, which the compiler warns about. No change in behaviour. |
| Patch 0002 | [patches/0002-builddeb-install-overlay-readme.patch](patches/0002-builddeb-install-overlay-readme.patch) | Adds the overlays' README to the linux-image package. raspi-firmware's hook copies it with the overlays and fails without it. Only the packaging script changes. |
| Release name | `6.12.62-uconsole-rpi-v8` | raspi-firmware takes the flavour from the part after `-rpi-` |
| Compiler | Ubuntu 22.04's GCC 11 cross compiler | The configuration was generated with Ubuntu 22.04's GCC 11.3 |

The kernel and its modules come from the same source and configuration
as ClockworkPi's `uconsole-kernel-cm4-rpi` 6.12.62 package; what differs
is the packaging and the release name.

## Building

Needs Docker: Docker Desktop on Windows and macOS, Docker Engine on Linux.

| Host | Command (from the repository root) |
|---|---|
| Windows | `kernel\build.cmd` |
| Linux, macOS | `kernel/build.sh` |

Docker Desktop may ask whether it may share the `kernel` folder and the
output folder with the container; the build waits until you answer yes.

The packages go to `kernel/out/` (or the folder given with `--out`):

| File | What it is |
|---|---|
| `linux-image-<release>_<version>_arm64.deb` | Kernel, modules, device trees and overlays |
| `linux-headers-<release>_<version>_arm64.deb` | Headers and build tools for external modules (DKMS) |
| `linux-libc-dev_<version>_arm64.deb` | Userspace headers; not installed on the uConsole |
| `BUILDINFO` | Source, patches and configuration with checksums, compiler, and the packages' checksums |
| `SHA256SUMS` | Checksums of the packages |
| `build.log` | The full build log |
| `config.diff` | Every configuration value that differs from `config/cm4.config` |
| `warnings.txt` | Every warning or error line of the build log, for review |

The build runs one compiler job per CPU, limited to about one job per
350 MiB of memory available in the Docker VM; set the environment variable
`JOBS` to choose the number yourself. Docker Desktop's memory limit is in
its Settings, under Resources.

The kernel source and build tree live in the Docker volume
`uconsole-kernel-build`, on a Linux filesystem: the kernel source has file
names that differ only in case, which a Windows folder can't hold. The
source is downloaded once (only the pinned commit) and reused; every build
starts from a clean copy of it. Remove the volume with
`docker volume rm uconsole-kernel-build`.

## What the build checks

The build stops with an error when one of these fails:

- The final configuration differs from `config/cm4.config` only in
  `LOCALVERSION` and in values the compiler reports about itself
  (`config.diff` lists them).
- The kernel release is exactly the kernel version plus
  `KERNEL_LOCALVERSION`, without the `+` that a source tree off a release
  tag would add.
- The linux-image package holds the kernel, its configuration, the CM4
  device tree, the overlays with their README (including
  `clockworkpi-uconsole`, `vc4-kms-v3d-pi4`, `audremap` and `dwc2`), and
  the uConsole panel, backlight and battery modules; and the kernel image
  reports the expected release.
- The linux-headers package holds a complete build tree
  (`Makefile`, `Module.symvers`, `include/config/auto.conf`, generated
  headers), the
  `/lib/modules/<release>/build` link to it, and arm64 builds of the helper
  programs DKMS runs on the uConsole.

## Changing the kernel

Edit [source.env](source.env): the source repository and commit, the
patch list and the configuration file. To rebuild the same kernel
version, raise `KERNEL_PKG_REVISION` so the new packages upgrade the old
ones.

## Open work

### The kernel and its modules are built with different compilers

The kernel is built with Ubuntu 22.04's GCC 11, while DKMS on the
uConsole builds external modules, such as Kali's nexmon Wi-Fi driver,
with Kali's default `gcc` (GCC 16). The kernel's Makefile compares the
two compilers' full version strings, so every DKMS module build prints:

```
warning: the compiler differs from the one used to build the kernel
```

Mixing compilers is a real problem when the kernel uses GCC plugins or
structure layout randomization. This configuration uses neither, and
apart from this warning the nexmon module builds cleanly.

The next kernel version changes the build in two ways:

- The kernel is built in a Kali rolling container with Kali's arm64 cross
  compiler (`gcc-aarch64-linux-gnu`), so the kernel and DKMS use the same
  GCC major version.
- A patch makes the Makefile's check compare only the GCC major version.
  The full strings can't stay equal: they hold the program name, which
  has the cross prefix only on the build host, and the Debian package
  revision, which changes with every gcc update on the uConsole.

Kali pins the compiler instead: the Raspberry Pi kernel in its 2026.3
image was built with `gcc-12`, its headers package depends on `gcc-12`
and makes DKMS build with it, and a Debian patch turns the check off
(`DEBIAN_KERNEL_NO_CC_VERSION_CHECK`). Whether our headers package
should pin the compiler the same way is decided with the change.

### Package changelog date

The kernel's packaging script (`scripts/package/mkdebian`) writes the
build time into the packages' `changelog.Debian.gz`, so two builds of the
same source differ in that file and nowhere else. A one-line patch that
takes the date from `SOURCE_DATE_EPOCH`, which `build-kernel.sh` sets to
the source commit's date, removes the difference. It goes in with the
next kernel version, which needs a new build anyway.
