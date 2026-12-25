#!/usr/bin/python3
"""Tests for the uconsole-encrypt command.

Each test builds a test system: a folder with a uConsole's files under
root/, stand-in commands under bin/, and system.conf with the user id. The
stand-ins answer with the outputs of a uConsole CM4 running Kali, from
state.json; update-initramfs "builds" the initramfs from the files under
root/: the request of --start goes in when it exists, and on an encrypted
system cryptroot's crypttab gets the entries of /etc/crypttab, as the real
hooks do. lsinitramfs and unmkinitramfs show what it built. Every test
states the exit code, the output, the files after the command and the
commands it ran, exactly. The files under /sys and the kernel's files
under /usr/lib/modules are the system's own, which the command only reads.

Usage: run-tests.py <uconsole-encrypt program>
"""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile

PROGRAM = os.path.abspath(sys.argv[1])
FS_UUID = "79e77285-c1a0-4ef5-a977-69766f63cb99"
PARTUUID = "31a490c7-02"
CMDLINE = ("console=serial0,115200 console=tty1 root=PARTUUID=31a490c7-02 rootfstype=ext4 fsck.repair=yes "
           "rootwait net.ifnames=0 ds=nocloud\n")
CMDLINE_NEW = (f"console=serial0,115200 console=tty1 root=UUID={FS_UUID} rootfstype=ext4 fsck.repair=yes "
               "rootwait net.ifnames=0 ds=nocloud fbcon=rotate:1\n")
CRYPTTAB = "# <target name>\t<source device>\t\t<key file>\t<options>\n"
REQUEST = (f"DEVICE=/dev/mmcblk0p2\nSOURCE=PARTUUID={PARTUUID}\nFS_UUID={FS_UUID}\nNAME=root_crypt\n"
           "CIPHER=xchacha12,aes-adiantum-plain64\nKEY_SIZE=256\nSECTOR_SIZE=4096\n")
RELEASE = "6.12.123-uconsole-rpi-v8"
MODULES = f"usr/lib/modules/{RELEASE}/kernel/"
# The files of a uConsole's initramfs that uconsole-encrypt looks for. Linux
# 6.12 has two modules for each algorithm that Adiantum is made of.
INITRAMFS = {
    "script": "scripts/local-top/uconsole-encrypt",
    "cryptsetup": "usr/sbin/cryptsetup",
    "askpass": "usr/lib/cryptsetup/askpass",
    "resize2fs": "usr/sbin/resize2fs",
    "dumpe2fs": "usr/sbin/dumpe2fs",
    "dm-crypt": MODULES + "drivers/md/dm-crypt.ko.xz",
    "adiantum": MODULES + "crypto/adiantum.ko.xz",
    "chacha-neon": MODULES + "arch/arm64/crypto/chacha-neon.ko.xz",
    "chacha-generic": MODULES + "crypto/chacha_generic.ko.xz",
    "aes-arm64": MODULES + "arch/arm64/crypto/aes-arm64.ko.xz",
    "aes-generic": MODULES + "crypto/aes_generic.ko.xz",
    "nhpoly1305-neon": MODULES + "arch/arm64/crypto/nhpoly1305-neon.ko.xz",
    "nhpoly1305": MODULES + "crypto/nhpoly1305.ko.xz",
    "vc4": MODULES + "drivers/gpu/drm/vc4/vc4.ko.xz",
    "panel": MODULES + "drivers/gpu/drm/panel/panel-cwu50.ko.xz",
    "backlight": MODULES + "drivers/video/backlight/ocp8178_bl.ko.xz",
}
# What modules.alias of the uConsole's kernel 6.12.123 says of Adiantum and
# its algorithms, between two of its other lines.
ALIASES = """# Aliases extracted from modules themselves.
alias crypto-xchacha12-neon chacha_neon
alias crypto-xchacha12 chacha_neon
alias crypto-nhpoly1305-neon nhpoly1305_neon
alias crypto-nhpoly1305 nhpoly1305_neon
alias crypto-aes aes_arm64
alias crypto-adiantum adiantum
alias crypto-nhpoly1305-generic nhpoly1305
alias crypto-nhpoly1305 nhpoly1305
alias crypto-aes-generic aes_generic
alias crypto-aes aes_generic
alias crypto-xchacha12-generic chacha_generic
alias crypto-xchacha12 chacha_generic
alias of:N*T*Ccw,cwu50C* panel_cwu50
"""
# The same of its kernel 7.3.10, which has one module for XChaCha12, AES
# built in, and NHPoly1305 in a library that Adiantum's module depends on.
RELEASE_73 = "7.3.10-uconsole-rpi-v8"
MODULES_73 = f"usr/lib/modules/{RELEASE_73}/kernel/"
ALIASES_73 = """# Aliases extracted from modules themselves.
alias crypto-adiantum adiantum
alias crypto-xchacha12-lib chacha
alias crypto-xchacha12 chacha
alias of:N*T*Ccw,cwu50C* panel_cwu50
"""
INITRAMFS_73 = {
    "script": "scripts/local-top/uconsole-encrypt",
    "cryptsetup": "usr/sbin/cryptsetup",
    "askpass": "usr/lib/cryptsetup/askpass",
    "resize2fs": "usr/sbin/resize2fs",
    "dumpe2fs": "usr/sbin/dumpe2fs",
    "dm-crypt": MODULES_73 + "drivers/md/dm-crypt.ko.xz",
    "adiantum": MODULES_73 + "crypto/adiantum.ko.xz",
    "chacha": MODULES_73 + "crypto/chacha.ko.xz",
    "libnh": MODULES_73 + "lib/crypto/libnh.ko.xz",
    "vc4": MODULES_73 + "drivers/gpu/drm/vc4/vc4.ko.xz",
    "panel": MODULES_73 + "drivers/gpu/drm/panel/panel-cwu50.ko.xz",
    "backlight": MODULES_73 + "drivers/video/backlight/ocp8178_bl.ko.xz",
}
BENCHMARK = """# Tests are approximate using memory only (no storage IO).
#            Algorithm |       Key |      Encryption |      Decryption
xchacha12,aes-adiantum        256b       219.2 MiB/s       219.7 MiB/s
"""
# cryptsetup 2.8.9 on a uConsole encrypted by uconsole-encrypt.
STATUS = """/dev/mapper/root_crypt is active and is in use.
  type:    LUKS2
  cipher:  xchacha12,aes-adiantum-plain64
  keysize: 256 [bits]
  key location: keyring
  device:  /dev/mmcblk0p2
  sector size:  512 [bytes]
  offset:  32768 [512-byte units] (16777216 [bytes])
  size:    124178399 [512-byte units] (63579340288 [bytes])
  mode:    read/write
"""
PLAN = f"""uconsole-encrypt encrypts the uConsole's system, /dev/mmcblk0p2 (63.6 GB), at the next start.

At that start the uConsole asks for a new passphrase twice; from then on it
asks for it at every start. Choose a long one, such as four or five random
words: without it nothing on the uConsole can be read, and nobody can
recover it. Leaving it empty at that start skips the encryption.

The encryption reads and writes the whole partition, about a minute per
GB here, so about 64 minutes, and shows its progress. Keep the charger
connected. If it stops anyway, by a power cut too, the next start continues
it. Back up first what you cannot lose.

The cipher is Adiantum (xchacha12,aes-adiantum-plain64), 219.2 MiB/s on this uConsole. Its sectors are of 512 bytes, as the partition's size is not a multiple of 4096 bytes.

"""
REBUILD = "Rebuilding the initramfs, which takes about a minute.\n"
UPDATE = "update-initramfs -u -k all"

