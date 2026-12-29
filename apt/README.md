# The uConsole apt repository

This folder makes the signed apt repository from which a uConsole installs
and upgrades the uConsole kernel, built in [`../kernel`](../kernel), and
the support packages `pinctrl`, `brcmfmac-nexmon-dkms`, `uconsole-audio`,
`uconsole-check`, `uconsole-defaults`, `uconsole-encrypt` and
`uconsole-wifi-firmware`, built in [`../packages`](../packages). A uConsole is set up for the repository with
one package; from then on `apt upgrade` brings each new kernel version.

The repository has two lists. `kali` is the released one, which every
uConsole installs and upgrades from. `kali-proposed` holds the candidates:
packages that are built and not released yet, to be tried on a uConsole
first. apt takes a candidate only when it is asked to, and a candidate is
released as the very file that was tried: nothing is built again in
between.

The repository is published at `https://gaborgsomogyi-uconsole.github.io/apt`,
the GitHub Pages of
[gaborgsomogyi-uconsole/apt](https://github.com/gaborgsomogyi-uconsole/apt).

## Using it on a uConsole

```
curl -fLO https://gaborgsomogyi-uconsole.github.io/apt/gaborgsomogyi-uconsole-archive-keyring.deb
sudo apt install ./gaborgsomogyi-uconsole-archive-keyring.deb
sudo apt update
sudo apt install linux-image-uconsole-rpi-v8 linux-headers-uconsole-rpi-v8 pinctrl brcmfmac-nexmon-dkms uconsole-audio uconsole-check uconsole-defaults uconsole-encrypt uconsole-wifi-firmware
```

Images built with [`../image`](../image) have this done already. The first
package, the keyring package, installs the key that signs the repository
as `/usr/share/keyrings/gaborgsomogyi-uconsole-archive-keyring.gpg` and
the repository's apt source entry as
`/etc/apt/sources.list.d/gaborgsomogyi-uconsole.sources`. The two meta
packages then bring the newest kernel and its headers. Later, `apt
upgrade` and `apt full-upgrade` install each new kernel; `apt-get upgrade`
keeps a new kernel version back, as it installs no new packages. `pinctrl`
switches the uConsole's GPIO lines, `uconsole-audio` switches the sound
between the speaker and the headphones, `uconsole-check` checks that the
uConsole works, by itself after every apt run, `uconsole-defaults` sets
the desktop's defaults for the uConsole, `uconsole-encrypt` encrypts the
system in place when asked, and `uconsole-wifi-firmware` is the program of
the Wi-Fi chip; see [`../packages`](../packages).

### Trying a candidate

One package switches the candidates' list on:

```
sudo apt install gaborgsomogyi-uconsole-proposed
sudo apt update
```

It installs the list's apt source entry as
`/etc/apt/sources.list.d/gaborgsomogyi-uconsole-proposed.sources`. From
then on apt knows the candidates and takes none by itself: the list's
Release file says `NotAutomatic: yes`, which gives its packages the
priority 1, below that of every installed package (`apt_preferences(5)`),
so `apt upgrade` and `apt full-upgrade` leave them alone, also when a
newer candidate of an installed candidate comes. `apt-cache policy
<package>` shows a candidate with that priority. A candidate comes when it
is asked for with the list's name:

```
sudo apt install -t kali-proposed uconsole-encrypt uconsole-check
```

Name every package to try in one command, with `-t kali-proposed`: apt
then takes what they need from the same list. The other form,
`apt install <package>/kali-proposed`, takes that one package from the
list and nothing else, and where the candidate breaks the installed
version of another package, apt removes that package instead of upgrading
it.

A kernel comes by its two meta packages, and runs after a restart:

```
sudo apt install -t kali-proposed linux-image-uconsole-rpi-v8 linux-headers-uconsole-rpi-v8
```

When the candidate is released, the uConsole has nothing to do: the
released file is the one that it has. When the candidate is withdrawn, the
uConsole keeps it until it is told otherwise:
`sudo apt install <package>=<released version>`, for every candidate in
one command, goes back. `sudo apt purge gaborgsomogyi-uconsole-proposed`
switches the list off.

For a kernel that command names four packages, the two meta packages and
the two that they bring. From a candidate 7.3.10-6 to the released
7.3.10-3, followed by a restart, it is:

```
sudo apt install linux-image-uconsole-rpi-v8=7.3.10-3 linux-headers-uconsole-rpi-v8=7.3.10-3 linux-image-7.3.10-uconsole-rpi-v8=7.3.10-3 linux-headers-7.3.10-uconsole-rpi-v8=7.3.10-3
```

This is the way back between two revisions of one kernel version. A
candidate with a new kernel version has none that is tested, see
[Open work](#open-work).

After the release of 7.3.10-6 the repository has the meta packages of that
revision only, and each asks for exactly its kernel. The way back to
7.3.10-3 therefore removes the two meta packages, which apt says before it
starts, and a hold keeps the next upgrade from bringing 7.3.10-6 again. A
restart follows:

```
sudo apt install linux-image-7.3.10-uconsole-rpi-v8=7.3.10-3 linux-headers-7.3.10-uconsole-rpi-v8=7.3.10-3
sudo apt-mark hold linux-image-7.3.10-uconsole-rpi-v8 linux-headers-7.3.10-uconsole-rpi-v8
```

Until the uConsole goes forward again, `uconsole-check` reports that the
meta package is missing and that kernel updates do not arrive. The way
forward is `sudo apt-mark unhold` with the same two names, and then:

```
sudo apt install linux-image-uconsole-rpi-v8 linux-headers-uconsole-rpi-v8
```

## What the repository holds

| Packages | Which versions |
|---|---|
| `linux-image-<release>`, `linux-headers-<release>` | The newest two kernel versions (`REPO_KEEP_KERNELS`), so the one before stays installable |
| `linux-image-uconsole-rpi-v8`, `linux-headers-uconsole-rpi-v8` | The newest |
| `pinctrl`, `brcmfmac-nexmon-dkms`, `uconsole-audio`, `uconsole-check`, `uconsole-defaults`, `uconsole-encrypt`, `uconsole-wifi-firmware` | The newest |
| `gaborgsomogyi-uconsole-archive-keyring`, `gaborgsomogyi-uconsole-proposed` | The newest |

That is the released list. The candidates' list holds the packages that
are published and not released: a newer version of a package above, a
newer kernel with its meta packages, or a support package that is new. It
is empty between two releases.

`linux-libc-dev`, which the kernel build makes too, stays out: Kali has
its own package of that name, and ours would compete with it.

`REPO_KERNEL_PACKAGES` in [repo.env](repo.env) names the meta packages a
uConsole installs from the repository, and `REPO_SUPPORT_PACKAGES` the
support packages; the image build installs both. repo.env also sets the
repository's identity: its URL, and the Release fields Origin
`gaborgsomogyi-uconsole`, Label `uConsole`, Suite and Codename `kali`,
Component `main` and Architectures `arm64`. apt on a device records the
Origin, Label and Codename and asks before it accepts different ones, so
these do not change. The candidates' list has the same Origin and Label,
and `kali-proposed` as its Suite and Codename.

The published files:

| Path | What it is |
|---|---|
| `dists/kali/InRelease` | The released list's Release, signed |
| `dists/kali/Release`, `dists/kali/Release.gpg` | That Release, and its signature apart |
| `dists/kali/main/binary-arm64/Packages` (also `.gz`, `.xz`) | The released list's package index |
| `dists/kali-proposed/...` | The same three for the candidates' list |
| `pool/main/*.deb` | The released packages |
| `pool/proposed/*.deb` | The candidates |
| `published.sha256` | Every package file that the repository ever held, with its SHA256 |
| `gaborgsomogyi-uconsole-archive-keyring.deb` | The keyring package under a name without version, for the first download |
| `signing-key.asc` | The public key |
| `index.html` | A page with the commands above, for the packages that are released, and the key's fingerprint |
| `.gitattributes` | Tells git to keep every file as it is in every checkout |

A package version stands for one file, for good. apt tells packages apart
by name and version alone: of two files with one version it takes the
second for the first, or, where a control field differs, puts the second
in place of the first without a word. `published.sha256` is the
repository's memory of that: a command stops when a file comes again with
other content, also when its candidate was withdrawn in between. A changed
package needs a new version.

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
  A command signs only with the secret key that belongs to it.

## Releasing a package

A package gets to the uConsoles in two steps. It is published as a
candidate and tried on a uConsole. Then the published file is released.
Between the two nothing is built: what was tried is what everybody gets,
and a build that would come out differently on another machine or another
day cannot get in between. The released list gets a package in no other
way. The tool's own two packages are the exception: it makes the keyring
package and the package that switches the candidates' list on itself, and
puts them into the released list when they are not there.

Needs Docker, as the kernel build does. Docker Desktop may ask whether it
may share this folder, the key folder and the image's folder with the
container; the command waits until you answer yes.

| Step | Windows | Linux, macOS |
|---|---|---|
| Once: make the signing key | `apt\repo.cmd keygen` | `apt/repo.sh keygen` |
| Copy the published repository | `git clone --depth 1 -c core.autocrlf=false https://github.com/gaborgsomogyi-uconsole/apt.git apt\out\published` | the same, with `apt/out/published` |
| Rehearse with a throwaway key | `apt\repo.cmd test --previous apt\out\published`, then `apt\repo.cmd upgrade-test --image <image>` | `apt/repo.sh test --previous apt/out/published`, then `apt/repo.sh upgrade-test --image <image>` |
| Put the new packages of `kernel/out` and `packages/out` into the candidates' list, and sign it | `apt\repo.cmd propose --previous apt\out\published` | `apt/repo.sh propose --previous apt/out/published` |
| Check the signed repository | `apt\repo.cmd test --site apt\out\site --step propose --previous apt\out\published` | `apt/repo.sh test --site apt/out/site --step propose --previous apt/out/published` |
| Try it on a uConsole image | `apt\repo.cmd upgrade-test --image <image> --site apt\out\site` | `apt/repo.sh upgrade-test --image <image> --site apt/out/site` |
| Publish it | the commands below, in Git Bash | the commands below |
| Try the candidates on a uConsole | [Trying a candidate](#trying-a-candidate) | the same |
| Copy the published repository again, release its candidates, and sign | `apt\repo.cmd release --previous apt\out\published` | `apt/repo.sh release --previous apt/out/published` |
| Check, try on an image, and publish, as above | with `--step release` | with `--step release` |
| Upgrade a uConsole image from the published repository | `apt\repo.cmd upgrade-test --image <image> --site apt\out\site --published` | `apt/repo.sh upgrade-test --image <image> --site apt/out/site --published` |

A candidate that fails does not get released. `withdraw`, in place of
`release`, empties the candidates' list, with `--step withdraw` for the
check; or `propose` puts the next version in its place. A uConsole that
installed the failed candidate keeps it until it installs another version.

The commands that sign ask for the passphrase, so they run in a terminal:
`keygen`, `propose`, `release`, `withdraw`, and `build`, which makes the
first repository where none is published yet.

`propose` takes the kernel packages from `kernel/out` (`--packages` names
another folder) and the support packages from `packages/out`
(`--support-packages`), and writes the repository to `apt/out/site`. The
candidates are the packages there that are not released: a package of the
released list has to come as the same file, any other has to be newer
than the released version of its name, and a kernel has to be one that
the released list would keep. The released list stays the published one,
file for file, with its signature: a uConsole that does not use the
candidates' list sees no change. `release` and `withdraw` read no build
folder: `release` takes the candidates' files from the copy of the
published repository, and the released list then keeps the newest two
kernel versions and the newest version of every other package.

The copy of the published repository has to be what is published, as the
commands take its files as they are, so they check its signatures and
checksums first, before they sign anything. git must not convert line
endings in it: the option in the clone command above sees to that, and so
does the `.gitattributes` file that the repository carries.

`upgrade-test` needs a uConsole image as the image build makes it: a
released image, which has the meta packages of its release, or an image
from before the repository. Its kernel is the released one or an older
one. The test attaches the image read-only and works in an overlay in the
image build's Docker volume, so the image stays as it is.

Publishing replaces the `main` branch of the `apt` repository with one
commit that holds `apt/out/site`, so the repository holds only what is
published; GitHub Pages serves it about a minute later. The commit
message names what is released and what is a candidate, and the commits of
this repository that the packages and the repository were made from.
`core.autocrlf false` keeps every file as it was signed. The push goes
through only while the published repository is still the copy that the
command worked on:

```
git init -b main apt/out/publish
cp -a apt/out/site/. apt/out/publish/
cd apt/out/publish
git config core.autocrlf false
git add -A
git commit -m "Candidates: <packages and versions>"
git push --force-with-lease=main:$(git -C ../published rev-parse HEAD) https://github.com/gaborgsomogyi-uconsole/apt.git main
```

## What the tests check

`test` runs `keygen` and the commands in a terminal of their own, the way
a person runs them, with a throwaway key and passphrase, and stops when
one of these fails.

On the repository that `build` makes of the packages given:

- `keygen` leaves a key folder that holds a key as it is, and `build`
  refuses a key folder without the secret key of the public key it
  publishes.
- Each list's Release has the fields of `repo.env`, the candidates' also
  `NotAutomatic: yes`, and the size and SHA256 of every index file it
  lists.
- Each index lists every package file of its list's folder once, with its
  size and SHA256, and no other file; the released packages are those of
  `kernel/out` without `linux-libc-dev`, those of `packages/out`, and the
  tool's own two.
- The keyring package holds the public key and the apt source entry, the
  other one the candidates' source entry and a dependency on the keyring
  package; neither holds anything else, and both mark their entry as a
  configuration file.
- `published.sha256` names every package file with its SHA256, each name
  once.
- The web page's command names the meta packages and the support packages
  of the released list, and no other package: with a name that apt does
  not find, it would install nothing.
- `InRelease` and `Release.gpg` of both lists carry valid signatures of
  the key, checked with gpg.
- apt, with sqv as on the uConsole, accepts the repository from a web
  server with the keyring package's key, offers the meta and support
  packages in the pool's versions, and downloads packages identical to the
  pool's. It knows no candidate without the entry of the candidates' list.
  With it, each candidate has the priority 1 and the released version
  stays apt's choice, and what apt downloads with `-t kali-proposed` is
  the candidate's file.
- apt refuses either list when its index changed after signing, when
  another key signed its Release, and when the Release has no signature,
  and refuses a package changed after signing.

Then on stand-in packages, the way of a package through the two lists:

- `build` of three kernel versions releases the newest two.
- `propose` of a newer kernel and of two support packages, of which the
  first breaks the old version of the second: these are the candidates,
  an older kernel that is given with them is not, the released list's
  files and signature are the ones of before, and only the candidates'
  list is signed.
- apt on a uConsole with the released packages and the candidates' list
  switched on: `upgrade` and `full-upgrade` plan nothing; `install -t
  kali-proposed` of the first support package plans it together with the
  second, and of the meta packages together with the new kernel.
- `release`: the released list has the candidates as the published files,
  no longer the oldest kernel version, and no candidate is left. A
  uConsole that had installed the candidates has nothing to do, another
  one upgrades to them.
- `withdraw`, in place of `release`: the candidates' list is empty, the
  released list is the one of before, and the ledger keeps the candidates.
  A uConsole that had installed two of them keeps them, and goes back to
  the released versions when asked. The same files can be proposed again;
  the same version with other content cannot.
- `propose` of a newer version of a candidate, in place of `release`: the
  candidates' list holds the newer version and the other candidates as the
  files they were, the released list keeps its files and signature, and
  the ledger keeps the version that left. A uConsole that had installed
  the candidates keeps that version until it asks for the list's packages
  again.
- A newer version of one of the tool's own packages takes the place of the
  published one in the released list, which is then signed again.
- A support package that is new, on a repository from before `repo.env`
  named it: `propose` makes it a candidate, which apt knows from the
  candidates' list alone, `release` brings it into the released list, and
  `withdraw` leaves it in no list.
- `propose` on a published repository from before the candidates' list,
  with one list and no ledger: it gets the candidates' list, the package
  that switches that list on, and the ledger, and keeps every package it
  holds.
- The commands refuse: `build` where a repository is published; `propose`,
  `release` and `withdraw` without the published repository, or with a
  copy of it whose index has other line endings, whose package file is
  not the index's, whose Release or InRelease another key signed, or
  whose InRelease is not its Release; `propose` of
  nothing new, of a version older than the released one, of a released
  version with other content, and of two unreleased versions of one
  package; `release` and `withdraw` without a candidate.
- The site check stops on a repository that is not what its step is to
  leave: a released file or a candidate that is not the file it was made
  from, a released package that was no candidate, a released list that
  changed where the step leaves it, candidates left after a release, a
  kept list with other files than the published ones, a ledger that lost a
  line, a candidates' list without `NotAutomatic`, a package file that no
  index names, a first repository or a release without a support package
  that `repo.env` names, and a web page whose command names a package
  that is not released.

With `--previous` naming the copy of the published repository, `test` also
makes the repository that `upgrade-test` then uses: the published packages
as the released ones and the packages given as candidates, signed with the
throwaway key.

`test --site` with `--step` runs the file and apt checks on a repository
that the step made, against `keyring/signing-key.asc`, the packages given,
and the copy of the published repository that `--previous` names: every
package file has to be the file it was made from, and a list that holds
what is published has to have the published files.

`upgrade-test` installs the keyring package in a chroot of the image and
checks that apt accepts the repository and takes the meta packages from
it. It then checks the kernel upgrade as a uConsole sees it: from the meta
packages of an earlier release, `apt upgrade` and `apt full-upgrade`
install the new kernel, together with the repository's version of each
installed package that the new kernel breaks, and `apt-get upgrade` keeps
a new kernel version back and installs a new revision; installing the meta
packages installs it without removing any package; an image that has the
released kernel has nothing to upgrade; DKMS has every module for the
kernel, built without a warning about the compiler or pahole; `apt
autoremove` leaves the old kernel installed; where uconsole-encrypt is
installed, an initramfs built with only the modules that the hooks ask for
(`MODULES=list`) gives modprobe, for the old and for the new kernel, a
module for every algorithm of its cipher that the kernel has one for; and
`/boot/firmware` holds the new kernel after the install, after an old
kernel of another version is purged and after raspi-firmware is
reinstalled. A released image has the meta packages of its release; on an
image without them, stand-ins take their place for the `apt upgrade`
checks. Then it installs the support packages from the repository, without
removing any package, and checks that `/usr/bin/pinctrl` belongs to the
`pinctrl` package and that `systemctl` reports `uconsole-audio.service` as
enabled. Where the repository has candidates of installed packages, it
installs the package that switches their list on, and checks that `apt
full-upgrade` leaves those packages alone, that `apt install -t
kali-proposed` installs the candidates, new support packages among them,
and removes no package, that going back to the released versions works,
and that the candidates install once more. After each step
`/boot/firmware` has to hold the kernel, device tree and overlay files of
the installed kernel package, and DKMS every module for it. For a kernel
candidate it also checks that asking for the two meta packages alone
brings all four. Where uconsole-wifi-firmware is installed, the name by
which the driver asks for a CM4's firmware has to lead to its file, and to
firmware-nexmon's while the package is removed. Where uconsole-defaults
has the apt preference that keeps Kali's own nexmon Wi-Fi driver package
away, it gives apt a local archive with the Release fields of Kali's,
which holds a stand-in with a higher version than the repository's
package. With the preference apt refuses that version and those of Kali's
real archive, and nothing else, and `apt full-upgrade` leaves the package
alone; without it `apt full-upgrade` installs the stand-in; and
`uconsole-check` names the higher version in both cases.
Where uconsole-encrypt can unlock with a security key, it builds the
initramfs of a system with one, for which a stand-in tells
uconsole-encrypt's hook of a key, and checks in the unpacked initramfs
that `fido2-token` runs, that cryptsetup, asked to open a LUKS2 volume
with a key's token, loads systemd's plugin and libfido2 and finds no key
plugged in, and that uconsole-encrypt's script lists both of two keys
that are added: Kali's packages of the day have to fit the hook and the
script. With `--published`, it gets the keyring package from the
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
- `dpkg: warning: downgrading <package> (<candidate's version>) to
  (<released version>)`, where the test goes back from the candidates to
  the released versions: that step installs the older version on purpose.
- `dpkg: warning: ... directory '/lib/modules/6.12.62-uconsole-rpi-v8' not
  empty`, when the old kernel of an image from before the repository is
  purged: the 6.12.62 package was built with an older kmod and lacks the
  `modules.weakdep` file that depmod on Kali writes, so that file stays.
  The packages from 6.12.123 on include it.

## Open work

- Publishing has no command of its own: it is the git commands above.
- A candidate with a new kernel version, such as 7.3.11, has no tested way
  back. `upgrade-test` goes through the candidates' list with support
  packages and with a new revision of the released kernel, whose packages
  have the same names. The packages of a new version have other names and
  are installed next to the released kernel's: `/boot/firmware` then holds
  the new kernel, which the test does not expect. And going back takes
  more than the older version of a package: raspi-firmware's hook puts a
  kernel on the boot partition when it is installed, and puts none back
  when a newer one is removed.
- Extending the key before it expires, and replacing it if it is lost or
  leaked, have no command yet. Extending means a new expiry on the key and
  the subkey, the public key exported again into `keyring/signing-key.asc`,
  a higher `KEYRING_VERSION`, and a new release, so devices get the new
  expiry through the keyring package.
