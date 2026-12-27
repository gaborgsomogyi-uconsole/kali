# Building the uConsole CM4 Kali image with Docker

[`../kali-build-cm4.sh`](../kali-build-cm4.sh) turns the official Kali Linux
Raspberry Pi arm64 image into a uConsole CM4 image. It upgrades every
package to Kali rolling's current version, so the image is tested as a
uConsole runs it after its first full upgrade; the upgrade may replace
packages that were installed only as dependencies, but the build stops
before it removes one installed for its own sake. Before that upgrade it
sets the apt preferences that keep Kali's kernels and Kali's own nexmon
Wi-Fi driver package away. It replaces Kali's kernels
with the uConsole kernel from its signed apt repository
([`../../apt`](../../apt)), installs the support packages `pinctrl`,
`brcmfmac-nexmon-dkms`, `uconsole-audio`, `uconsole-check`,
`uconsole-defaults`, `uconsole-encrypt` and `uconsole-wifi-firmware` from there,
adds the hardware overlays, sets the screen rotation and, with
`--with-4g`, adds support for the 4G extension. `uconsole-defaults` sets
the desktop's defaults for the uConsole without changing Kali's own
files: the window manager's vsync method is XPresent, because with Mesa
26.3 its default GLX method aborts on the CM4 and leaves the desktop
without a window manager, the screen saver does not start by itself, and
the screen does not go dark or dim; and NetworkManager leaves USB Wi-Fi
adapters alone, for monitor mode and packet injection. The build also
changes what Kali's
image does not get right on a uConsole:

- eth0 is left to NetworkManager, instead of ifupdown, which waited about
  30 seconds for a cable at every start;
- config.txt leaves SPI0 off, whose pins the uConsole uses for its screen,
  backlight and sound;
- Kali's unpackaged `pinctrl` in `/usr/local/bin` goes, so services and
  shells run the package's;
- `triggerhappy` goes: its service is off in Kali's image, but its udev
  rule logged an error for every input device;
- `/etc/uconsole-image` records where the system comes from, for
  `uconsole-check`'s reports.