# The stand-in commands. They read state.json and the files under root/.
STUBS = {
    "findmnt": """
fs = state["root"]
print(f'SOURCE="{fs[0]}" FSTYPE="{fs[1]}" UUID="{fs[2]}"')
""",
    "blkid": """
if args == ["-p", "-o", "value", "-s", "PART_ENTRY_UUID", "/dev/mmcblk0p2"]:
    print(state["partuuid"])
else:
    sys.exit(2)
""",
    "df": """
print("      Avail")
print(state["free"])
""",
    "cryptsetup": """
if args[0] == "benchmark":
    if state["benchmark"]:
        sys.stdout.write(BENCHMARK)
    else:
        print("Cipher xchacha12,aes-adiantum-plain64 (with 256 bits key) is not available.")
        sys.exit(1)
elif args[0] == "status":
    if state["encrypted"] and args[1] == "root_crypt":
        sys.stdout.write(STATUS.replace("xchacha12,aes-adiantum-plain64", state["cipher"]))
    else:
        print(f"/dev/mapper/{args[1]} is inactive.")
        sys.exit(4)
elif args[0] == "luksDump":
    if not state["encrypted"]:
        print(f"Device {args[1]} is not a valid LUKS device.")
        sys.exit(1)
    print("LUKS header information\\nVersion:       \\t2")
    if state["in_progress"]:
        print("Requirements:\\tonline-reencrypt-v2 ")
else:
    sys.exit(1)
""",
    "update-initramfs": """
log()
if state["update_fails"]:
    print("E: the hook failed", file=sys.stderr)
    sys.exit(1)
files = [f for k, f in INITRAMFS.items() if k not in state["initramfs_lacks"]]
if os.path.exists(ROOT + "/etc/uconsole-encrypt/request") and "request" not in state["initramfs_lacks"]:
    files.append("etc/uconsole-encrypt/request")
entries = ""
if state["encrypted"] and "cryptroot" not in state["initramfs_lacks"] and os.path.exists(ROOT + "/etc/crypttab"):
    entries = "".join(line for line in open(ROOT + "/etc/crypttab").read().splitlines(True)
                      if line.split()[:1] == ["root_crypt"])
if entries:
    files.append("cryptroot/crypttab")
with open(TEST + "/initramfs.json", "w") as f:
    json.dump({"files": files, "crypttab": entries}, f)
""",
    "lsinitramfs": """
log()
print("\\n".join(json.load(open(TEST + "/initramfs.json"))["files"]))
""",
    "unmkinitramfs": """
log(args[0], "<folder>")
built = json.load(open(TEST + "/initramfs.json"))
if built["crypttab"]:
    os.makedirs(args[1] + "/main/cryptroot")
    open(args[1] + "/main/cryptroot/crypttab", "w").write(built["crypttab"])
""",
}


