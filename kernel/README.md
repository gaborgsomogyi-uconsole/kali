# uConsole kernel packages

This folder builds the uConsole CM4 kernel as standard Debian packages
from a pinned source tree, patches and configuration:

- `linux-image-<release>` and `linux-headers-<release>`, the kernel and
  its headers;
- `linux-image-uconsole-rpi-v8` and `linux-headers-uconsole-rpi-v8`, meta
  packages that depend on them. Every kernel version is a package of its
  own name, and apt installs a new one as an upgrade only because the meta
  packages depend on it.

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
| Source | [gaborgsomogyi-uconsole/linux](https://github.com/gaborgsomogyi-uconsole/linux), branch `uconsole/rpi-7.3.y` at `2c346496` (Linux 7.3.10) | Raspberry Pi's kernel with the uConsole drivers on top; see [The source branch](#the-source-branch) |
| Configuration | [config/cm4.config](config/cm4.config) | ClockworkPi's configuration for its 6.12.62 kernel, carried over to Linux 6.12.123 and then to this source; see [Configuration](#configuration) |
| Patch 0001 | [patches/0001-builddeb-install-overlay-readme.patch](patches/0001-builddeb-install-overlay-readme.patch) | Adds the overlays' README to the linux-image package. raspi-firmware's hook copies it with the overlays and fails without it. Only the packaging script changes. |
| Patch 0002 | [patches/0002-kbuild-compare-gcc-major-version.patch](patches/0002-kbuild-compare-gcc-major-version.patch) | Before an external module build, compares only the GCC major version with the kernel's. DKMS on the uConsole compiles with Kali's gcc, whose version text differs from the cross compiler's in the program name and in the package revision even for the same release. The kernel and its modules do not change. |
| Patch 0003 | [patches/0003-mkdebian-changelog-date.patch](patches/0003-mkdebian-changelog-date.patch) | Dates the packages' changelog from the source commit instead of the build time, so the same inputs give the same packages. Only the packaging script changes. |
| Patch 0004 | [patches/0004-mkdebian-breaks.patch](patches/0004-mkdebian-breaks.patch) | Gives the linux-image and linux-headers packages a `Breaks` field from the build. Only the packaging script changes. |
| Patch 0005 | [patches/0005-kbuild-compare-pahole-version-with-btf.patch](patches/0005-kbuild-compare-pahole-version-with-btf.patch) | Before an external module build, compares pahole's version with the kernel's only where modules get BTF, the one thing a module build runs pahole for. This kernel has no BTF and a uConsole has no pahole, so without the patch DKMS warns for every module about a program its build never runs. The kernel and its modules do not change. |
| Breaks | `brcmfmac-nexmon-dkms (<< 6.12.5+uconsole1)` | Kali's nexmon Wi-Fi driver does not build for Linux 7.3; the uConsole's build of it, [../packages/brcmfmac-nexmon-dkms](../packages/brcmfmac-nexmon-dkms), does. DKMS builds it when the kernel is configured, and a failed build leaves the kernel installed but not configured. With the `Breaks` field, apt upgrades the driver first. |
| Breaks | `uconsole-encrypt (<< 1.6)` | Before 1.6, its initramfs hook names the modules that Linux 6.12 has for the algorithms of its cipher, Adiantum. Linux 7.3 has other modules for them, which 1.6 finds by the algorithms' names. With `MODULES=dep` or `list` in `initramfs.conf`, where only the hooks choose the crypto modules, the older hook leaves the module for XChaCha12 out of the initramfs, which opening the encrypted system needs. With the `Breaks` field, apt upgrades uconsole-encrypt with the kernel. |
| Release name | `7.3.10-uconsole-rpi-v8` | raspi-firmware takes the flavour from the part after `-rpi-` |
| Compiler | Kali rolling's GCC cross compiler for arm64 (GCC 16) | DKMS on the uConsole builds modules with Kali's gcc, so both use the same GCC major version |
| Maintainer | `Gabor Somogyi <18561820+gaborgsomogyi@users.noreply.github.com>` | Every package names a maintainer, which apt only shows. The GitHub no-reply address keeps a personal mailbox out of the packages, and with the value set here the packages do not depend on who builds them. |

### The source branch

`uconsole/rpi-7.3.y` is Raspberry Pi's
[rpi-7.3.y](https://github.com/raspberrypi/linux/tree/rpi-7.3.y) at
`5dbeae9b` (Linux 7.3.10) with the uConsole series on top. The series
comes from Rex's [ak-rex/rpi-linux](https://github.com/ak-rex/rpi-linux)
`rpi-7.3.y`, the tree ClockworkPi's own kernel is taken from; each of
those commits names its original.

| Commit | What it does |
|---|---|
| ClockworkPi Drivers | The uConsole and DevTerm panel drivers, the OCP8178 backlight driver, the device tree overlays and their defconfig entries |
| backlight: ocp8178: only re-enter 1-wire mode on cold start | Brightness changes no longer blank the screen for a moment |
| overlays: clockworkpi: keep the clockworkpi-uconsole overlay | The uConsole CM4 overlay also under the name `clockworkpi-uconsole`, which the config.txt of existing uConsole systems loads, as in Linux 6.12 |
| overlays: clockworkpi: name the SPI4 chip-select group spi4_cs_pins | The uConsole, uConsole CM4 and DevTerm overlays named their SPI4 chip-select pin group after SPI0's. The firmware then merged it into SPI0's group and left SPI0 pointing at a node that no longer existed: the kernel reported `prop pinctrl-0 index 1 invalid phandle` and SPI0 had no driver |
| power: supply: axp20x: uConsole battery and charger changes | The battery reports its energy and its power; the PMIC gets the uConsole's settings at start; the charger switches the VBUS path off and on at each interrupt. Includes "fix voltage_now cache assignment", so the battery reports its voltage |
| overlays: clockworkpi: describe the battery's voltage curve | Which voltage belongs to which percentage, for the battery of every uConsole and DevTerm; see [The battery's percentage](#the-batterys-percentage) |
| power: supply: axp20x: take the capacity from the battery's voltage | The percentage comes from the voltage and that curve instead of the PMIC's fuel gauge. The driver leaves the fuel gauge alone: it neither writes a capacity to it nor calibrates it |
| overlays: clockworkpi: let the PMIC switch off at 2.9 V | The power chip switches the device off when its output falls below 2.9 V, its default. Rex's overlays for the CM3, CM4 and CM4S have 3.3 V, which a short peak of the load reaches at 10 percent, before the desktop shuts the system down |
| watchdog: bcm2835_wdt: power off through the PMIC first | After a shutdown the power chip switches the device off. Linux 7.2 and later halt the processor before the power chip is told to do that, and a uConsole stays under power: the screen is dark, the power light is on and the battery drains |

Rex's branch has changes the series leaves out:

- In "ClockworkPi Drivers", the copies of `drivers/mfd/axp20x.c`,
  `axp20x_ac_power.c` and `axp20x_battery.c`: they are older versions of
  those files and would undo Linux 7.3 changes to them, among them AXP323
  support, the AXP717 Type-C registers and thermistor switch, IIO scaling
  and keeping the other power-off control bits. The series makes only the
  uConsole changes to the battery and charger drivers, as their own
  commit.
- In "ClockworkPi Drivers", the v4l2loopback driver: a virtual video
  device, not uConsole hardware.
- "mfd: axp20x: preserve CHGLED bit on power-off" and "Update: axp20x
  Drivers": Linux 7.3 has the same fix for every AXP variant ("mfd:
  axp20x: Preserve other control bits when powering off"), and the second
  adapts Rex's older copies to Linux 7.3.
- "Added: Cardputer Zero Drivers" and the bq27220 changes: other devices.

### The battery's percentage

The percentage comes from the battery's voltage, which falls as the
battery empties. The device tree has the voltage curve of 18650 cells: 21
voltages from 4.17 V for 100 percent to 3.50 V for 0 percent. The curve
holds for a battery at rest, and under load the voltage is lower. So the
driver first adds what the load takes away: the current times the
battery's internal resistance, which it works out from how the voltage
follows the load. The kernel's own `adc-battery-helper` does all of this.

It works with any pair of 4.2 V 18650 cells, whatever their capacity, and
needs no calibration. The power chip has a fuel gauge of its own, which
counts the charge, but its percentage is right only for a battery whose
capacity it knows.

What to expect:

- The percentage is an estimate. The cells that the curve is made from are
  up to 7 percent off it, and other cells, above all cold or worn ones, can
  be further off: the pair it was tried with shows up to 13 percent more
  than it has left. The percentage can move by a few percent when the load
  changes a lot, and it settles within four minutes.
- The desktop shuts the system down at 2 percent, which is UPower's
  setting. That comes before the power chip switches the uConsole off,
  which it does when its own output is below 2.9 V for half a millisecond:
  at 2 percent that takes a peak of about 3.3 A, and the uConsole CM4
  usually takes 0.7 to 0.9 A.
- The energy, and with it the remaining time, is the percentage of two
  3350 mAh cells. For other cells, set `energy_full_design_uwh` of the
  `clockworkpi-custom-battery` overlay in config.txt.

This shows what the driver works with; `voltage_ocv` is the voltage that
it looks up in the curve:

```
grep . /sys/class/power_supply/axp20x-battery/{capacity,voltage_ocv,voltage_now,current_now}
```

The curve and its sources are in `clockworkpi-battery.dtsi`, next to the
overlays in the source branch, and in the commit that adds it.

### Configuration

[config/cm4.config](config/cm4.config) started as the configuration of
ClockworkPi's `uconsole-kernel-cm4-rpi` 6.12.62 package (its
`/boot/config-6.12.62-v8+`; the package matched the SHA-256 in
ClockworkPi's apt index, `dc22c215...f774`). `make olddefconfig` carried
it over to Linux 6.12.123 and GCC 16. Apart from `LOCALVERSION`, which the
build sets, and what the compiler reports about itself, that changed:

- Three new arm64 errata workarounds are on, as their defaults have it:
  `ARM64_ERRATUM_2738461` and `ARM64_ERRATUM_3821522` (activity monitor
  counters on Cortex-A715, A720, A725, Neoverse N3 and C1-Pro) and
  `ARM64_ERRATUM_4118414` (TLB invalidation on Cortex-A76, A78, X1 and
  later cores, CVE-2025-10263). Each is applied only on an affected core,
  and the CM4's Cortex-A72 is none of them. The first two bring the
  shared `ARM64_WORKAROUND_BROKEN_AMU_*` code with them.
- `RELR` is on: the kernel stores its relocations in the packed RELR
  format, which the newer linker supports.
- New drivers and debug options are off: `MAXLINEAR_86110_PHY`,
  `TOUCHSCREEN_ILITEK_V3`, `DRM_PANEL_ILITEK_IL79600A`,
  `SND_BCM2708_SOC_HIFIBERRY_STUDIO_DAC8X`, `SND_SOC_NAU8325`,
  `DEBUG_NET_SMALL_RTNL`, and `FTRACE_SORT_STARTUP_TEST`, a self-test of
  the ftrace function table that arm64 sorts at build time in this source.
- Options GCC 16 makes available stay as they were: stack variables are
  not initialised (`INIT_STACK_NONE`, where GCC 16 would default to
  `INIT_STACK_ALL_ZERO`), and `SHADOW_CALL_STACK` and `KCOV` are off.
- The rest are symbols without a prompt, which the source sets by itself:
  two were renamed (`GENERIC_PTDUMP` to `ARCH_HAS_PTDUMP`,
  `HAVE_FUNCTION_GRAPH_RETVAL` to `HAVE_FUNCTION_GRAPH_FREGS`), and
  `HAVE_BUILDTIME_MCOUNT_SORT`, `BUILDTIME_MCOUNT_SORT`,
  `GENERIC_IRQ_KEXEC_CLEAR_VM_FORWARD` and `HAVE_ARCH_GET_SECUREBOOT` are
  on. Two options that were off no longer
  exist: Linux 6.12.y removed the `SATA_INIC162X` driver, which corrupts
  data, and the `WARN_ALL_UNSEEDED_RANDOM` debug option.

`make olddefconfig` then carried that configuration to Linux 7.3.10, with
`NETFILTER_XTABLES_LEGACY` on. Linux 7.3 builds the legacy iptables,
ip6tables, arptables and ebtables modules only with that option, which
is off by default; with it they stay modules, as in 6.12. Apart from
that:

- 117 options that were set no longer exist. Among them: the amateur
  radio subsystem with AX.25 (`HAMRADIO`, `AX25`, `NETROM`, `ROSE`,
  `MKISS`, `6PACK`, `BPQETHER`, `YAM`, `BAYCOM_SER_*`), which Linux 7.3
  no longer has; ReiserFS and bcachefs; `PROC_SYSCTL`, which is no
  longer an option; `SCHED_DEBUG`; and the arm64 crypto options, whose
  code is now library code (`CRYPTO_LIB_*_ARCH`).
- Some modules are now built in, because a built-in option selects them:
  among them `IPV6`, `NETFILTER_NETLINK`, `FB_BACKLIGHT`, `MULTIPLEXER`
  and the AES, SHA-1, SHA-512, CBC and CMAC crypto code.
- Off because nothing selects them any more: the DRM TTM and VRAM
  helpers and `LZ4HC_COMPRESS`; and `PINCTRL_BCM2712`, now part of the
  Broadcom STB pin controllers, for the Raspberry Pi 5's SoC.
- 152 new options are on, most of them symbols without a prompt and new
  arm64 errata workarounds, each applied only on an affected core; the
  new drivers are off. `VIDEO_V4L2_LOOPBACK`, in the source branch, is
  off.
- `ADC_BATTERY_HELPER` is a module, because the source branch's battery
  driver selects it.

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
| `linux-image-uconsole-rpi-v8_<version>_arm64.deb` | Meta package that depends on this kernel |
| `linux-headers-uconsole-rpi-v8_<version>_arm64.deb` | Meta package that depends on these headers |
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
  the uConsole panel, backlight and battery modules; the kernel image
  reports the expected release; and the package changelog ends with the
  maintainer and the source commit's date.
- The linux-headers package holds a complete build tree
  (`Makefile`, `Module.symvers`, `include/config/auto.conf`, generated
  headers), the
  `/lib/modules/<release>/build` link to it, and arm64 builds of the helper
  programs DKMS runs on the uConsole.
- The linux-image and linux-headers packages carry `KERNEL_BREAKS` as
  their `Breaks` field, and the meta packages have none.
- Each meta package depends on exactly the kernel or headers package of
  the build.
- Every package names `KERNEL_MAINTAINER` as its maintainer, and every
  file in every package carries the source commit's date, so the packages
  do not depend on when the source tree was checked out.
- An external module build accepts Kali's native gcc and a GCC 16 of
  another revision without a word about the compiler, and warns that the
  compiler differs for a GCC 15.
- An external module build says nothing about pahole without one, as on a
  uConsole, or with one of another version than the build's. For a kernel
  whose modules get BTF it still warns that pahole's version differs.
- The overlays apply as `OVERLAY_CHECKS` in [source.env](source.env) lists
  them: the uConsole CM4 as the image's config.txt sets it up, and each
  ClockworkPi overlay on the device tree it is made for. Each combination
  is merged with dtmerge, Raspberry Pi's overlay merge tool, built from
  Raspberry Pi's utilities at `RPI_UTILS_COMMIT`, and every `pinctrl-N`
  reference in the result must name an existing node. The kernel reports
  a reference without a node as `invalid phandle` and leaves that device
  without a driver. The result must also have a battery with everything
  that the percentage from the voltage needs, and a voltage curve that
  falls from 100 to 0 percent; without that the driver shows the power
  chip's own percentage. And the power chip must switch off at 2.9 V.
  [check-overlays.sh](check-overlays.sh) does this; it takes any
  linux-image package and lists every combination that fails.

## Testing the power-off

A shutdown ends with an order to the power chip to cut the power. When the
processor halts before it gives that order, the uConsole stays under power:
the screen is dark, the light of the power button is on, and the battery
drains. The test in [power-off-test](power-off-test) starts the kernel of a
linux-image package on an emulated Raspberry Pi 3 with the uConsole's power
chip, gives the commands `poweroff` and `halt`, and looks at what the chip
is told. It needs Docker and no uConsole. From the repository root:

```
docker build -t uconsole-power-off-test kernel/power-off-test
docker run --rm --network none -v "${PWD}/kernel/out:/out:ro" uconsole-power-off-test /out/linux-image-7.3.10-uconsole-rpi-v8_7.3.10-6_arm64.deb
```

It takes less than a minute and ends with PASS or FAIL. The build does not
run it: run it on every new kernel. 7.3.10-3 fails, 7.3.10-6 passes.
Whether the real chip obeys shows on the uConsole only: the light goes out
by itself.

At a power-off the kernel calls what is registered for it by priority, and
among equals the first to register comes first. Since Linux 7.2 the
processor's halt has the same priority as the power chip's driver. The halt
belongs to the watchdog's driver, which is built into the kernel; the power
chip's driver waits for the driver of its bus, a module, and always comes
second. The source branch gives the halt a lower priority, so it comes
last, as it did up to Linux 7.1.

## Changing the kernel

Edit [source.env](source.env): the source repository and commit, the
patch list and the configuration file. To rebuild the same kernel
version, raise `KERNEL_PKG_REVISION` so the new packages upgrade the old
ones.

To move to a newer Raspberry Pi kernel, put the series on the new head of
`rpi-7.3.y` with `git cherry-pick`, and compare the uConsole files (the
`clockworkpi-*` overlays, `drivers/gpu/drm/panel`,
`drivers/video/backlight`, `drivers/power/supply/axp20x_*` and
`drivers/mfd/axp20x.c`) with Rex's branch: they differ only where the new
base changed them. Then run `make olddefconfig` on `config/cm4.config`
and review what changes before pinning it.

A newer kernel can change interfaces that DKMS modules use. The image
build installs the kernel into Kali's release image, whose DKMS modules
are as old as that release, and stops when one of them does not build.
Find the first version of that module in Kali's archive that builds for
the new kernel and name the older ones in `KERNEL_BREAKS`, so apt
upgrades the module before it installs the kernel, on the uConsole as in
the image build.

The kernel is built with the GCC major version of Kali's gcc. When Kali
moves to a new major version, DKMS on the uConsole builds modules with it
and warns that the compiler differs, and the image build stops on that
warning: rebuild the kernel with the new compiler. The headers package
doesn't pin a compiler, as Kali's own kernel pins `gcc-12`: Kali rolling
drops old GCC versions (it no longer has `gcc-12`), and once one is gone,
a headers package that depends on it can only be installed where that
compiler already is.