The
repository's keyring package has to carry exactly the key in
`apt/keyring/signing-key.asc`; it stays installed, so apt on the uConsole
upgrades the kernel from the repository. When the kernel packages
name an older version of an installed package as incompatible (their
`Breaks` field, as they do Kali's nexmon Wi-Fi driver), that package is
upgraded along with the kernel, the driver to the uConsole repository's;
the build stops if it would have to be removed instead. It then checks
that every support package is installed in the repository's version, that
raspi-firmware installed that kernel into `/boot/firmware`, that
reinstalling raspi-firmware works, that every DKMS module is built for
the kernel, that `uconsole-check --static` finds every installed part as
it should be, and that the compressed image decompresses to exactly the
image. It needs a Linux host. The wrappers in this folder run the
same script inside a Docker container, so the build works on Windows,
macOS and Linux alike and needs nothing on the host besides Docker.

## Quick start

The kernel and the support packages come from the published apt
repository, so nothing has to be built first. To build the image with
packages from folders instead, for example an unpublished kernel from
`kernel/out`, add `--kernel-debs` with that folder; the support packages
then come from `packages/out`, or from the folder `--support-debs` names,
and the image gets no apt source for them.

| Host | Command (from the repo root) |
|---|---|
| Windows (Docker Desktop) | `image\kali-build-docker\build.cmd build --with-4g` |
| macOS (Docker Desktop) | `image/kali-build-docker/build.sh build --with-4g` |
| Linux (Docker Engine) | `image/kali-build-docker/build.sh build --with-4g` |
| Linux, without Docker | `sudo image/kali-build-cm4.sh build --kernel-repo apt --with-4g` |

Leave out `--with-4g` for an image without 4G extension support. The result
is `kali-linux-<version>-uconsole-cm4-arm64[-4g].img` plus a bzip2-compressed
`.img.bz2` copy, ready to flash:

```
bzip2 -dk kali-linux-<version>-uconsole-cm4-arm64-4g.img.bz2
sudo dd if=kali-linux-<version>-uconsole-cm4-arm64-4g.img of=/dev/sdX bs=4M status=progress
```

On Windows, flash the `.img` with a tool such as Raspberry Pi Imager or
balenaEtcher instead of `dd`. On the uConsole, `sudo uconsole-check -i`
checks the system and guides through the tests that need a person.

Run `build.cmd --help` or `build.sh --help` for every option. `build.cmd` is
a shortcut for `build.ps1` that works without changing the PowerShell
execution policy.

## Where the files go and how much disk it takes

The download and the finished image are stored in one **workdir** on your
own disk. The default is `image/kali-build-work` in this repo (ignored by
git). Pick another folder, for example on a bigger drive, with
`--workdir`:

```
build.cmd build --with-4g --workdir E:\kali-build
```

| File in the workdir | Size (measured with Kali 2026.2) | Lifetime |
|---|---|---|
| `kali-linux-<version>-raspberry-pi-arm64.img.xz` | 3.3 GB | Downloaded once, reused by later builds (delete it any time) |
| `kali-linux-<version>-uconsole-cm4-arm64[-4g].img` | 15.9 GB | Replaced by the next build of the same config |
| `kali-linux-<version>-uconsole-cm4-arm64[-4g].img.bz2` | 4.6 GB | Replaced by the next build of the same config |
| `kali-linux-<version>-uconsole-cm4-arm64[-4g].info` and `.log` | small | The build info (sources, kernel, every installed package) and the full build log |
| `uconsole-4g-util-cm4_<version>_arm64.deb` | small | Downloaded once for `--with-4g`, checked against its pinned SHA-256 |

The image is made in a **working image** of 23.9 GB, the 15.3 GB Kali
image plus 8 GiB of build headroom (`--extra-size`). The build mounts it
through loop devices and shrinks it to the finished image at the end.
Where it is built depends on the Docker host:

- **Docker Desktop** (Windows, macOS): in the Docker volume
  `uconsole-kali-build`, inside Docker's own disk. The finished `.img` and
  `.img.bz2` are then moved to the workdir and compared with the
  originals. A folder shared from the host can't hold the working image:
  with Docker Desktop on Windows, resizing a filesystem on a loop device
  over a file in a shared folder corrupts that filesystem. A build needs
  about 24 GB free in Docker's disk while it runs, and about 24 GB in the
  workdir for the download and the finished files. A successful build
  leaves nothing in the volume but an empty mount point.
- **Docker Engine on Linux**: in the workdir itself, with a `mnt/` folder
  there as its mount point. The workdir needs about **28 GB free** at the
  peak, download included.

Either way about 24 GB stays in the workdir (download, `.img` and
`.img.bz2`), and each extra config (with and without `--with-4g`) adds
another 20.5 GB of results. The script checks for the space before it
starts the heavy part and stops with a message if there isn't enough. On
Linux filesystems such as ext4, Docker's volume included, the empty space
inside the working image isn't stored, so the real peak there is lower.

Docker's own storage holds the build container image
(`uconsole-kali-builder`, 207 MB) and, with Docker Desktop, the
`uconsole-kali-build` volume. A build that fails leaves its working image
in the volume until the next build replaces it. Remove them with
`docker image rm uconsole-kali-builder` and
`docker volume rm uconsole-kali-build`.

## Publishing a release on GitHub

Once a build is done, `release.cmd` (Windows) or `release.sh` (Linux,
macOS) uploads every finished image in the workdir as a GitHub release:

```
release.cmd --tag kali-2026.3-uconsole-1 --dry-run   # prepare and show, upload nothing
release.cmd --tag kali-2026.3-uconsole-1             # create a draft release
```

- **Draft first.** Without `--publish` the release is a draft: check it on
  GitHub, then press publish there.
- **Tied to the sources.** Each build writes a `.info` file next to its
  image with the commit it came from, the base image and the installed
  packages. The release tag points at that commit. The script refuses
  images built with uncommitted changes, images from different commits, and
  a commit that isn't pushed to GitHub yet.
- **Checked before upload.** The `.bz2` has to decompress to exactly the
  `.img`: the SHA-256 of both, each read on its own, have to agree, and
  that checksum of the `.img` goes into `SHA256SUMS`. Without a `.bz2`
  the script makes one first. The parts of a split `.bz2`, read back from
  the disk, have to join into it again.
- **GitHub's 2 GiB file limit.** An `.img.bz2` over 2 GiB is uploaded in
  2000 MiB parts numbered `.001`, `.002`, ... On Windows, 7-Zip opens the
  `.001` file and extracts the `.img` from all parts in one go; on Linux
  `cat` joins them.
- **Release notes.** The generated notes say what the image holds (the
  day its packages were upgraded to, the kernel version, the support
  packages, the apt repository it keeps as a source), the microSD card size it needs, the steps for Windows and for
  Linux, and, for an image with `uconsole-check`, the command that checks
  the uConsole after its first start; they link the open work in this
  repository's README at the release's commit.
- **Needs** the GitHub CLI (`gh`), logged in with `gh auth login`, and
  Docker for compressing and splitting. The parts and notes go to
  `release/<tag>/` in the workdir and can be deleted after uploading.

Run `release.cmd --help` or `release.sh --help` for every option.

## How it works

1. `build.*` builds the `uconsole-kali-builder` image from the
   [Dockerfile](Dockerfile): Debian with the disk and compression tools the
   script uses.
2. It runs that image as a **privileged** container. Privileged mode is
   required: the build attaches the Kali image as loop devices, mounts its
   partitions and chroots into them, and none of that is allowed in a normal
   container.
3. The workdir is mounted at `/work` in the container, the repo's `apt`
   folder at `/apt` (with `--kernel-debs`, the kernel package folder at
   `/kernel-debs` and the support package folder at `/support-debs`
   instead), read-only, and the repo's
   `kali-build-cm4.sh` at `/src`. With Docker Desktop the `uconsole-kali-build` volume is
   mounted at `/build`, where the working image is built. Editing the
   script needs no image rebuild.
4. The chroot steps run arm64 programs from the Kali image. On an arm64
   host (Apple Silicon Mac, arm64 Linux) they run natively. On an x86 host
   they run under qemu emulation; a full build takes about 9 minutes on
   an x86 Windows PC:
   - Docker Desktop (Windows, Intel Mac) has the emulation set up already.
   - Docker Engine on x86 Linux needs it registered once per boot:
     `docker run --privileged --rm tonistiigi/binfmt --install arm64`.
     The build checks for it and prints this command if it's missing.
5. DKMS compiles Kali's nexmon Wi-Fi driver for the uConsole kernel inside
   the chroot. Under emulation each compiler job needs up to about
   380 MiB, so the build runs one job per 512 MiB of memory available in
   the Docker VM, and the step is faster with more memory. Docker Desktop's
   memory limit is in its Settings, under Resources.

## Troubleshooting

- **The build waits right after it starts**: Docker Desktop may ask
  whether it may share the workdir, the `apt` folder (or the package
  folders) and the script with the container; answer yes. It keeps the approved folders in
  its settings.
- **"Not enough free space"**: the message names the folder. For the
  workdir, point `--workdir` at a drive with more room. For Docker's volume
  (`/build`), free space in Docker's disk, for example by removing unused
  images and volumes.
- **"No arm64 (aarch64) binfmt handler"**: run the `tonistiigi/binfmt`
  command above, then the build again.
- **Run from Git Bash on Windows**: use `build.cmd` or `build.ps1`. Git
  Bash rewrites the Docker volume paths that `build.sh` passes.
- **"Downloading failed 5 times"**: a Kali mirror kept refusing a package.
  Kali's redirector sends each download to one of its mirrors, and when
  one turns the build away, the build tries again a minute later, five
  times in all. Run the build again later.
- **Interrupted build**: just run it again. The download is saved under a
  `.part` name until it's complete, so a partial one is never used, and
  the working image always starts fresh from the download.