class TestSystem:
    """A uConsole with an unencrypted system, as before --start."""

    def __init__(self):
        self.files = {
            "/boot/firmware/cmdline.txt": CMDLINE,
            "/etc/crypttab": CRYPTTAB,
            "/sys/class/power_supply/axp22x-ac/online": "1\n",
            "/sys/class/power_supply/axp20x-battery/capacity": "100\n",
            "/sys/class/block/mmcblk0p2/size": "124211167\n",
            f"/usr/lib/modules/{RELEASE}/modules.alias": ALIASES,
            f"/usr/lib/modules/{RELEASE_73}/modules.alias": ALIASES_73,
        }
        self.state = {"root": ["/dev/mmcblk0p2", "ext4", FS_UUID], "partuuid": PARTUUID, "free": 44659187712,
                      "benchmark": True, "encrypted": False, "in_progress": False, "update_fails": False,
                      "initramfs_lacks": [], "cipher": "xchacha12,aes-adiantum-plain64"}
        self.euid = 0
        # The initramfs before the command runs: its files and cryptroot's entries.
        self.initramfs = {"files": list(INITRAMFS.values()), "crypttab": ""}

    def encrypted(self):
        """The system after the encryption, at its first start: the request is still there."""
        self.state["encrypted"] = True
        self.state["root"] = ["/dev/mapper/root_crypt", "ext4", FS_UUID]
        self.files["/boot/firmware/cmdline.txt"] = CMDLINE_NEW
        self.files["/etc/uconsole-encrypt/request"] = REQUEST
        self.files["/etc/uconsole-encrypt/cmdline.txt.before"] = CMDLINE
        return self

    def pending(self):
        """The system after --start, before the restart."""
        self.files["/boot/firmware/cmdline.txt"] = CMDLINE_NEW
        self.files["/etc/uconsole-encrypt/request"] = REQUEST
        self.files["/etc/uconsole-encrypt/cmdline.txt.before"] = CMDLINE
        return self

    def build(self, where):
        root = os.path.join(where, "root")
        for path, text in self.files.items():
            os.makedirs(os.path.dirname(root + path), exist_ok=True)
            with open(root + path, "w", encoding="utf-8") as f:
                f.write(text)
        with open(os.path.join(where, "state.json"), "w") as f:
            json.dump(self.state, f)
        with open(os.path.join(where, "initramfs.json"), "w") as f:
            json.dump(self.initramfs, f)
        open(os.path.join(where, "calls"), "w").close()
        os.makedirs(os.path.join(where, "bin"))
        for name, body in STUBS.items():
            path = os.path.join(where, "bin", name)
            with open(path, "w", encoding="utf-8") as f:
                f.write(f"""#!{sys.executable}
import json, os, sys
TEST = {where!r}
ROOT = TEST + "/root"
INITRAMFS = {INITRAMFS!r}
BENCHMARK = {BENCHMARK!r}
STATUS = {STATUS!r}
args = sys.argv[1:]
state = json.load(open(TEST + "/state.json"))
def log(*shown):
    with open(TEST + "/calls", "a") as f:
        f.write(" ".join([{name!r}] + list(shown or args)) + "\\n")
{body}""")
            os.chmod(path, 0o755)
        with open(os.path.join(where, "system.conf"), "w") as f:
            f.write(f"euid={self.euid}\n")


class Result:
    def __init__(self, rc, out, err, files, modes, calls):
        self.rc, self.out, self.err, self.files, self.modes, self.calls = rc, out, err, files, modes, calls


def run(system, *args, answer=None):
    where = tempfile.mkdtemp(prefix="uconsole-encrypt-test-")
    try:
        system.build(where)
        p = subprocess.run([sys.executable, PROGRAM, "--test-system", where] + list(args), capture_output=True,
                           text=True, timeout=60, input=answer if answer is not None else "")
        root = os.path.join(where, "root")
        files, modes = {}, {}
        for d, _, names in os.walk(root):
            for n in names:
                full = os.path.join(d, n)
                rel = full[len(root):].replace(os.sep, "/")
                if rel.startswith(("/sys/", "/usr/lib/modules/")):
                    continue
                with open(full, encoding="utf-8") as f:
                    files[rel] = f.read()
                modes[rel] = stat.S_IMODE(os.stat(full).st_mode)
        with open(os.path.join(where, "calls"), encoding="utf-8") as f:
            calls = f.read().splitlines()
        return Result(p.returncode, p.stdout, p.stderr, files, modes, calls)
    finally:
        shutil.rmtree(where)


FAILED = []


