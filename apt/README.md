# The uConsole apt repository

This folder makes the signed apt repository from which a uConsole installs
and upgrades the uConsole kernel, built in [`../kernel`](../kernel), and
the support packages `pinctrl`, `brcmfmac-nexmon-dkms`, `uconsole-audio`,
`uconsole-check`, `uconsole-defaults` and `uconsole-encrypt`, built in [`../packages`](../packages). A uConsole is set up for the repository with
one package; from then on `apt upgrade` brings each new kernel version.

The repository is published at `https://gaborgsomogyi-uconsole.github.io/apt`,
the GitHub Pages of
[gaborgsomogyi-uconsole/apt](https://github.com/gaborgsomogyi-uconsole/apt).

## Using it on a uConsole

```
curl -fLO https://gaborgsomogyi-uconsole.github.io/apt/gaborgsomogyi-uconsole-archive-keyring.deb
sudo apt install ./gaborgsomogyi-uconsole-archive-keyring.deb
sudo apt update
sudo apt install linux-image-uconsole-rpi-v8 linux-headers-uconsole-rpi-v8 pinctrl brcmfmac-nexmon-dkms uconsole-audio uconsole-check uconsole-defaults uconsole-encrypt
```

Images built with [`../image`](../image) have this done already. The
first package, the keyring package, installs the key that signs the
repository as `/usr/share/keyrings/gaborgsomogyi-uconsole-archive-keyring.gpg`
and the repository's apt source entry as
`/etc/apt/sources.list.d/gaborgsomogyi-uconsole.sources`. The two meta
packages then bring the newest kernel and its headers. Later, `apt upgrade`
and `apt full-upgrade` install each new kernel version; `apt-get upgrade`
keeps it back, as it installs no new packages. `pinctrl` switches the
uConsole's GPIO lines, `uconsole-audio` switches the sound between the
speaker and the headphones, `uconsole-check` checks that the uConsole
works, by itself after every apt run, `uconsole-defaults` sets the
desktop's defaults for the uConsole, and `uconsole-encrypt` encrypts the
system in place when asked; see [`../packages`](../packages).

## What the repository holds

| Packages | Which versions |
|---|---|
| `linux-image-<release>`, `linux-headers-<release>` | The newest two kernel versions (`REPO_KEEP_KERNELS`), so the one before stays installable |
| `linux-image-uconsole-rpi-v8`, `linux-headers-uconsole-rpi-v8` | The newest |
| `pinctrl`, `uconsole-audio`, `uconsole-check`, `uconsole-defaults`, `uconsole-encrypt` | The newest |
| `gaborgsomogyi-uconsole-archive-keyring` | The newest |

`linux-libc-dev`, which the kernel build makes too, stays out: Kali has
its own package of that name, and ours would compete with it.

`REPO_KERNEL_PACKAGES` in [repo.env](repo.env) names the meta packages a
uConsole installs from the repository, and `REPO_SUPPORT_PACKAGES` the
support packages; the image build installs both. repo.env also sets the
repository's identity: its URL, and the Release fields Origin
`gaborgsomogyi-uconsole`, Label `uConsole`, Suite and Codename `kali`,
Component `main` and Architectures `arm64`. apt on a device records the
Origin, Label and Codename and asks before it accepts different ones, so
these do not change.

The published files:

| Path | What it is |
|---|---|
| `dists/kali/InRelease` | The Release, signed |
| `dists/kali/Release`, `dists/kali/Release.gpg` | The Release, and its signature apart |
| `dists/kali/main/binary-arm64/Packages` (also `.gz`, `.xz`) | The package index |
| `pool/main/*.deb` | The packages |
| `gaborgsomogyi-uconsole-archive-keyring.deb` | The keyring package under a name without version, for the first download |
| `signing-key.asc` | The public key |
| `index.html` | A page with the commands above and the key's fingerprint |

## The signing key

The key is an ed25519 OpenPGP key that only certifies, with an ed25519
subkey that signs the repository. Both expire after three years
(`KEY_EXPIRE`). Its user ID names the repository and a GitHub no-reply
address.

| | Fingerprint | Expires |
|---|---|---|
| Key | `5F9C CE50 F71E DDF1 C63C 68D6 3807 B3A1 1823 5D31` | 2029-12-20 |
| Signing subkey | `07DA AD53 5011 AFE2 9CF5 269F FF89 99AA 4C3E C828` | 2029-12-20 |

Whoever has the key and its passphrase can sign packages that every
uConsole using the repository installs as root. So the secret key lives
only in the key folder on the computer that signs:
`%USERPROFILE%\.uconsole-apt-key` on Windows, `~/.uconsole-apt-key` on
Linux and macOS, outside the repositories and the Docker volumes. The
folder holds the secret key, protected by the passphrase, and
`openpgp-revocs.d/<fingerprint>.rev`, a certificate that revokes the key.

- Copy the key folder to offline storage, and keep the passphrase apart
  from it, for example in a password manager. Without the folder no
  release can be signed that a uConsole accepts.
- The public key is [keyring/signing-key.asc](keyring/signing-key.asc).
  `build` signs only with the secret key that belongs to it.

## Making a release

Needs Docker, as the kernel build does. Docker Desktop may ask whether it
may share this folder, the key folder and the image's folder with the
container; the command waits until you answer yes.

| Step | Windows | Linux, macOS |
|---|---|---|
| Once: make the signing key | `apt\repo.cmd keygen` | `apt/repo.sh keygen` |
| Check the tool | `apt\repo.cmd test` | `apt/repo.sh test` |
| Copy the published repository | `git clone --depth 1 https://github.com/gaborgsomogyi-uconsole/apt.git apt\out\published` | the same, with `apt/out/published` |
| Assemble and sign the repository from `kernel/out` and `packages/out` | `apt\repo.cmd build --previous apt\out\published` | `apt/repo.sh build --previous apt/out/published` |
| Check the signed repository | `apt\repo.cmd test --site apt\out\site --previous apt\out\published` | `apt/repo.sh test --site apt/out/site --previous apt/out/published` |
| Upgrade a uConsole image from it | `apt\repo.cmd upgrade-test --image <image> --site apt\out\site` | `apt/repo.sh upgrade-test --image <image> --site apt/out/site` |
| Publish it | the commands below, in Git Bash | the commands below |
| Upgrade a uConsole image from the published repository | `apt\repo.cmd upgrade-test --image <image> --site apt\out\site --published` | `apt/repo.sh upgrade-test --image <image> --site apt/out/site --published` |

`keygen` and `build` ask for the passphrase, so they run in a terminal.
`build` takes the kernel packages from `kernel/out` (`--packages` names
another folder) and the support packages from `packages/out`
(`--support-packages`), and writes the repository to `apt/out/site`. With
`--previous` naming a copy of the published repository, build keeps its
earlier kernel version. The same package version with other content stops
the build: a rebuild of a kernel version needs a new package revision
(`KERNEL_PKG_REVISION` in [../kernel/source.env](../kernel/source.env)).

`upgrade-test` needs a uConsole image as the image build makes it, with an
older uConsole kernel: a released image, which has the meta packages of
its release, or an image from before the repository. It attaches the image
read-only and works in an overlay in the image build's Docker volume, so
the image stays as it is.

Publishing replaces the `main` branch of the `apt` repository with one
commit that holds `apt/out/site`, so the repository holds only what is
published; GitHub Pages serves it about a minute later. The commit
message names the kernel release and package version, and the commits of
this repository that the packages and the repository were made from.
`core.autocrlf false` keeps every file as it was signed:

```
git init -b main apt/out/publish
cp -a apt/out/site/. apt/out/publish/
cd apt/out/publish
git config core.autocrlf false
git add -A
git commit -m "Kernel <release>, package version <version>"
git push --force https://github.com/gaborgsomogyi-uconsole/apt.git main
```

## What the tests check

`test` runs `keygen` and `build` in a terminal of their own, the way a
person runs them, with a throwaway key and passphrase, and stops when one
of these fails:

- `keygen` leaves a key folder that holds a key as it is, and `build`
  refuses a key folder without the secret key of the public key it
  publishes.
- The Release has the fields of `repo.env`, and the size and SHA256 of
  every index file it lists.
- The index lists every package file in the pool once, with its size and
  SHA256, and no other file; the packages are those of `kernel/out`
  without `linux-libc-dev`, those of `packages/out`, and the keyring
  package.
- The keyring package holds the public key and the apt source entry,
  nothing else, and marks the entry as a configuration file.
- `InRelease` and `Release.gpg` carry valid signatures of the key, checked
  with gpg.
- apt, with sqv as on the uConsole, accepts the repository from a web
  server with the keyring package's key, offers the meta and support
  packages in the pool's versions, and downloads packages identical to the
  pool's.
- apt refuses the repository when an index changed after signing, when
  another key signed the Release, and when the Release has no signature,
  and refuses a package changed after signing.
- With two older kernel versions and an older `pinctrl` in the earlier
  repository, the newest two kernel versions stay, and the meta and support
  packages only in the newest version.
- A signed repository that keeps a kernel of an earlier repository passes
  the file checks when that repository is named. They stop when it is not
  named, and when a kept package is not that repository's file.

`test --site` runs the file and apt checks on a built repository, against
`keyring/signing-key.asc`. With `--previous` naming the copy of the
published repository that `build` got, it expects the kernel packages that
build kept from it, and checks that they are the published files.

`upgrade-test` installs the keyring package in a chroot of the image and
checks that apt accepts the repository and takes the meta packages from
it. It then checks the kernel upgrade as a uConsole sees it: from the meta
packages of an earlier release, `apt upgrade` and `apt full-upgrade`
install the new kernel, together with the repository's version of each
installed package that the new kernel breaks, and `apt-get upgrade` keeps
it back; installing the meta packages installs it without removing any
package; DKMS builds every module for it without a warning about the
compiler or pahole; `apt autoremove` leaves the old kernel installed;
where uconsole-encrypt is installed, an initramfs built with only the
modules that the hooks ask for (`MODULES=list`) gives modprobe, for the
old and for the new kernel, a module for every algorithm of its cipher
that the kernel has one for; and `/boot/firmware` holds the new kernel
after the install, after the old kernel is purged and after raspi-firmware
is reinstalled. A released image has the meta packages of its release; on
an image without them, stand-ins take their place for the `apt upgrade`
checks. Then it installs the support packages from the repository, without
removing any package, and checks that `/usr/bin/pinctrl` belongs to the
`pinctrl` package and that `systemctl` reports `uconsole-audio.service` as
enabled. Where uconsole-encrypt can unlock with a security key, it builds
the initramfs of a system with one, for which a stand-in tells
uconsole-encrypt's hook of a key, and checks in the unpacked initramfs
that `fido2-token` runs, and that cryptsetup, asked to open a LUKS2
volume with a key's token, loads systemd's plugin and libfido2 and finds
no key plugged in: Kali's packages of the day have to fit the hook. With
`--published`, it gets the keyring package from the
published repository, as a uConsole does, checks that it is the file of
the copy that `--site` names, and installs the kernel from the published
repository.

These messages in the `upgrade-test` log come from the test, not from the
packages:

- `cryptsetup: ERROR: Couldn't resolve device overlay` and
  `cryptsetup: WARNING: Couldn't determine root device`, while the
  initramfs is written: the chroot's root is an overlay, which
  cryptsetup's initramfs hook cannot trace to a disk. On the uConsole, and
  in the image build, the root is a partition, and the hook is silent.
- `W: plymouth: not including drm modules since MODULES=list`, while the
  test builds an initramfs with only the modules that the hooks ask for:
  with that setting plymouth's hook adds no display driver.
  uconsole-encrypt's hook adds the uConsole's display driver, panel and
  backlight itself.
- `dpkg: warning: ... directory '/lib/modules/6.12.62-uconsole-rpi-v8' not
  empty`, when the old kernel of an image from before the repository is
  purged: the 6.12.62 package was built with an older kmod and lacks the
  `modules.weakdep` file that depmod on Kali writes, so that file stays.
  The packages from 6.12.123 on include it.

## Open work

- Publishing has no command of its own: it is the git commands above.
- Extending the key before it expires, and replacing it if it is lost or
  leaked, have no command yet. Extending means a new expiry on the key and
  the subkey, the public key exported again into `keyring/signing-key.asc`,
  a higher `KEYRING_VERSION`, and a new release, so devices get the new
  expiry through the keyring package.