def case(name, result, rc, out, err, files, calls, modes=None):
    problems = []
    if result.rc != rc:
        problems.append(f"exit code: expected {rc}, got {result.rc}")
    if result.out != out:
        problems.append(f"output:\n--- expected\n{out}--- got\n{result.out}---")
    if result.err != err:
        problems.append(f"errors:\n--- expected\n{err}--- got\n{result.err}---")
    if result.files != files:
        for path in sorted(set(files) | set(result.files)):
            if files.get(path) != result.files.get(path):
                problems.append(f"{path}: expected {files.get(path)!r}, got {result.files.get(path)!r}")
    if result.calls != calls:
        problems.append(f"commands: expected {calls}, got {result.calls}")
    for path, mode in (modes or {}).items():
        if result.modes.get(path) != mode:
            problems.append(f"mode of {path}: expected {oct(mode)}, got {oct(result.modes.get(path, 0))}")
    if problems:
        FAILED.append(name)
        print(f"FAIL {name}:\n  " + "\n  ".join(problems))
    else:
        print(f"PASS {name}")


def plain_files(**changes):
    files = {"/boot/firmware/cmdline.txt": CMDLINE, "/etc/crypttab": CRYPTTAB}
    files.update(changes)
    return {k: v for k, v in files.items() if v is not None}


def set_up_files(**changes):
    files = {"/boot/firmware/cmdline.txt": CMDLINE_NEW, "/etc/crypttab": CRYPTTAB,
             "/etc/uconsole-encrypt/request": REQUEST, "/etc/uconsole-encrypt/cmdline.txt.before": CMDLINE}
    files.update(changes)
    return {k: v for k, v in files.items() if v is not None}


def main():
    # Status.
    case("status of an unencrypted system", run(TestSystem()), 0,
         "The uConsole's system is not encrypted (/dev/mmcblk0p2, ext4). Encrypt it with: "
         "sudo uconsole-encrypt --start\n", "", plain_files(), [])
    case("status after --start", run(TestSystem().pending()), 0,
         "The uConsole's system is not encrypted yet: it is encrypted at the next start. Undo that with: "
         "sudo uconsole-encrypt --cancel\n", "", set_up_files(), [])
    start_log = "/run/initramfs/uconsole-encrypt.log"
    failed_start = TestSystem().pending()
    failed_start.files[start_log] = "checking the filesystem\n/dev/mmcblk0p2: clean, 52/3881184 files\nresult: failed: resize2fs failed; nothing encrypted.\n"
    case("status after a start that could not encrypt", run(failed_start), 0,
         "The uConsole's system is not encrypted yet: it is encrypted at the next start. Undo that with: "
         "sudo uconsole-encrypt --cancel\nThis start could not encrypt it: resize2fs failed; nothing encrypted. "
         "The messages are in /run/initramfs/uconsole-encrypt.log.\n", "",
         set_up_files(**{start_log: "checking the filesystem\n/dev/mmcblk0p2: clean, 52/3881184 files\nresult: failed: resize2fs failed; nothing encrypted.\n"}), [])
    skipped_start = TestSystem().pending()
    skipped_start.files[start_log] = "result: skipped: no passphrase given.\n"
    case("--finish after a start without a passphrase", run(skipped_start, "--finish"), 0,
         "The system is on /dev/mmcblk0p2, not encrypted yet; the next start encrypts it.\n"
         "This start did not encrypt it: no passphrase given.\n", "",
         set_up_files(**{start_log: "result: skipped: no passphrase given.\n"}), [])
    finished = TestSystem().encrypted()
    del finished.files["/etc/uconsole-encrypt/request"], finished.files["/etc/uconsole-encrypt/cmdline.txt.before"]
    finished.files["/etc/crypttab"] = CRYPTTAB + f"root_crypt\tPARTUUID={PARTUUID}\tnone\tluks,tries=0\n"
    case("status of an encrypted system", run(finished), 0,
         "The uConsole's system is encrypted: LUKS2, xchacha12,aes-adiantum-plain64, 256-bit key, on "
         "/dev/mmcblk0p2, open as /dev/mapper/root_crypt.\n", "",
         {"/boot/firmware/cmdline.txt": CMDLINE_NEW,
          "/etc/crypttab": CRYPTTAB + f"root_crypt\tPARTUUID={PARTUUID}\tnone\tluks,tries=0\n"}, [])

    # --start.
    case("--start", run(TestSystem(), "--start", answer="yes\n"), 0,
         PLAN + "Type yes to set it up: " + REBUILD + "Set up. Restart the uConsole to encrypt it: sudo reboot\n", "",
         set_up_files(), [UPDATE, "lsinitramfs /boot/firmware/initramfs8"],
         modes={"/etc/uconsole-encrypt/request": 0o600, "/boot/firmware/cmdline.txt": 0o644})
    case("--start --yes asks nothing", run(TestSystem(), "--start", "--yes"), 0,
         PLAN + REBUILD + "Set up. Restart the uConsole to encrypt it: sudo reboot\n", "",
         set_up_files(), [UPDATE, "lsinitramfs /boot/firmware/initramfs8"])
    case("--start answered no", run(TestSystem(), "--start", answer="no\n"), 1,
         PLAN + "Type yes to set it up: Nothing changed.\n", "", plain_files(), [])
    rotated = TestSystem()
    rotated.files["/boot/firmware/cmdline.txt"] = CMDLINE.replace("ds=nocloud", "ds=nocloud fbcon=rotate:3")
    case("--start keeps a console rotation set already", run(rotated, "--start", "--yes"), 0,
         PLAN + REBUILD + "Set up. Restart the uConsole to encrypt it: sudo reboot\n", "",
         set_up_files(**{"/boot/firmware/cmdline.txt": CMDLINE_NEW.replace("fbcon=rotate:1", "fbcon=rotate:3"),
                         "/etc/uconsole-encrypt/cmdline.txt.before": rotated.files["/boot/firmware/cmdline.txt"]}),
         [UPDATE, "lsinitramfs /boot/firmware/initramfs8"])

    def refused(name, system, message, files=None):
        case(name, run(system, "--start", "--yes"), 1, "", f"uconsole-encrypt: {message}\n",
             files if files is not None else plain_files(), [])

    user = TestSystem()
    user.euid = 1000
    refused("--start by a user", user, "Run it as root: sudo uconsole-encrypt --start")
    refused("--start a second time", TestSystem().pending(),
            "The encryption is already set up for the next start. Undo it with: sudo uconsole-encrypt --cancel",
            set_up_files())
    on_mapper = TestSystem()
    on_mapper.state["root"] = ["/dev/mapper/root_crypt", "ext4", FS_UUID]
    refused("--start on an encrypted system", on_mapper,
            "The system is on /dev/mapper/root_crypt, a device-mapper device: it is encrypted already, or on a "
            "setup uconsole-encrypt does not know.")
    btrfs = TestSystem()
    btrfs.state["root"] = ["/dev/mmcblk0p2", "btrfs", FS_UUID]
    refused("--start on btrfs", btrfs, "The system is on /dev/mmcblk0p2 (btrfs); uconsole-encrypt encrypts an ext4 "
            "partition.")
    other_root = TestSystem()
    other_root.files["/boot/firmware/cmdline.txt"] = CMDLINE.replace("root=PARTUUID=31a490c7-02", "root=/dev/sda2")
    refused("--start with cmdline.txt naming another root", other_root,
            "/boot/firmware/cmdline.txt names the root filesystem as root=/dev/sda2, which is not /dev/mmcblk0p2; "
            "uconsole-encrypt does not change that.",
            plain_files(**{"/boot/firmware/cmdline.txt": other_root.files["/boot/firmware/cmdline.txt"]}))
    no_adiantum = TestSystem()
    no_adiantum.state["benchmark"] = False
    refused("--start without Adiantum in the kernel", no_adiantum,
            "The kernel cannot encrypt with xchacha12,aes-adiantum-plain64: cryptsetup benchmark ended with code 1.\n"
            "Cipher xchacha12,aes-adiantum-plain64 (with 256 bits key) is not available.")
    full = TestSystem()
    full.state["free"] = 524288000
    refused("--start with 500 MiB free", full,
            "The system has 500 MiB free; making room for the encryption header needs 1024 MiB.")
    unplugged = TestSystem()
    unplugged.files["/sys/class/power_supply/axp22x-ac/online"] = "0\n"
    refused("--start without the charger", unplugged,
            "Connect the charger: the encryption reads and writes the whole partition.")
    low = TestSystem()
    low.files["/sys/class/power_supply/axp20x-battery/capacity"] = "49\n"
    refused("--start with the battery at 49%", low,
            "Charge the battery to 50% first (it is at 49%), so that the encryption does not depend on the charger "
            "cable alone.")

    for lacks, what in (("adiantum", "Adiantum"), ("panel", "the panel driver panel-cwu50"),
                        ("request", "the request of uconsole-encrypt --start")):
        system = TestSystem()
        system.state["initramfs_lacks"] = [lacks]
        case(f"--start undone when the initramfs lacks {what}", run(system, "--start", "--yes"), 1,
             PLAN + REBUILD + REBUILD,
             f"Setting up failed: the next start cannot encrypt the system: /boot/firmware/initramfs8 lacks {what}."
             "\nUndoing it.\nuconsole-encrypt: Nothing changed.\n",
             plain_files(), [UPDATE, "lsinitramfs /boot/firmware/initramfs8", UPDATE,
                             "lsinitramfs /boot/firmware/initramfs8"])
    no_chacha = TestSystem()
    no_chacha.state["initramfs_lacks"] = ["chacha-neon", "chacha-generic"]
    case("--start undone when the initramfs lacks both of the kernel's modules for XChaCha12",
         run(no_chacha, "--start", "--yes"), 1, PLAN + REBUILD + REBUILD,
         "Setting up failed: the next start cannot encrypt the system: /boot/firmware/initramfs8 lacks Adiantum's "
         "xchacha12 (one of the modules chacha_generic, chacha_neon).\nUndoing it.\nuconsole-encrypt: Nothing "
         "changed.\n", plain_files(), [UPDATE, "lsinitramfs /boot/firmware/initramfs8", UPDATE,
                                      "lsinitramfs /boot/firmware/initramfs8"])
    one_each = TestSystem()
    one_each.state["initramfs_lacks"] = ["chacha-neon", "aes-generic", "nhpoly1305-neon"]
    case("--start with one of the kernel's two modules for each algorithm of Adiantum",
         run(one_each, "--start", "--yes"), 0,
         PLAN + REBUILD + "Set up. Restart the uConsole to encrypt it: sudo reboot\n", "", set_up_files(),
         [UPDATE, "lsinitramfs /boot/firmware/initramfs8"])
    broken = TestSystem()
    broken.state["update_fails"] = True
    case("--start when update-initramfs fails", run(broken, "--start", "--yes"), 1,
         PLAN + REBUILD + REBUILD, "Setting up failed: Rebuilding the initramfs failed: update-initramfs -u -k all ended "
         "with code 1:\nE: the hook failed\nUndoing it.\nuconsole-encrypt: Rebuilding the initramfs failed: "
         "update-initramfs -u -k all ended with code 1:\nE: the hook failed\nThe initramfs may still encrypt the "
         "system at the next start: run sudo update-initramfs -u -k all before restarting.\n", plain_files(),
         [UPDATE, UPDATE])

    # --cancel.
    case("--cancel with nothing set up", run(TestSystem(), "--cancel"), 0,
         "No encryption is set up; nothing to undo.\n", "", plain_files(), [])
    case("--cancel after --start", run(TestSystem().pending(), "--cancel"), 0,
         REBUILD + "Undone: the next start does not encrypt the system.\n", "", plain_files(),
         [UPDATE, "lsinitramfs /boot/firmware/initramfs8"])
    case("--cancel on the encrypted system", run(TestSystem().encrypted(), "--cancel"), 1, "",
         "uconsole-encrypt: The system is encrypted already; there is nothing left to undo.\n", set_up_files(), [])

    # --finish, as uconsole-encrypt.service runs it at a start.
    case("--finish with nothing set up", run(TestSystem(), "--finish"), 0, "", "", plain_files(), [])
    case("--finish before the encryption", run(TestSystem().pending(), "--finish"), 0,
         "The system is on /dev/mmcblk0p2, not encrypted yet; the next start encrypts it.\n", "", set_up_files(), [])
    entry = f"root_crypt\tPARTUUID={PARTUUID}\tnone\tluks,tries=0\n"
    case("--finish at the first start on the encrypted system", run(TestSystem().encrypted(), "--finish"), 0,
         "Added root_crypt to /etc/crypttab.\n" + REBUILD + "The initramfs unlocks root_crypt from now on.\n", "",
         {"/boot/firmware/cmdline.txt": CMDLINE_NEW, "/etc/crypttab": CRYPTTAB + entry},
         [UPDATE, "lsinitramfs /boot/firmware/initramfs8", "unmkinitramfs /boot/firmware/initramfs8 <folder>"])
    again = TestSystem().encrypted()
    again.files["/etc/crypttab"] = CRYPTTAB + entry
    case("--finish keeps an entry made already", run(again, "--finish"), 0,
         REBUILD + "The initramfs unlocks root_crypt from now on.\n", "",
         {"/boot/firmware/cmdline.txt": CMDLINE_NEW, "/etc/crypttab": CRYPTTAB + entry},
         [UPDATE, "lsinitramfs /boot/firmware/initramfs8", "unmkinitramfs /boot/firmware/initramfs8 <folder>"])
    no_newline = TestSystem().encrypted()
    no_newline.files["/etc/crypttab"] = CRYPTTAB.rstrip("\n")
    case("--finish after a crypttab without a last newline", run(no_newline, "--finish"), 0,
         "Added root_crypt to /etc/crypttab.\n" + REBUILD + "The initramfs unlocks root_crypt from now on.\n", "",
         {"/boot/firmware/cmdline.txt": CMDLINE_NEW, "/etc/crypttab": CRYPTTAB + entry},
         [UPDATE, "lsinitramfs /boot/firmware/initramfs8", "unmkinitramfs /boot/firmware/initramfs8 <folder>"])
    unfinished = TestSystem().encrypted()
    unfinished.state["in_progress"] = True
    case("--finish while the encryption is not finished", run(unfinished, "--finish"), 0,
         "The encryption of /dev/mmcblk0p2 is not finished; the next start continues it.\n", "",
         set_up_files(), [])
    no_cryptroot = TestSystem().encrypted()
    no_cryptroot.state["initramfs_lacks"] = ["cryptroot"]
    case("--finish keeps the request when cryptroot would not open the system", run(no_cryptroot, "--finish"), 1,
         "Added root_crypt to /etc/crypttab.\n" + REBUILD + REBUILD,
         "uconsole-encrypt: With the rebuilt initramfs the next start cannot unlock the system: "
         "/boot/firmware/initramfs8 lacks a cryptroot entry for root_crypt; uconsole-encrypt keeps opening the "
         "system.\n",
         {"/boot/firmware/cmdline.txt": CMDLINE_NEW, "/etc/crypttab": CRYPTTAB + entry,
          "/etc/uconsole-encrypt/request": REQUEST},
         [UPDATE, "lsinitramfs /boot/firmware/initramfs8", "unmkinitramfs /boot/firmware/initramfs8 <folder>", UPDATE],
         modes={"/etc/uconsole-encrypt/request": 0o600})

    broken_finish = TestSystem().encrypted()
    broken_finish.state["update_fails"] = True
    case("--finish keeps the request when update-initramfs fails", run(broken_finish, "--finish"), 1,
         "Added root_crypt to /etc/crypttab.\n" + REBUILD,
         "uconsole-encrypt: Rebuilding the initramfs failed: update-initramfs -u -k all ended with code 1:\n"
         "E: the hook failed\n",
         {"/boot/firmware/cmdline.txt": CMDLINE_NEW, "/etc/crypttab": CRYPTTAB + entry,
          "/etc/uconsole-encrypt/request": REQUEST}, [UPDATE], modes={"/etc/uconsole-encrypt/request": 0o600})

    # --check-initramfs, also run by update-initramfs after each build.
    release = RELEASE
    head = (f"  /boot/firmware/initramfs8: {{n}} files, for the kernel {release}\n"
            f"  /boot/firmware/cmdline.txt: root=UUID={FS_UUID}\n")
    case("--check-initramfs on an unencrypted system", run(TestSystem(), "--check-initramfs"), 0,
         "none: the system is not encrypted\n", "", plain_files(), [])
    waiting = TestSystem().pending()
    waiting.initramfs["files"].append("etc/uconsole-encrypt/request")
    case("--check-initramfs after --start", run(waiting, "--check-initramfs"), 0,
         "ok: the next start encrypts the system\n" + head.format(n=len(INITRAMFS) + 1), "", set_up_files(),
         ["lsinitramfs /boot/firmware/initramfs8"])

    def unlocking(lacks=(), builtin="", cmdline=CMDLINE_NEW):
        system = TestSystem().encrypted()
        del system.files["/etc/uconsole-encrypt/request"], system.files["/etc/uconsole-encrypt/cmdline.txt.before"]
        system.files["/etc/crypttab"] = CRYPTTAB + entry
        system.files["/boot/firmware/cmdline.txt"] = cmdline
        system.files[f"/usr/lib/modules/{release}/modules.builtin"] = builtin
        system.initramfs = {"files": [f for k, f in INITRAMFS.items() if k not in lacks] + ["cryptroot/crypttab"],
                            "crypttab": entry}
        return system

    def unlocked_files(cmdline=CMDLINE_NEW):
        return {"/boot/firmware/cmdline.txt": cmdline, "/etc/crypttab": CRYPTTAB + entry}

    checked = ["lsinitramfs /boot/firmware/initramfs8", "unmkinitramfs /boot/firmware/initramfs8 <folder>"]
    case("--check-initramfs on the encrypted system", run(unlocking(), "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n" + head.format(n=len(INITRAMFS) + 1)
         + "  its cryptroot opens root_crypt\n", "", unlocked_files(), checked)
    builtin_panel = "kernel/drivers/gpu/drm/panel/panel-cwu50.ko\n"
    case("--check-initramfs takes a module built into the kernel",
         run(unlocking(lacks=("panel",), builtin=builtin_panel), "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n" + head.format(n=len(INITRAMFS))
         + "  its cryptroot opens root_crypt\n", "", unlocked_files(), checked)
    case("--check-initramfs without the panel driver", run(unlocking(lacks=("panel",)), "--check-initramfs"), 1,
         "problem: the next start cannot unlock the system: /boot/firmware/initramfs8 lacks the panel driver "
         "panel-cwu50\n" + head.format(n=len(INITRAMFS)) + "  its cryptroot opens root_crypt\n", "",
         unlocked_files(), checked)
    case("--check-initramfs with cmdline.txt naming the encrypted partition",
         run(unlocking(cmdline=CMDLINE), "--check-initramfs"), 1,
         "problem: the next start cannot unlock the system: /boot/firmware/cmdline.txt starts the system from "
         f"root=PARTUUID={PARTUUID}, not from root=UUID={FS_UUID}\n"
         f"  /boot/firmware/initramfs8: {len(INITRAMFS) + 1} files, for the kernel {release}\n"
         f"  /boot/firmware/cmdline.txt: root=PARTUUID={PARTUUID}\n  its cryptroot opens root_crypt\n", "",
         unlocked_files(cmdline=CMDLINE), checked)
    new_initrd = f"/boot/initrd.img-{release}"
    hook_args = ("--check-initramfs", new_initrd, "--kernel", release, "--hook")
    case("the update-initramfs hook says nothing when the next start can unlock the system",
         run(unlocking(), *hook_args), 0, "", "", unlocked_files(),
         [f"lsinitramfs {new_initrd}", f"unmkinitramfs {new_initrd} <folder>"])
    case("the update-initramfs hook warns, without failing, when the next start could not unlock the system",
         run(unlocking(lacks=("adiantum", "panel")), *hook_args), 0, "",
         "\nuconsole-encrypt: WARNING: DO NOT RESTART THE UCONSOLE until this is cleared up:\n"
         f"uconsole-encrypt: with {new_initrd}, the next start cannot unlock the system: {new_initrd} lacks the "
         "panel driver panel-cwu50, Adiantum.\nuconsole-encrypt: Find out why with: sudo uconsole-check\n\n",
         unlocked_files(), [f"lsinitramfs {new_initrd}", f"unmkinitramfs {new_initrd} <folder>"])


    # The algorithms of Adiantum, which a kernel has other modules for than
    # the next one.
    case("--check-initramfs with one of the kernel's two modules for each algorithm of Adiantum",
         run(unlocking(lacks=("chacha-generic", "aes-arm64", "nhpoly1305")), "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n" + head.format(n=len(INITRAMFS) - 2)
         + "  its cryptroot opens root_crypt\n", "", unlocked_files(), checked)
    case("--check-initramfs without the kernel's modules for the algorithms of Adiantum",
         run(unlocking(lacks=("chacha-neon", "chacha-generic", "aes-arm64", "aes-generic", "nhpoly1305-neon",
                              "nhpoly1305")), "--check-initramfs"), 1,
         "problem: the next start cannot unlock the system: /boot/firmware/initramfs8 lacks Adiantum's xchacha12 "
         "(one of the modules chacha_generic, chacha_neon), Adiantum's aes (one of the modules aes_arm64, "
         "aes_generic), Adiantum's nhpoly1305 (one of the modules nhpoly1305, nhpoly1305_neon)\n"
         + head.format(n=len(INITRAMFS) - 5) + "  its cryptroot opens root_crypt\n", "", unlocked_files(), checked)

    def unlocking_73(lacks=()):
        system = unlocking()
        system.initramfs["files"] = [f for k, f in INITRAMFS_73.items() if k not in lacks] + ["cryptroot/crypttab"]
        return system

    head_73 = (f"  {{path}}: {{n}} files, for the kernel {RELEASE_73}\n"
               f"  /boot/firmware/cmdline.txt: root=UUID={FS_UUID}\n  its cryptroot opens root_crypt\n")
    case("--check-initramfs for a kernel with one module for XChaCha12 and none for AES and NHPoly1305",
         run(unlocking_73(), "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n"
         + head_73.format(path="/boot/firmware/initramfs8", n=len(INITRAMFS_73) + 1), "", unlocked_files(), checked)
    case("--check-initramfs for that kernel without its module for XChaCha12",
         run(unlocking_73(lacks=("chacha",)), "--check-initramfs"), 1,
         "problem: the next start cannot unlock the system: /boot/firmware/initramfs8 lacks Adiantum's xchacha12 "
         "(the module chacha)\n" + head_73.format(path="/boot/firmware/initramfs8", n=len(INITRAMFS_73)), "",
         unlocked_files(), checked)
    longer_name = unlocking_73()
    longer_name.files[f"/usr/lib/modules/{RELEASE_73}/modules.alias"] = ALIASES_73 + "alias crypto-aes-ce aes_ce_cipher\n"
    case("--check-initramfs takes a module for a longer name as none for the algorithm",
         run(longer_name, "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n"
         + head_73.format(path="/boot/firmware/initramfs8", n=len(INITRAMFS_73) + 1), "", unlocked_files(), checked)
    new_initrd_73 = f"/boot/initrd.img-{RELEASE_73}"
    hook_args_73 = ("--check-initramfs", new_initrd_73, "--kernel", RELEASE_73, "--hook")
    hook_calls_73 = [f"lsinitramfs {new_initrd_73}", f"unmkinitramfs {new_initrd_73} <folder>"]
    case("the update-initramfs hook says nothing of a new kernel's initramfs that holds its module for XChaCha12",
         run(unlocking_73(), *hook_args_73), 0, "", "", unlocked_files(), hook_calls_73)
    case("the update-initramfs hook warns of a new kernel's initramfs without its module for XChaCha12",
         run(unlocking_73(lacks=("chacha",)), *hook_args_73), 0, "",
         "\nuconsole-encrypt: WARNING: DO NOT RESTART THE UCONSOLE until this is cleared up:\n"
         f"uconsole-encrypt: with {new_initrd_73}, the next start cannot unlock the system: {new_initrd_73} lacks "
         "Adiantum's xchacha12 (the module chacha).\nuconsole-encrypt: Find out why with: sudo uconsole-check\n\n",
         unlocked_files(), hook_calls_73)
    other_cipher = unlocking(lacks=("adiantum", "chacha-neon", "chacha-generic"))
    other_cipher.state["cipher"] = "aes-xts-plain64"
    case("--check-initramfs on a system encrypted with another cipher wants nothing of Adiantum",
         run(other_cipher, "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n" + head.format(n=len(INITRAMFS) - 2)
         + "  its cryptroot opens root_crypt\n", "", unlocked_files(), checked)
    waiting_73 = TestSystem().pending()
    waiting_73.initramfs["files"] = [f for k, f in INITRAMFS_73.items() if k != "chacha"] + ["etc/uconsole-encrypt/request"]
    case("--check-initramfs after --start, for that kernel without its module for XChaCha12",
         run(waiting_73, "--check-initramfs"), 1,
         "problem: the next start cannot encrypt the system: /boot/firmware/initramfs8 lacks Adiantum's xchacha12 "
         f"(the module chacha)\n  /boot/firmware/initramfs8: {len(INITRAMFS_73)} files, for the kernel {RELEASE_73}\n"
         f"  /boot/firmware/cmdline.txt: root=UUID={FS_UUID}\n", "", set_up_files(),
         ["lsinitramfs /boot/firmware/initramfs8"])

    if FAILED:
        print(f"{len(FAILED)} tests failed: " + ", ".join(FAILED))
        return 1
    print("All tests passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
