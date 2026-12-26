#!/usr/bin/python3
"""Tests for the uconsole-encrypt command.

Each test builds a test system: a folder with a uConsole's files under
root/, stand-in commands under bin/, and system.conf with the user id. The
stand-ins answer with the outputs of a uConsole CM4 running Kali, from
state.json; update-initramfs "builds" the initramfs from the files under
root/: the request of --start goes in when it exists, and on an encrypted
system cryptroot's crypttab gets the entries of /etc/crypttab, as the real
hooks do, and what a start with a security key needs where the LUKS2
header holds a key's token. lsinitramfs and unmkinitramfs show what it
built. The header's key slots and tokens and the security keys that are
plugged in are in state.json too: systemd-cryptenroll adds and removes
tokens there, fido2-token reads the keys, fido2-assert tells whether a key
holds the credential of a token, and cryptsetup's trial opening costs a
key a PIN try when the test says that the PIN typed is wrong.
Every test states the exit code, the output, the files after the command
and the commands it ran, exactly; a test of a security key states the
header's key slots and tokens after the command as well. The files under
/sys, the kernel's files under /usr/lib/modules and cryptsetup's plugin
are the system's own, which the command only reads.

Usage: run-tests.py <uconsole-encrypt program>
"""

import base64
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
# The modules that both of the uConsole's kernels have built in, of those
# that a USB security key needs (their modules.builtin).
BUILTIN = """kernel/drivers/hid/hid.ko
kernel/drivers/hid/hid-generic.ko
kernel/drivers/hid/usbhid/usbhid.ko
"""
# The entry that --finish writes into /etc/crypttab, and the one that
# uconsole-encrypt 1.6 and earlier wrote.
ENTRY = f"root_crypt\tPARTUUID={PARTUUID}\tnone\tluks,tries=0,x-initrd.attach\n"
OLD_ENTRY = f"root_crypt\tPARTUUID={PARTUUID}\tnone\tluks,tries=0\n"
# The UUID of a LUKS2 header, by which an entry in /etc/crypttab can name
# its device.
LUKS_UUID = "d6a6a260-5a4b-429d-ac4a-f1cc09f13ce5"
# A key slot of a LUKS2 header, as cryptsetup luksDump --dump-json-metadata
# shows it (cryptsetup 2.8.9).
KEYSLOT = {"type": "luks2", "key_size": 64, "af": {"type": "luks1", "stripes": 4000, "hash": "sha256"},
           "area": {"type": "raw", "offset": "32768", "size": "258048", "encryption": "aes-xts-plain64",
                    "key_size": 64},
           "kdf": {"type": "pbkdf2", "hash": "sha256", "iterations": 1000,
                   "salt": "+NetTH5TA7e0JD/k2DQJYHcAUYo1b8xn9vcoQRAG/0c="}}


# The credential ID that a security key gives when it is added, another
# at every time: here it differs by the key slot that it is for.
CREDENTIAL = "the credential of the key slot {}, which is no real one"
# The names that --add-key gives the security keys.
NAMES = "/etc/uconsole-encrypt/key-names"


def credential(slot):
    return base64.b64encode(CREDENTIAL.format(slot).encode()).decode()


def key_names(*given):
    """The file of the names of the security keys: the name of the key of
    each key slot from 1 on, None for a key without one."""
    return "".join(f"{credential(str(slot))}\t{name}\n" for slot, name in enumerate(given, 1) if name)


def key_token(slot, pin=True):
    """The token that systemd-cryptenroll 262 writes for a FIDO2 security
    key whose key slot opens with the key's PIN and a touch."""
    return {"type": "systemd-fido2", "keyslots": [slot], "fido2-credential": credential(slot),
            "fido2-salt": "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=", "fido2-rp": "io.systemd.cryptsetup",
            "fido2-clientPin-required": pin, "fido2-up-required": True, "fido2-uv-required": False}


TOKEN = key_token("")
# A YubiKey 5 FIPS on a uConsole, as "fido2-token -L" names it, and what
# "fido2-token -I" reads from it (fido2-tools 1.17.0).
KEY_NAME = "Yubico YubiKey OTP+FIDO+CCID"
KEY_INFO = """proto: 0x02
major: 0x05
minor: 0x04
build: 0x03
caps: 0x05 (wink, cbor, msg)
version strings: U2F_V2, FIDO_2_0, FIDO_2_1_PRE
extension strings: {extensions}
transport strings: nfc, usb
algorithms: es256 (public-key), eddsa (public-key)
aaguid: c1f9a0bc1dd2404ab27f8e29047a43fd
options: rk, up, noplat, {pin}, credentialMgmtPreview
certifications: FIPS-CMVP-2 2, FIPS-CMVP-2-PHY 3
fwversion: 0x50403
maxmsgsiz: 1200
maxcredcntlst: 8
maxcredlen: 128
maxcredblob: 0
maxlargeblob: 0
minpinlen: 6
pin protocols: 2, 1
pin retries: {tries}
pin change required: false
uv retries: undefined
long touch for reset: false
"""


def security_key(device="/dev/hidraw2", pin=True, tries=8, hmac=True, holds=None, touched=True, refuses=None):
    """A security key that is plugged in: whether it has a PIN, which is
    "24681357", its PIN tries, the tokens whose credentials it holds
    (every token when not given), whether the person touches it, and the
    error it answers with when it is asked whether it holds a credential
    ("" for one that fido2-assert fails for without a word)."""
    return {"device": device, "name": KEY_NAME, "pin": pin, "tries": tries, "hmac": hmac, "code": "24681357",
            "holds": holds, "touched": touched, "refuses": refuses}


# cryptsetup's plugin for a security key's token, of systemd 262: the two
# notes it carries for the libraries that it loads by itself.
PLUGIN = "usr/lib/aarch64-linux-gnu/cryptsetup/libcryptsetup-token-systemd-fido2.so"
PLUGIN_NOTES = ('[{"feature":"cryptsetup","description":"Support for disk encryption, integrity, and authentication",'
                '"priority":"required","soname":["libcryptsetup.so.12"]}]\0|@FDO\0'
                '[{"feature":"fido2","description":"Support fido2 for encryption and authentication",'
                '"priority":"suggested","soname":["libfido2.so.1"]}]\0')
# What the hook adds to an initramfs for a system with a security key
# (mkinitramfs of initramfs-tools 0.151 on Kali, arm64).
KEY_PARTS = {
    "key-setup": "etc/uconsole-encrypt/key",
    "fido2-token": "usr/bin/fido2-token",
    "plugin": PLUGIN,
    "libcbor-link": "usr/lib/aarch64-linux-gnu/libcbor.so.0.10",
    "libcbor": "usr/lib/aarch64-linux-gnu/libcbor.so.0.10.2",
    "libfido2-link": "usr/lib/aarch64-linux-gnu/libfido2.so.1",
    "libfido2": "usr/lib/aarch64-linux-gnu/libfido2.so.1.17.0",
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
elif args[:2] == ["luksDump", "--dump-json-metadata"]:
    if not state["encrypted"]:
        print(f"Device {args[2]} is not a valid LUKS device.", file=sys.stderr)
        sys.exit(1)
    if state["luks1"]:
        print("Dump operation is not supported for this device type.", file=sys.stderr)
        sys.exit(1)
    print(json.dumps({"keyslots": {slot: KEYSLOT for slot in state["keyslots"]}, "tokens": state["tokens"],
                      "segments": {"0": {"type": "crypt", "offset": "16777216", "size": "dynamic", "iv_tweak": "0",
                                         "encryption": state["cipher"], "sector_size": 512}},
                      "digests": {"0": {"type": "pbkdf2", "keyslots": state["keyslots"], "segments": ["0"],
                                        "hash": "sha256", "iterations": 1000,
                                        "salt": "x6vVAXFhKcmouBXU0sFqC6B4lTTU2DEm8olojlRIsXo=",
                                        "digest": "x4b0UZGCZrbcmJYmulXVFf+aIJVFakeM8VnoFnT1siY="}},
                      "config": {"json_size": "12288", "keyslots_size": "16744448"}}))
elif args[0] == "luksDump":
    if not state["encrypted"]:
        print(f"Device {args[1]} is not a valid LUKS device.")
        sys.exit(1)
    print("LUKS header information\\nVersion:       \\t2")
    if state["in_progress"]:
        print("Requirements:\\tonline-reencrypt-v2 ")
elif args[0] == "open":
    # A trial opening of one token with a security key, as cryptsetup
    # reports it with systemd's plugin loaded. The key that is plugged in
    # is asked when it holds the token. With --tries=1 cryptsetup asks for
    # the PIN itself, and the next entry of "trial" tells whether the PIN
    # typed is the key's; otherwise the PIN is on standard input. A wrong
    # PIN costs the key a try, the right one sets its tries back to 8; a
    # key that is not touched ends the opening after the PIN.
    log()
    number = next(a.split("=")[1] for a in args if a.startswith("--token-id="))
    print(f"Token {number} requires PIN.", file=sys.stderr)
    key = state["keys"][0] if state["keys"] else None
    if key is None or (key["holds"] is not None and number not in key["holds"]):
        print(f"Token {number} requires additional missing resource.\\n"
              "Command failed with code -1 (wrong or missing parameters).", file=sys.stderr)
        sys.exit(1)
    print("Asking FIDO2 token for authentication.\\nPlease confirm presence on security token to unlock.",
          file=sys.stderr)
    if "--tries=1" in args:
        right = state["trial"].pop(0) if state["trial"] else True
    else:
        right = sys.stdin.read() == key["code"]
    if not right:
        print("PIN of security token incorrect.\\nNo token could be unlocked with this PIN.\\n"
              "Command failed with code -1 (wrong or missing parameters).", file=sys.stderr)
        key["tries"] -= 1
    else:
        key["tries"] = 8
        if key["touched"]:
            print(f"Key slot {state['tokens'][number]['keyslots'][0]} unlocked.\\nCommand successful.", file=sys.stderr)
        else:
            print("Token action timeout. (User didn't interact with token quickly enough.)\\n"
                  "Command failed with code -1 (wrong or missing parameters).", file=sys.stderr)
            right = False
    save()
    sys.exit(0 if right else 1)
else:
    sys.exit(1)
""",
    "fido2-token": """
log()
if args == ["-L"] and state["token_tool"] == "cannot list":
    print("fido2-token: fido_dev_info_manifest: FIDO_ERR_INTERNAL (0x7f)", file=sys.stderr)
    sys.exit(1)
elif args[:1] == ["-I"] and state["token_tool"] == "cannot open":
    print(f"fido2-token: fido_dev_open {args[1]}: FIDO_ERR_INTERNAL", file=sys.stderr)
    sys.exit(1)
elif args == ["-L"]:
    for key in state["keys"]:
        print(f'{key["device"]}: vendor=0x1050, product=0x0407 ({key["name"]})')
elif args[:1] == ["-I"] and len(args) == 2:
    key = next((k for k in state["keys"] if k["device"] == args[1]), None)
    if key is None:
        sys.exit(1)
    sys.stdout.write(KEY_INFO.format(extensions="credProtect, hmac-secret" if key["hmac"] else "credProtect",
                                     pin="clientPin" if key["pin"] else "noclientPin",
                                     tries=key["tries"] if key["pin"] and key["tries"] is not None else "undefined"))
else:
    sys.exit(1)
""",
    "fido2-assert": """
# The question whether a key holds a credential, as the program asks it:
# for an assertion without the person's presence, with the client data
# hash, the relying party and the credential on standard input. The key
# answers without a PIN and without a touch.
question = sys.stdin.read().splitlines()
number = next((n for n, t in state["tokens"].items()
               if len(question) == 3 and t.get("fido2-credential") == question[2]), None)
log(*args, f"<the credential of token {number}>" if number is not None else "<the credential of no token>")
if len(args) != 4 or args[:3] != ["-G", "-t", "up=false"]:
    print("fido2-assert: the key waits for a touch", file=sys.stderr)
    sys.exit(1)
key = next((k for k in state["keys"] if k["device"] == args[3]), None)
if key is None:
    print(f"fido2-assert: fido_dev_open {args[3]}: FIDO_ERR_INTERNAL", file=sys.stderr)
    sys.exit(1)
if len(question) != 3 or question[0] != "A" * 43 + "=" or question[1] != "io.systemd.cryptsetup":
    print("fido2-assert: input error", file=sys.stderr)
    sys.exit(1)
if key["refuses"] == "":
    sys.exit(3)
if key["refuses"] is not None:
    print(f"fido2-assert: fido_dev_get_assert: {key['refuses']}", file=sys.stderr)
    sys.exit(1)
if number is None or (key["holds"] is not None and number not in key["holds"]):
    print("fido2-assert: fido_dev_get_assert: FIDO_ERR_NO_CREDENTIALS", file=sys.stderr)
    sys.exit(1)
print("\\n".join(question[:2] + ["<what the key says of itself>", "<its signature>"]))
""",
    "systemd-cryptenroll": """
log()
wipe = next((a.split("=", 1)[1] for a in args if a.startswith("--wipe-slot=")), None)
if wipe is not None:
    if state["wipe_fails"]:
        print("Wipe operation would leave no valid slots around, can't allow that, sorry.", file=sys.stderr)
        sys.exit(1)
    slots = ([slot for token in state["tokens"].values() for slot in token["keyslots"]
              if token["type"] == "systemd-fido2"] if wipe == "fido2" else wipe.split(","))
    if state["wipe_leaves"]:
        slots = []
    slots += state["wipe_also"]
    if not slots:
        print("No slots to remove selected.", file=sys.stderr)
    for slot in sorted(slots, key=int):
        state["keyslots"].remove(slot)
        print(f"Wiped slot {slot}.", file=sys.stderr)
    state["tokens"] = {n: t for n, t in state["tokens"].items()
                       if not set(t["keyslots"]) <= set(slots) and n != state["wipe_drops_token"]}
    save()
    sys.exit(0)
# Enrolling the key: "enroll" tells how it ends.
if state["enroll"] == "fails":
    print("Token action timeout. (User didn't interact with token quickly enough.)", file=sys.stderr)
    sys.exit(1)
slot = str(next(i for i in range(32) if str(i) not in state["keyslots"]))
state["keyslots"].append(slot)
if state["enroll"] == "slot only":
    save()
    print("Failed to add FIDO2 JSON token to LUKS2 header: No space left on device", file=sys.stderr)
    sys.exit(1)
if state["enroll"] == "without pin":
    print(f"Requested to lock with PIN, but FIDO2 device {args[0].split('=')[1]} does not support it, disabling.",
          file=sys.stderr)
number = str(next(i for i in range(32) if str(i) not in state["tokens"]))
state["tokens"][number] = dict(KEY_TOKEN, keyslots=[slot], **{
    "fido2-credential": base64.b64encode(CREDENTIAL.format(slot).encode()).decode(),
    "fido2-clientPin-required": state["enroll"] != "without pin",
    "fido2-up-required": state["enroll"] != "without touch"})
save()
print("Initializing FIDO2 credential on security token.\\n"
      "(Hint: This might require confirmation of user presence on security token.)\\n"
      "Generating secret key on FIDO2 security token.\\n"
      "In order to allow secret key generation, please confirm presence on security token.\\n"
      f"New FIDO2 token enrolled as key slot {slot}.", file=sys.stderr)
if state["enroll"] == "fails at its end":
    sys.exit(1)
""",
    "systemctl": """
log()
""",
    "update-initramfs": """
log()
if state["update_fails"]:
    print("E: the hook failed", file=sys.stderr)
    sys.exit(1)
files = [f for k, f in INITRAMFS.items() if k not in state["initramfs_lacks"]]
if os.path.exists(ROOT + "/etc/uconsole-encrypt/request") and "request" not in state["initramfs_lacks"]:
    files.append("etc/uconsole-encrypt/request")
if state["encrypted"] and state["tokens"]:
    files += [f for k, f in KEY_PARTS.items() if k not in state["initramfs_lacks"]]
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
            f"/usr/lib/modules/{RELEASE}/modules.builtin": BUILTIN,
            f"/usr/lib/modules/{RELEASE_73}/modules.builtin": BUILTIN,
            "/" + PLUGIN: PLUGIN_NOTES,
        }
        # The header has the passphrase's key slot; keys: the security keys
        # that are plugged in; enroll: how systemd-cryptenroll ends when it
        # adds one (well, "fails", "slot only", "without pin", "without
        # touch", "fails at its end"); trial: whether the PIN typed at each
        # trial opening is the key's; wipe_leaves: systemd-cryptenroll
        # removes nothing; wipe_also: the key slots that it removes
        # besides; wipe_drops_token: the token that it removes besides,
        # without its key slot; luks1: the header is LUKS1, which cryptsetup
        # does not dump as JSON; token_tool: what fido2-token fails at
        # ("cannot list", "cannot open").
        self.state = {"root": ["/dev/mmcblk0p2", "ext4", FS_UUID], "partuuid": PARTUUID, "free": 44659187712,
                      "benchmark": True, "encrypted": False, "in_progress": False, "update_fails": False,
                      "initramfs_lacks": [], "cipher": "xchacha12,aes-adiantum-plain64",
                      "keyslots": ["0"], "tokens": {}, "keys": [], "enroll": "well", "trial": [],
                      "wipe_fails": False, "wipe_leaves": False, "wipe_also": [], "wipe_drops_token": "",
                      "luks1": False, "token_tool": ""}
        self.euid = 0
        self.terminal = True
        # Commands that are not installed.
        self.missing = []
        # Folders that stand where the program writes a file.
        self.folders = []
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

    def finished(self, keys=0, entry=None, names=()):
        """The encrypted system that --finish has set up, with the given
        number of security keys added, under the names given, and the
        initramfs built for it."""
        if key_names(*names):
            self.files[NAMES] = key_names(*names)
        self.state["encrypted"] = True
        self.state["root"] = ["/dev/mapper/root_crypt", "ext4", FS_UUID]
        self.files["/boot/firmware/cmdline.txt"] = CMDLINE_NEW
        self.files["/etc/crypttab"] = CRYPTTAB + (ENTRY if entry is None else entry)
        self.state["keyslots"] = [str(i) for i in range(keys + 1)]
        self.state["tokens"] = {str(i): key_token(str(i + 1)) for i in range(keys)}
        self.initramfs = {"files": list(INITRAMFS.values()) + ["cryptroot/crypttab"]
                          + (list(KEY_PARTS.values()) if keys else []),
                          "crypttab": ENTRY if entry is None else entry}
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
        for path in self.folders:
            os.makedirs(root + path)
        with open(os.path.join(where, "state.json"), "w") as f:
            json.dump(self.state, f)
        with open(os.path.join(where, "initramfs.json"), "w") as f:
            json.dump(self.initramfs, f)
        open(os.path.join(where, "calls"), "w").close()
        os.makedirs(os.path.join(where, "bin"))
        for name, body in STUBS.items():
            if name in self.missing:
                continue
            path = os.path.join(where, "bin", name)
            with open(path, "w", encoding="utf-8") as f:
                f.write(f"""#!{sys.executable}
import base64, json, os, sys
TEST = {where!r}
CREDENTIAL = {CREDENTIAL!r}
ROOT = TEST + "/root"
INITRAMFS = {INITRAMFS!r}
KEY_PARTS = {KEY_PARTS!r}
BENCHMARK = {BENCHMARK!r}
STATUS = {STATUS!r}
KEYSLOT = {KEYSLOT!r}
KEY_TOKEN = {TOKEN!r}
KEY_INFO = {KEY_INFO!r}
args = sys.argv[1:]
state = json.load(open(TEST + "/state.json"))
def log(*shown):
    with open(TEST + "/calls", "a") as f:
        f.write(" ".join([{name!r}] + list(shown or args)) + "\\n")
def save():
    with open(TEST + "/state.json", "w") as f:
        json.dump(state, f)
{body}""")
            os.chmod(path, 0o755)
        with open(os.path.join(where, "system.conf"), "w") as f:
            f.write(f"euid={self.euid}\nterminal={int(self.terminal)}\n")


class Result:
    def __init__(self, rc, out, err, files, modes, calls, state):
        self.rc, self.out, self.err, self.files, self.modes, self.calls = rc, out, err, files, modes, calls
        self.state = state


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
                if rel.startswith(("/sys/", "/usr/lib/modules/")) or rel == "/" + PLUGIN:
                    continue
                with open(full, encoding="utf-8") as f:
                    files[rel] = f.read()
                modes[rel] = stat.S_IMODE(os.stat(full).st_mode)
        with open(os.path.join(where, "calls"), encoding="utf-8") as f:
            calls = f.read().splitlines()
        with open(os.path.join(where, "state.json"), encoding="utf-8") as f:
            state = json.load(f)
        return Result(p.returncode, p.stdout, p.stderr, files, modes, calls, state)
    finally:
        shutil.rmtree(where)


FAILED = []


def case(name, result, rc, out, err, files, calls, modes=None, state=None):
    problems = []
    for key, value in (state or {}).items():
        if result.state.get(key) != value:
            problems.append(f"{key} after the command: expected {value!r}, got {result.state.get(key)!r}")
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
         "/dev/mmcblk0p2, open as /dev/mapper/root_crypt.\nNo security key is added; the passphrase alone unlocks "
         "it. Add a FIDO2 key with: sudo uconsole-encrypt --add-key NAME\n", "",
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
    entry = ENTRY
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

    keyed_first_start = TestSystem().encrypted()
    keyed_first_start.state["keyslots"] = ["0", "1"]
    keyed_first_start.state["tokens"] = {"0": key_token("1")}
    keyed_first_start.state["initramfs_lacks"] = ["plugin"]
    case("--finish finishes where a security key's parts are missing in the initramfs",
         run(keyed_first_start, "--finish"), 0,
         "Added root_crypt to /etc/crypttab.\n" + REBUILD + "The initramfs unlocks root_crypt from now on.\n", "",
         {"/boot/firmware/cmdline.txt": CMDLINE_NEW, "/etc/crypttab": CRYPTTAB + entry},
         [UPDATE, "lsinitramfs /boot/firmware/initramfs8", "unmkinitramfs /boot/firmware/initramfs8 <folder>"])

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

    # A security key.
    device = "/dev/mmcblk0p2"
    encrypted_line = ("The uConsole's system is encrypted: LUKS2, xchacha12,aes-adiantum-plain64, 256-bit key, on "
                      "/dev/mmcblk0p2, open as /dev/mapper/root_crypt.\n")
    kept = {"/boot/firmware/cmdline.txt": CMDLINE_NEW, "/etc/crypttab": CRYPTTAB + ENTRY}

    def with_names(*given):
        """The files of an encrypted system whose keys have these names."""
        return dict(kept, **({NAMES: key_names(*given)} if key_names(*given) else {}))

    case("status of an encrypted system with a security key", run(TestSystem().finished(keys=1)), 0,
         encrypted_line + "1 security key unlocks it as well, with the key's PIN and a touch. List them with: "
         "sudo uconsole-encrypt --list-keys\n", "", kept, [])
    case("status of an encrypted system with two security keys", run(TestSystem().finished(keys=2)), 0,
         encrypted_line + "2 security keys unlock it as well, with the key's PIN and a touch. List them with: "
         "sudo uconsole-encrypt --list-keys\n", "", kept, [])

    other_token = TestSystem().finished()
    other_token.state["keyslots"] = ["0", "1"]
    other_token.state["tokens"] = {"0": {"type": "systemd-tpm2", "keyslots": ["1"]}}
    case("status of an encrypted system with a token that is no security key's", run(other_token), 0,
         encrypted_line + "No security key is added; the passphrase alone unlocks it. Add a FIDO2 key with: "
         "sudo uconsole-encrypt --add-key NAME\n", "", kept, [])
    luks1 = TestSystem().finished()
    luks1.state["luks1"] = True
    case("status of an encrypted system whose header is not LUKS2", run(luks1), 0, encrypted_line, "", kept, [])

    def with_key(keys=0, names=(), **key):
        system = TestSystem().finished(keys=keys, names=names)
        system.state["keys"] = [security_key(**key)]
        return system

    def add_plan(tries="8 PIN tries", already="", name="keychain"):
        return f"""uconsole-encrypt adds the security key that is plugged in to the uConsole's
encrypted system, /dev/mmcblk0p2.
The key: Yubico YubiKey OTP+FIDO+CCID (/dev/hidraw2), with {tries} left. Its name here: "{name}".{already}

From then on a start with the key plugged in asks for the key's PIN and a
touch of the key. A start without it asks for the passphrase, which keeps
working: keep it, as it is the only way in without the key. The key locks
its PIN for good after 8 wrong ones in a row, so a start does not ask for
the PIN of a key with 2 or fewer tries left.

Adding the key asks for the system's passphrase, for the key's PIN, and for
two touches of the key, each when the key blinks. A trial then opens the
system's lock with the key: it asks for the PIN and a touch once more.

"""

    def enrolled(slot):
        return ("Initializing FIDO2 credential on security token.\n"
                "(Hint: This might require confirmation of user presence on security token.)\n"
                "Generating secret key on FIDO2 security token.\n"
                "In order to allow secret key generation, please confirm presence on security token.\n"
                f"New FIDO2 token enrolled as key slot {slot}.\n")

    def opening(asked, slot=None):
        """What cryptsetup says of a trial opening: of a right PIN with the
        key slot it unlocked, of a wrong one without."""
        return (f"{asked} requires PIN.\nAsking FIDO2 token for authentication.\n"
                "Please confirm presence on security token to unlock.\n"
                + (f"Key slot {slot} unlocked.\nCommand successful.\n" if slot else
                   "PIN of security token incorrect.\nNo token could be unlocked with this PIN.\n"
                   "Command failed with code -1 (wrong or missing parameters).\n"))

    look = ["fido2-token -L", "fido2-token -I /dev/hidraw2"]
    enroll = (f"systemd-cryptenroll --fido2-device=/dev/hidraw2 --fido2-with-client-pin=yes "
              f"--fido2-with-user-presence=yes {device}")

    def trial(number):
        return f"cryptsetup open --test-passphrase --token-only --token-id={number} --tries=1 {device}"

    def added_as(number, name="keychain"):
        return (f'Added as key {number}, "{name}". The next start asks for the key\'s PIN when the key is plugged '
                "in, and for the passphrase when it is not.\n")

    checked = ["lsinitramfs /boot/firmware/initramfs8", "unmkinitramfs /boot/firmware/initramfs8 <folder>"]
    trial_note = "\nThe trial: type the key's PIN once more, and touch the key when it blinks.\n"
    opens = "The key opens the system's lock.\n"
    one_more = "\nThe system has 1 security key already; this one comes on top."
    one_key = {"keyslots": ["0", "1"], "tokens": {"0": key_token("1")}}
    two_keys = {"keyslots": ["0", "1", "2"], "tokens": {"0": key_token("1"), "1": key_token("2")}}
    three_keys = {"keyslots": ["0", "1", "2", "3"],
                  "tokens": {"0": key_token("1"), "1": key_token("2"), "2": key_token("3")}}
    no_key = {"keyslots": ["0"], "tokens": {}}
    add = ("--add-key", "keychain")

    def expect_tries(name, result, tries):
        """The PIN tries that the key plugged in has after the command."""
        if result.state["keys"][0]["tries"] == tries:
            print(f"PASS {name}")
        else:
            FAILED.append(name)
            print(f"FAIL {name}: expected {tries}, got {result.state['keys'][0]['tries']}")

    case("--add-key", run(with_key(), *add, answer="yes\n"), 0,
         add_plan() + "Type yes to add it: " + trial_note + opens + REBUILD + added_as(1),
         enrolled(1) + opening("Token 0", slot=1), with_names("keychain"),
         look + [enroll, trial(0), UPDATE] + checked, modes={NAMES: 0o600}, state=one_key)
    case("--add-key --yes asks nothing", run(with_key(), *add, "--yes"), 0,
         add_plan() + trial_note + opens + REBUILD + added_as(1),
         enrolled(1) + opening("Token 0", slot=1), with_names("keychain"),
         look + [enroll, trial(0), UPDATE] + checked, state=one_key)
    case("--add-key answered no", run(with_key(), *add, answer="no\n"), 1,
         add_plan() + "Type yes to add it: Nothing changed.\n", "", kept, look, state=no_key)
    case("--add-key of a second security key",
         run(with_key(keys=1, names=("12345678",)), *add, "--yes"), 0,
         add_plan(already=one_more) + trial_note + opens + REBUILD + added_as(2),
         enrolled(2) + opening("Token 1", slot=2), with_names("12345678", "keychain"),
         look + [enroll, trial(1), UPDATE] + checked, modes={NAMES: 0o600}, state=two_keys)

    def key_refused(name, system, message, calls, *args, state=no_key, files=kept):
        case(name, run(system, *(args or add + ("--yes",))), 1, "", f"uconsole-encrypt: {message}\n", files,
             calls, state=state)

    # The name of a key.
    no_name = ("Give the key a name that tells it from the others, such as the serial number printed on it: "
               "sudo uconsole-encrypt --add-key NAME")
    def no_value(name, system, option, *args, state):
        """An option that came without its value: the program's options
        refuse it with their usage and the exit code 2, and nothing runs."""
        result = run(system, *args)
        refused = f"uconsole-encrypt: error: argument {option}: expected one argument\n"
        usage = result.err if result.err.startswith("usage: uconsole-encrypt ") and result.err.endswith(refused) else ""
        case(name, result, 2, "", usage or "usage: uconsole-encrypt ...\n" + refused, kept, [], state=state)

    no_value("--add-key without a name", with_key(), "--add-key", "--add-key", state=no_key)
    no_value("--add-key --yes without a name", with_key(), "--add-key", "--add-key", "--yes", state=no_key)
    key_refused("--add-key with an empty name", with_key(), no_name, [], "--add-key", "", "--yes")
    key_refused("--add-key with a name of spaces", with_key(), no_name, [], "--add-key", "  ", "--yes")
    no_such_name = "A key's name is up to 64 printable characters."
    key_refused("--add-key with a name of 65 characters", with_key(), no_such_name, [], "--add-key", "k" * 65,
                "--yes")
    key_refused("--add-key with a tab in the name", with_key(), no_such_name, [], "--add-key", "key\tchain", "--yes")
    sixty_four = "k" * 64
    case("--add-key with a name of 64 characters", run(with_key(), "--add-key", sixty_four, "--yes"), 0,
         add_plan(name=sixty_four) + trial_note + opens + REBUILD + added_as(1, sixty_four),
         enrolled(1) + opening("Token 0", slot=1), with_names(sixty_four),
         look + [enroll, trial(0), UPDATE] + checked, state=one_key)
    case("--add-key takes the spaces off the ends of a name, which need not be ASCII",
         run(with_key(), "--add-key", "  széf 2 ", "--yes"), 0,
         add_plan(name="széf 2") + trial_note + opens + REBUILD + added_as(1, "széf 2"),
         enrolled(1) + opening("Token 0", slot=1), with_names("széf 2"),
         look + [enroll, trial(0), UPDATE] + checked, state=one_key)
    key_refused("--add-key with the name of another key", with_key(keys=2, names=("12345678", "keychain")),
                'The key 2 has the name "keychain" already. Give this one another name.', [],
                state=two_keys, files=with_names("12345678", "keychain"))
    other_lines = with_key(keys=1)
    other_lines.files[NAMES] = (key_names("12345678") + "a line without a tab\n"
                                + f"{credential('7')}\tthe name of a key that is removed\n")
    case("--add-key keeps the names of the keys that are added, and no other line",
         run(other_lines, *add, "--yes"), 0,
         add_plan(already=one_more) + trial_note + opens + REBUILD + added_as(2),
         enrolled(2) + opening("Token 1", slot=2), with_names("12345678", "keychain"),
         look + [enroll, trial(1), UPDATE] + checked, state=two_keys)
    unwritable = "/etc/uconsole-encrypt/key-names cannot be written (Is a directory)."
    no_names = with_key()
    no_names.folders = [NAMES + ".new"]
    case("--add-key tells when the name cannot be saved", run(no_names, *add, "--yes"), 1,
         add_plan() + trial_note + opens,
         enrolled(1) + opening("Token 0", slot=1)
         + "uconsole-encrypt: The key is added as key 1 and opens the system's lock, but without its name, and the "
         f"initramfs is not rebuilt for it: {unwritable} When that is cleared up, remove the key and add it again: "
         "sudo uconsole-encrypt --remove-key 1\n", kept, look + [enroll, trial(0)], state=one_key)

    user = with_key()
    user.euid = 1000
    key_refused("--add-key by a user", user, "Run it as root: sudo uconsole-encrypt --add-key keychain", [])
    user_words = with_key()
    user_words.euid = 1000
    key_refused("--add-key of a name of two words by a user", user_words,
                "Run it as root: sudo uconsole-encrypt --add-key 'my key'", [], "--add-key", "my key", "--yes")
    piped = with_key()
    piped.terminal = False
    key_refused("--add-key without a terminal", piped,
                "Run it in a terminal on the uConsole: it asks for the security key's PIN, which is to be typed by "
                "you and seen by nobody else.", [])
    plain = TestSystem()
    plain.state["keys"] = [security_key()]
    key_refused("--add-key on a system that is not encrypted", plain,
                "The system is not encrypted; a security key unlocks an encrypted system. Encrypt it first with: "
                "sudo uconsole-encrypt --start", [], files=plain_files())
    unfinished_key = with_key()
    unfinished_key.state["in_progress"] = True
    key_refused("--add-key while the encryption is not finished", unfinished_key,
                "The encryption of /dev/mmcblk0p2 is not finished; restart the uConsole, with the charger connected, "
                "and it continues.", [])
    key_refused("--add-key without a security key plugged in", TestSystem().finished(),
                "No security key is plugged in. Plug it into the uConsole, and run this again.", ["fido2-token -L"])
    two_plugged = with_key()
    two_plugged.state["keys"].append(security_key(device="/dev/hidraw4"))
    key_refused("--add-key with two security keys plugged in", two_plugged,
                "2 security keys are plugged in (/dev/hidraw2, /dev/hidraw4). Leave one in, so that its PIN goes to "
                "no other key, and run this again.", ["fido2-token -L"])
    key_refused("--add-key of a key without the hmac-secret extension", with_key(hmac=False),
                "The security key Yubico YubiKey OTP+FIDO+CCID cannot unlock a disk: it lacks FIDO2's hmac-secret "
                "extension.", look)
    key_refused("--add-key of a key without a PIN", with_key(pin=False),
                "The security key Yubico YubiKey OTP+FIDO+CCID has no PIN yet. Without one, whoever holds the key "
                "and the uConsole opens the system. Set its PIN with: sudo fido2-token -S /dev/hidraw2\nThen run "
                "this again.", look)
    key_refused("--add-key of a key that does not tell its PIN tries", with_key(tries=None),
                "The security key Yubico YubiKey OTP+FIDO+CCID does not tell how many PIN tries it has left; "
                "uconsole-encrypt sends no PIN to such a key.", look)
    key_refused("--add-key of a key with a blocked PIN", with_key(tries=0),
                "The PIN of the security key Yubico YubiKey OTP+FIDO+CCID is blocked: it has no tries left. Only a "
                "reset of its FIDO2 function, which erases every login on it, makes it usable again.", look)

    bare = with_key()
    bare.missing = ["systemd-cryptenroll", "fido2-token"]
    key_refused("--add-key without the packages of a security key", bare,
                "A security key needs the packages fido2-tools and systemd-cryptsetup. Install with: "
                "sudo apt install fido2-tools systemd-cryptsetup", [])
    no_enroll = with_key()
    no_enroll.missing = ["systemd-cryptenroll"]
    key_refused("--add-key without systemd-cryptsetup", no_enroll,
                "A security key needs the package systemd-cryptsetup. Install with: sudo apt install "
                "systemd-cryptsetup", [])
    no_token_tool = with_key(keys=1)
    no_token_tool.missing = ["fido2-token"]
    key_refused("--test-key without fido2-tools", no_token_tool,
                "A security key needs the package fido2-tools. Install with: sudo apt install fido2-tools", [],
                "--test-key", state=one_key)
    no_enroll_remove = TestSystem().finished(keys=1)
    no_enroll_remove.missing = ["systemd-cryptenroll"]
    key_refused("--remove-key without systemd-cryptsetup", no_enroll_remove,
                "A security key needs the package systemd-cryptsetup. Install with: sudo apt install "
                "systemd-cryptsetup", [], "--remove-key", "1", "--yes", state=one_key)
    no_enroll_no_key = TestSystem().finished()
    no_enroll_no_key.missing = ["systemd-cryptenroll", "fido2-token", "fido2-assert"]
    case("--remove-key without a security key added needs no package", run(no_enroll_no_key, "--remove-key", "all"),
         0, "No security key is added; nothing to remove.\n", "", kept, [], state=no_key)

    cannot_list = with_key()
    cannot_list.state["token_tool"] = "cannot list"
    key_refused("--add-key when fido2-token cannot list the keys", cannot_list,
                "Looking for a security key failed: fido2-token -L ended with code 1:\n"
                "fido2-token: fido_dev_info_manifest: FIDO_ERR_INTERNAL (0x7f)", ["fido2-token -L"])
    cannot_open = with_key()
    cannot_open.state["token_tool"] = "cannot open"
    key_refused("--add-key when fido2-token cannot open the key", cannot_open,
                "Reading the security key failed: fido2-token -I /dev/hidraw2 ended with code 1:\n"
                "fido2-token: fido_dev_open /dev/hidraw2: FIDO_ERR_INTERNAL", look)

    few = ("The key has only 2 PIN tries left, and locks its PIN for good at 0; the right PIN sets them back. "
           "Type yes to go on: ")
    case("--add-key of a key with 2 PIN tries left asks first, with --yes too",
         run(with_key(tries=2), *add, "--yes", answer="yes\n"), 0,
         add_plan(tries="2 PIN tries") + few + trial_note + opens + REBUILD + added_as(1),
         enrolled(1) + opening("Token 0", slot=1), with_names("keychain"),
         look + [enroll, trial(0), UPDATE] + checked, state=one_key)
    case("--add-key of a key with 1 PIN try left, answered no",
         run(with_key(tries=1), *add, answer="no\n"), 1,
         add_plan(tries="1 PIN try") + few.replace("2 PIN tries", "1 PIN try") + "Nothing changed.\n", "", kept, look,
         state=no_key)
    case("--add-key of a key with 3 PIN tries left asks only whether to add it",
         run(with_key(tries=3), *add, answer="no\n"), 1,
         add_plan(tries="3 PIN tries") + "Type yes to add it: Nothing changed.\n", "", kept, look, state=no_key)

    failing = with_key()
    failing.state["enroll"] = "fails"
    case("--add-key when systemd-cryptenroll fails", run(failing, *add, "--yes"), 1, add_plan(),
         "Token action timeout. (User didn't interact with token quickly enough.)\n"
         "uconsole-encrypt: The key was not added: systemd-cryptenroll ended with code 1; its messages are above. "
         "Nothing changed.\n", kept, look + [enroll], state=no_key)
    slot_only = with_key()
    slot_only.state["enroll"] = "slot only"
    case("--add-key when systemd-cryptenroll leaves a key slot without a token",
         run(slot_only, *add, "--yes"), 1, add_plan(),
         "Failed to add FIDO2 JSON token to LUKS2 header: No space left on device\n"
         "uconsole-encrypt: The key was not added: systemd-cryptenroll ended with code 1; its messages are above. "
         "It left the key slot 1 behind; remove it with: sudo systemd-cryptenroll --wipe-slot=1 /dev/mmcblk0p2\n",
         kept, look + [enroll], state={"keyslots": ["0", "1"], "tokens": {}})
    fails_late = with_key()
    fails_late.state["enroll"] = "fails at its end"
    case("--add-key when systemd-cryptenroll fails after it wrote the token",
         run(fails_late, *add, "--yes"), 1, add_plan(),
         enrolled(1) + "uconsole-encrypt: The key was not added: systemd-cryptenroll ended with code 1; its messages "
         "are above. It left the key slot 1 behind; remove it with: sudo systemd-cryptenroll --wipe-slot=1 "
         "/dev/mmcblk0p2\n", kept, look + [enroll], state=one_key)
    without_pin = with_key()
    without_pin.state["enroll"] = "without pin"
    case("--add-key removes a key again that would open the system without its PIN",
         run(without_pin, *add, "--yes"), 1, add_plan(),
         "Requested to lock with PIN, but FIDO2 device /dev/hidraw2 does not support it, disabling.\n" + enrolled(1)
         + "uconsole-encrypt: The key was added so that it would open the system without its PIN or without a "
         "touch, which leaves the system to whoever holds the key; it was removed again. Nothing changed.\n",
         kept, look + [enroll, f"systemd-cryptenroll --wipe-slot=1 {device}"], state=no_key)

    without_touch = with_key()
    without_touch.state["enroll"] = "without touch"
    case("--add-key removes a key again that would open the system without a touch",
         run(without_touch, *add, "--yes"), 1, add_plan(),
         enrolled(1) + "uconsole-encrypt: The key was added so that it would open the system without its PIN or "
         "without a touch, which leaves the system to whoever holds the key; it was removed again. Nothing "
         "changed.\n", kept, look + [enroll, f"systemd-cryptenroll --wipe-slot=1 {device}"], state=no_key)
    luks1_key = with_key()
    luks1_key.state["luks1"] = True
    key_refused("--add-key on a system whose header is not LUKS2", luks1_key,
                "The LUKS2 header of /dev/mmcblk0p2 cannot be read.", [])
    tpm_and_key = with_key()
    tpm_and_key.state["keyslots"] = ["0", "1"]
    tpm_and_key.state["tokens"] = {"0": {"type": "systemd-tpm2", "keyslots": ["1"]}}
    case("--add-key next to a token that is no security key's", run(tpm_and_key, *add, "--yes"), 0,
         add_plan() + trial_note + opens + REBUILD + added_as(2), enrolled(2) + opening("Token 1", slot=2),
         dict(kept, **{NAMES: f"{credential('2')}\tkeychain\n"}), look + [enroll, trial(1), UPDATE] + checked,
         state={"keyslots": ["0", "1", "2"],
                "tokens": {"0": {"type": "systemd-tpm2", "keyslots": ["1"]}, "1": key_token("2")}})

    again = ("The key did not open the system's lock (cryptsetup ended with code 1); its messages are above. "
             "The key has 7 PIN tries left. Type yes to try again; anything else removes the key again: ")
    retried = with_key()
    retried.state["trial"] = [False, True]
    case("--add-key tries the trial again after a wrong PIN", run(retried, *add, "--yes", answer="yes\n"), 0,
         add_plan() + trial_note + again + opens + REBUILD + added_as(1),
         enrolled(1) + opening("Token 0") + opening("Token 0", slot=1), with_names("keychain"),
         look + [enroll, trial(0), "fido2-token -I /dev/hidraw2", trial(0), UPDATE] + checked, state=one_key)
    given_up = with_key()
    given_up.state["trial"] = [False]
    case("--add-key removes the key again when its trial is given up",
         run(given_up, *add, "--yes", answer="\n"), 1, add_plan() + trial_note + again,
         enrolled(1) + opening("Token 0") + "uconsole-encrypt: The key was removed again. Nothing changed.\n", kept,
         look + [enroll, trial(0), "fido2-token -I /dev/hidraw2", f"systemd-cryptenroll --wipe-slot=1 {device}"],
         state=no_key)

    stays = with_key(keys=1)
    stays.state["trial"] = [False]
    stays.state["wipe_leaves"] = True
    case("--add-key tells when the key it added cannot be removed again",
         run(stays, *add, "--yes", answer="no\n"), 1,
         add_plan(already=one_more) + trial_note + again,
         enrolled(2) + opening("Token 1") + "uconsole-encrypt: The key that was just added is still in the header "
         "of /dev/mmcblk0p2. Remove it with: sudo systemd-cryptenroll --wipe-slot=2 /dev/mmcblk0p2\n", kept,
         look + [enroll, trial(1), "fido2-token -I /dev/hidraw2", f"systemd-cryptenroll --wipe-slot=2 {device}"],
         state=two_keys)
    no_plugin = with_key()
    no_plugin.state["initramfs_lacks"] = ["plugin", "key-setup"]
    case("--add-key tells when the rebuilt initramfs cannot use the key",
         run(no_plugin, *add, "--yes"), 1, add_plan() + trial_note + opens + REBUILD,
         enrolled(1) + opening("Token 0", slot=1)
         + "uconsole-encrypt: The key is added, but the next start asks for the passphrase and not for the security "
         "key: /boot/firmware/initramfs8 lacks the security key's setup, cryptsetup's plugin for security keys "
         "(libcryptsetup-token-systemd-fido2.so). Find out why with: sudo uconsole-check\n", with_names("keychain"),
         look + [enroll, trial(0), UPDATE] + checked, state=one_key)
    no_rebuild = with_key()
    no_rebuild.state["update_fails"] = True
    case("--add-key tells when the initramfs cannot be rebuilt", run(no_rebuild, *add, "--yes"), 1,
         add_plan() + trial_note + opens + REBUILD,
         enrolled(1) + opening("Token 0", slot=1)
         + "uconsole-encrypt: The key is added, but a start cannot ask for it yet, and asks for the passphrase: "
         "Rebuilding the initramfs failed: update-initramfs -u -k all ended with code 1:\nE: the hook failed\n"
         "When that is cleared up, run: sudo update-initramfs -u -k all\n", with_names("keychain"),
         look + [enroll, trial(0), UPDATE], state=one_key)

    # --list-keys, which changes nothing: the keys by their key slots,
    # with their names, and the one that is plugged in, which is asked
    # without its PIN.
    def asked(number, key="/dev/hidraw2"):
        return f"fido2-assert -G -t up=false {key} <the credential of token {number}>"

    one_listed = ("1 security key unlocks the uConsole's encrypted system, /dev/mmcblk0p2, with the key's PIN and a "
                  "touch:\n")
    two_listed = ("2 security keys unlock the uConsole's encrypted system, /dev/mmcblk0p2, with the key's PIN and a "
                  "touch:\n")
    three_listed = ("3 security keys unlock the uConsole's encrypted system, /dev/mmcblk0p2, with the key's PIN and "
                    "a touch:\n")
    three_names = ("12345678", "keychain", None)
    three_lines = "  key 1  12345678\n  key 2  keychain\n  key 3  (no name)\n"
    key_product = "Yubico YubiKey OTP+FIDO+CCID"
    case("--list-keys", run(with_key(keys=3, names=three_names, holds=["1"]), "--list-keys"), 0,
         three_listed + "  key 1  12345678\n  key 2  keychain   plugged in now\n  key 3  (no name)\n", "",
         with_names(*three_names), ["fido2-token -L", asked(0), asked(1), asked(2)], state=three_keys)
    case("--list-keys of a key without a name that is plugged in", run(with_key(keys=1), "--list-keys"), 0,
         one_listed + "  key 1  (no name)  plugged in now\n", "", kept, ["fido2-token -L", asked(0)], state=one_key)
    case("--list-keys without a security key plugged in",
         run(TestSystem().finished(keys=3, names=three_names), "--list-keys"), 0,
         three_listed + three_lines + "No security key is plugged in now.\n", "", with_names(*three_names),
         ["fido2-token -L"], state=three_keys)
    case("--list-keys with a security key plugged in that is not added",
         run(with_key(keys=3, names=three_names, holds=[]), "--list-keys"), 0,
         three_listed + three_lines + f"The security key plugged in now, {key_product} (/dev/hidraw2), is none of "
         "them.\n", "", with_names(*three_names), ["fido2-token -L", asked(0), asked(1), asked(2)], state=three_keys)
    case("--list-keys with a security key that does not tell whether it holds a credential",
         run(with_key(keys=1, refuses="FIDO_ERR_PIN_REQUIRED"), "--list-keys"), 0,
         one_listed + "  key 1  (no name)\n" + f"The security key plugged in now, {key_product} (/dev/hidraw2), does "
         "not tell whether it is one of them: fido2-assert: fido_dev_get_assert: FIDO_ERR_PIN_REQUIRED\n", "", kept,
         ["fido2-token -L", asked(0)], state=one_key)
    case("--list-keys with a security key that fido2-assert fails for without a word",
         run(with_key(keys=1, refuses=""), "--list-keys"), 0,
         one_listed + "  key 1  (no name)\n" + f"The security key plugged in now, {key_product} (/dev/hidraw2), does "
         "not tell whether it is one of them: fido2-assert ended with code 3\n", "", kept,
         ["fido2-token -L", asked(0)], state=one_key)
    both_plugged = TestSystem().finished(keys=3, names=three_names)
    both_plugged.state["keys"] = [security_key(holds=["0"]), security_key(device="/dev/hidraw4", holds=["2"])]
    case("--list-keys with two security keys plugged in", run(both_plugged, "--list-keys"), 0,
         three_listed + "  key 1  12345678   plugged in now\n  key 2  keychain\n  key 3  (no name)  plugged in now\n",
         "", with_names(*three_names),
         ["fido2-token -L", asked(0), asked(1), asked(2)] + [asked(n, "/dev/hidraw4") for n in (0, 1, 2)],
         state=three_keys)
    one_of_two = TestSystem().finished(keys=3, names=three_names)
    one_of_two.state["keys"] = [security_key(holds=["0"]), security_key(device="/dev/hidraw4", holds=[])]
    case("--list-keys with two security keys plugged in, one of them not added", run(one_of_two, "--list-keys"), 0,
         three_listed + "  key 1  12345678   plugged in now\n  key 2  keychain\n  key 3  (no name)\n"
         + f"The security key plugged in now, {key_product} (/dev/hidraw4), is none of them.\n", "",
         with_names(*three_names),
         ["fido2-token -L", asked(0), asked(1), asked(2)] + [asked(n, "/dev/hidraw4") for n in (0, 1, 2)],
         state=three_keys)
    case("--list-keys of a security key that is added twice",
         run(with_key(keys=2, names=("first", "second")), "--list-keys"), 0,
         two_listed + "  key 1  first   plugged in now\n  key 2  second  plugged in now\n", "",
         with_names("first", "second"), ["fido2-token -L", asked(0), asked(1)], state=two_keys)
    by_slot = TestSystem().finished()
    by_slot.state["keyslots"] = ["0", "2", "10"]
    by_slot.state["tokens"] = {"0": key_token("10"), "1": key_token("2")}
    by_slot.state["keys"] = [security_key(holds=["0"])]
    by_slot.files[NAMES] = f"{credential('10')}\ttenth\n{credential('2')}\tsecond\n"
    case("--list-keys lists the keys by their key slots, as numbers", run(by_slot, "--list-keys"), 0,
         two_listed + "  key 2   second\n  key 10  tenth   plugged in now\n", "",
         dict(kept, **{NAMES: f"{credential('10')}\ttenth\n{credential('2')}\tsecond\n"}),
         ["fido2-token -L", asked(1), asked(0)], state={"keyslots": ["0", "2", "10"],
                                                         "tokens": {"0": key_token("10"), "1": key_token("2")}})
    tpm_next = TestSystem().finished()
    tpm_next.state["keyslots"] = ["0", "1", "2"]
    tpm_next.state["tokens"] = {"0": {"type": "systemd-tpm2", "keyslots": ["1"]}, "1": key_token("2")}
    tpm_next.state["keys"] = [security_key()]
    case("--list-keys next to a token that is no security key's", run(tpm_next, "--list-keys"), 0,
         one_listed + "  key 2  (no name)  plugged in now\n", "", kept, ["fido2-token -L", asked(1)],
         state={"keyslots": ["0", "1", "2"],
                "tokens": {"0": {"type": "systemd-tpm2", "keyslots": ["1"]}, "1": key_token("2")}})
    more_lines = TestSystem().finished(keys=2)
    more_lines.files[NAMES] = ("a line without a tab\n" + key_names(None, "keychain")
                               + f"{credential('7')}\tthe name of a key that is removed\n")
    case("--list-keys takes the names of the keys that are added from the file, and leaves the file as it is",
         run(more_lines, "--list-keys"), 0,
         two_listed + "  key 1  (no name)\n  key 2  keychain\n" + "No security key is plugged in now.\n", "",
         dict(kept, **{NAMES: "a line without a tab\n" + key_names(None, "keychain")
                       + f"{credential('7')}\tthe name of a key that is removed\n"}), ["fido2-token -L"],
         state=two_keys)
    no_text = TestSystem().finished(keys=1)
    no_text.state["tokens"]["0"]["fido2-credential"] = ["no", "text"]
    no_text.files[NAMES] = key_names("keychain")
    case("--list-keys of a token whose credential is no text", run(no_text, "--list-keys"), 0,
         one_listed + "  key 1  (no name)\n" + "No security key is plugged in now.\n", "", with_names("keychain"),
         ["fido2-token -L"])
    for tool in ("fido2-token", "fido2-assert"):
        no_tool = with_key(keys=1)
        no_tool.missing = [tool]
        case(f"--list-keys without {tool}", run(no_tool, "--list-keys"), 0,
             one_listed + "  key 1  (no name)\n" + "Which of them is plugged in now is not told: A security key "
             "needs the package fido2-tools. Install with: sudo apt install fido2-tools\n", "", kept, [],
             state=one_key)
    list_fails = with_key(keys=1)
    list_fails.state["token_tool"] = "cannot list"
    case("--list-keys when fido2-token cannot list the keys", run(list_fails, "--list-keys"), 0,
         one_listed + "  key 1  (no name)\n" + "Which of them is plugged in now is not told: Looking for a security "
         "key failed: fido2-token -L ended with code 1:\nfido2-token: fido_dev_info_manifest: FIDO_ERR_INTERNAL "
         "(0x7f)\n", "", kept, ["fido2-token -L"], state=one_key)
    case("--list-keys without a security key added", run(with_key(), "--list-keys"), 0,
         "No security key is added; the passphrase alone unlocks the system. Add a FIDO2 key with: "
         "sudo uconsole-encrypt --add-key NAME\n", "", kept, [], state=no_key)
    user_list = with_key(keys=1)
    user_list.euid = 1000
    key_refused("--list-keys by a user", user_list, "Run it as root: sudo uconsole-encrypt --list-keys", [],
                "--list-keys", state=one_key)
    key_refused("--list-keys on a system that is not encrypted", TestSystem(),
                "The system is not encrypted; a security key unlocks an encrypted system. Encrypt it first with: "
                "sudo uconsole-encrypt --start", [], "--list-keys", files=plain_files())
    luks1_list = with_key()
    luks1_list.state["luks1"] = True
    key_refused("--list-keys on a system whose header is not LUKS2", luks1_list,
                "The LUKS2 header of /dev/mmcblk0p2 cannot be read.", [], "--list-keys")

    # --test-key, which asks for the PIN and gives it to one token at a time.
    def of_token(number):
        return f"cryptsetup open --test-passphrase --token-only --token-id={number} {device}"

    tries_now = "fido2-token -I /dev/hidraw2"
    has = "The security key Yubico YubiKey OTP+FIDO+CCID (/dev/hidraw2) has {} left.\n"
    asks = "PIN of the security key: Touch the key when it blinks.\n"
    right_pin, other_pin = "24681357\n", "13572468\n"

    tested = run(with_key(keys=1, tries=6), "--test-key", answer=right_pin)
    case("--test-key", tested, 0,
         has.format("6 PIN tries") + asks + "The key opens the system's lock: it is key 1. The key has 8 PIN tries "
         "left.\n", "", kept, look + [of_token(0), tries_now], state=one_key)
    tested = run(with_key(keys=1), "--test-key", answer=other_pin)
    case("--test-key with a PIN that is not the key's", tested, 1, has.format("8 PIN tries") + asks,
         "uconsole-encrypt: That PIN is not the key's. The key has 7 PIN tries left.\n", kept,
         look + [of_token(0), tries_now], state=one_key)
    twice = with_key(keys=2)
    tested = run(twice, "--test-key", answer=other_pin)
    case("--test-key of a key that is added twice, with a PIN that is not the key's: no second token gets it",
         tested, 1, has.format("8 PIN tries") + asks,
         "uconsole-encrypt: That PIN is not the key's. The key has 7 PIN tries left.\n", kept,
         look + [of_token(0), tries_now], state=two_keys)
    expect_tries("the tries of that key afterwards", tested, 7)
    second = with_key(keys=2, names=("12345678", "keychain"), holds=["1"])
    tested = run(second, "--test-key", answer=right_pin)
    case("--test-key of the second of two keys goes on to its token, and tells its number and name", tested, 0,
         has.format("8 PIN tries") + asks + "The key opens the system's lock: it is key 2, \"keychain\". The key has "
         "8 PIN tries left.\n", "", with_names("12345678", "keychain"),
         look + [of_token(0), tries_now, of_token(1), tries_now], state=two_keys)
    slot_order = with_key(holds=["0"])
    slot_order.state["keyslots"] = ["0", "1", "2"]
    slot_order.state["tokens"] = {"0": key_token("2"), "1": key_token("1")}
    case("--test-key tries the keys by their key slots, and tells the key's number, which is its key slot's",
         run(slot_order, "--test-key", answer=right_pin), 0,
         has.format("8 PIN tries") + asks + "The key opens the system's lock: it is key 2. The key has 8 PIN tries "
         "left.\n", "", kept, look + [of_token(1), tries_now, of_token(0), tries_now],
         state={"keyslots": ["0", "1", "2"], "tokens": {"0": key_token("2"), "1": key_token("1")}})
    stranger = with_key(keys=1, holds=[])
    case("--test-key of a key that is not added", run(stranger, "--test-key", answer=right_pin), 1,
         has.format("8 PIN tries") + asks,
         "uconsole-encrypt: The key did not open the system's lock. The key has 8 PIN tries left. cryptsetup said:\n"
         "Token 0 requires PIN.\nToken 0 requires additional missing resource.\n"
         "Command failed with code -1 (wrong or missing parameters).\n", kept, look + [of_token(0), tries_now],
         state=one_key)
    untouched = with_key(keys=1, tries=5, touched=False)
    case("--test-key of a key that is not touched", run(untouched, "--test-key", answer=right_pin), 1,
         has.format("5 PIN tries") + asks,
         "uconsole-encrypt: The key did not open the system's lock. The key has 8 PIN tries left. cryptsetup said:\n"
         "Token 0 requires PIN.\nAsking FIDO2 token for authentication.\n"
         "Please confirm presence on security token to unlock.\n"
         "Token action timeout. (User didn't interact with token quickly enough.)\n"
         "Command failed with code -1 (wrong or missing parameters).\n", kept, look + [of_token(0), tries_now],
         state=one_key)
    case("--test-key without a PIN", run(with_key(keys=1), "--test-key", answer="\n"), 1,
         has.format("8 PIN tries") + "PIN of the security key: Nothing tried.\n", "", kept, look, state=one_key)
    case("--test-key of a key with 2 PIN tries left, answered no",
         run(with_key(keys=1, tries=2), "--test-key", answer="no\n"), 1,
         has.format("2 PIN tries") + few + "Nothing tried.\n", "", kept, look, state=one_key)
    case("--test-key of a key with 2 PIN tries left, answered yes",
         run(with_key(keys=1, tries=2), "--test-key", answer="yes\n" + right_pin), 0,
         has.format("2 PIN tries") + few + asks + "The key opens the system's lock: it is key 1. The key has 8 PIN "
         "tries left.\n", "", kept, look + [of_token(0), tries_now], state=one_key)
    key_refused("--test-key without a security key added", with_key(),
                "No security key is added. Add the one plugged in with: sudo uconsole-encrypt --add-key NAME", [],
                "--test-key")
    key_refused("--test-key without a security key plugged in", TestSystem().finished(keys=1),
                "No security key is plugged in. Plug it into the uConsole, and run this again.", ["fido2-token -L"],
                "--test-key", state=one_key)
    piped_test = with_key(keys=1)
    piped_test.terminal = False
    key_refused("--test-key without a terminal", piped_test,
                "Run it in a terminal on the uConsole: it asks for the security key's PIN, which is to be typed by "
                "you and seen by nobody else.", [], "--test-key", state=one_key)
    user_test = with_key(keys=1)
    user_test.euid = 1000
    key_refused("--test-key by a user", user_test, "Run it as root: sudo uconsole-encrypt --test-key", [],
                "--test-key", state=one_key)

    # --remove-key, which needs no key: of one key by its number, which is
    # a security key's and no other key slot's, or of every key for "all".
    alone = "From then on the passphrase alone unlocks the system: make sure that you\nknow it."
    one_stays = "The passphrase keeps unlocking the system, and so does the other security key."
    two_stay = "The passphrase keeps unlocking the system, and so do the other 2 security keys."

    def remove_plan(which, stays=alone):
        return f"""uconsole-encrypt removes {which} from the uConsole's encrypted system,
/dev/mmcblk0p2.

{stays}

"""

    def wipe(slots):
        return f"systemd-cryptenroll --wipe-slot={slots} {device}"

    removed = "Removed. The passphrase alone unlocks the system now.\n"
    removed_one_stays = "Removed. The passphrase unlocks the system as before, and so does the other security key.\n"
    removed_two_stay = "Removed. The passphrase unlocks the system as before, and so do the other 2 security keys.\n"
    second_gone = {"keyslots": ["0", "1", "3"], "tokens": {"0": key_token("1"), "2": key_token("3")}}
    first_gone = {"keyslots": ["0", "2"], "tokens": {"1": key_token("2")}}
    all_named = ("12345678", "keychain", "safe")
    case("--remove-key of one of three security keys",
         run(TestSystem().finished(keys=3, names=all_named), "--remove-key", "2", answer="yes\n"), 0,
         remove_plan('the security key 2, "keychain",', two_stay) + "Type yes to remove it: " + removed_two_stay, "",
         with_names("12345678", None, "safe"), [wipe("2")], modes={NAMES: 0o600}, state=second_gone)
    case("--remove-key --yes of a security key without a name",
         run(TestSystem().finished(keys=2), "--remove-key", "1", "--yes"), 0,
         remove_plan("the security key 1", one_stays) + removed_one_stays, "", kept, [wipe("1")], state=first_gone)
    case("--remove-key of the only security key",
         run(TestSystem().finished(keys=1, names=("keychain",)), "--remove-key", "1", "--yes"), 0,
         remove_plan('the security key 1, "keychain",') + REBUILD + removed, "", kept, [wipe("1"), UPDATE],
         state=no_key)
    case("--remove-key answered no",
         run(TestSystem().finished(keys=3, names=all_named), "--remove-key", "2", answer="no\n"), 1,
         remove_plan('the security key 2, "keychain",', two_stay) + "Type yes to remove it: Nothing changed.\n", "",
         with_names(*all_named), [], state=three_keys)
    ten = TestSystem().finished()
    ten.state["keyslots"] = ["0", "2", "10"]
    ten.state["tokens"] = {"0": key_token("10"), "1": key_token("2")}
    ten.files[NAMES] = f"{credential('10')}\ttenth\n{credential('2')}\tsecond\n"
    case("--remove-key of the key of a key slot with two digits",
         run(ten, "--remove-key", "10", "--yes"), 0,
         remove_plan('the security key 10, "tenth",', one_stays) + removed_one_stays, "",
         dict(kept, **{NAMES: f"{credential('2')}\tsecond\n"}), [wipe("10")],
         state={"keyslots": ["0", "2"], "tokens": {"1": key_token("2")}})

    which_key = ("Tell which security key to remove: its number in the list of sudo uconsole-encrypt --list-keys, or "
                 "all for every one. For example: sudo uconsole-encrypt --remove-key 1")
    no_value("--remove-key without a number", TestSystem().finished(keys=2), "--remove-key", "--remove-key",
             state=two_keys)
    no_value("--remove-key --yes without a number", TestSystem().finished(keys=2), "--remove-key", "--remove-key",
             "--yes", state=two_keys)
    for word, said in (("", "with an empty number"), ("first", "with a word"), ("1,2", "with two numbers"),
                       ("-1", "with a number below 0"), ("ALL", "with ALL")):
        key_refused(f"--remove-key {said}", TestSystem().finished(keys=2), which_key, [], "--remove-key", word,
                    "--yes", state=two_keys)

    def no_such_key(number):
        return f"No security key has the number {number}. The keys and their numbers: sudo uconsole-encrypt --list-keys"

    key_refused("--remove-key of the passphrase's key slot", TestSystem().finished(keys=2), no_such_key(0), [],
                "--remove-key", "0", "--yes", state=two_keys)
    key_refused("--remove-key of a number that no key slot has", TestSystem().finished(keys=2), no_such_key(7), [],
                "--remove-key", "7", "--yes", state=two_keys)
    key_refused("--remove-key of a number written in another way", TestSystem().finished(keys=2), no_such_key("01"),
                [], "--remove-key", "01", "--yes", state=two_keys)
    ten_again = TestSystem().finished()
    ten_again.state["keyslots"] = ["0", "2", "10"]
    ten_again.state["tokens"] = {"0": key_token("10"), "1": key_token("2")}
    key_refused("--remove-key of a number that is a part of a key's number", ten_again, no_such_key(1), [],
                "--remove-key", "1", "--yes",
                state={"keyslots": ["0", "2", "10"], "tokens": {"0": key_token("10"), "1": key_token("2")}})
    tpm_slot = TestSystem().finished()
    tpm_slot.state["keyslots"] = ["0", "1", "2"]
    tpm_slot.state["tokens"] = {"0": {"type": "systemd-tpm2", "keyslots": ["1"]}, "1": key_token("2")}
    key_refused("--remove-key of the key slot of a token that is no security key's", tpm_slot, no_such_key(1), [],
                "--remove-key", "1", "--yes",
                state={"keyslots": ["0", "1", "2"],
                       "tokens": {"0": {"type": "systemd-tpm2", "keyslots": ["1"]}, "1": key_token("2")}})
    case("--remove-key all next to a token that is no security key's",
         run(tpm_slot, "--remove-key", "all", "--yes"), 0, remove_plan("the security key") + REBUILD + removed, "",
         kept, [wipe("fido2"), UPDATE],
         state={"keyslots": ["0", "1"], "tokens": {"0": {"type": "systemd-tpm2", "keyslots": ["1"]}}})

    case("--remove-key all", run(TestSystem().finished(keys=1, names=("keychain",)), "--remove-key", "all",
                                 answer="yes\n"), 0,
         remove_plan("the security key") + "Type yes to remove it: " + REBUILD + removed, "", kept,
         [wipe("fido2"), UPDATE], state=no_key)
    case("--remove-key all --yes of three security keys",
         run(TestSystem().finished(keys=3, names=all_named), "--remove-key", "all", "--yes"), 0,
         remove_plan("the 3 security keys") + REBUILD + removed, "", kept, [wipe("fido2"), UPDATE], state=no_key)
    case("--remove-key all answered no",
         run(TestSystem().finished(keys=2, names=("12345678", "keychain")), "--remove-key", "all", answer="no\n"), 1,
         remove_plan("the 2 security keys") + "Type yes to remove them: Nothing changed.\n", "",
         with_names("12345678", "keychain"), [], state=two_keys)
    for which in ("all", "1"):
        case(f"--remove-key {which} without a security key added",
             run(TestSystem().finished(), "--remove-key", which), 0, "No security key is added; nothing to remove.\n",
             "", kept, [], state=no_key)
    last_slot = TestSystem().finished(keys=1)
    last_slot.state["wipe_fails"] = True
    case("--remove-key when systemd-cryptenroll refuses", run(last_slot, "--remove-key", "1", "--yes"), 1,
         remove_plan("the security key 1"),
         "uconsole-encrypt: Removing the security key failed: systemd-cryptenroll --wipe-slot=1 /dev/mmcblk0p2 "
         "ended with code 1:\nWipe operation would leave no valid slots around, can't allow that, sorry.\n", kept,
         [wipe("1")], state=one_key)

    def not_as_it_was(holds, was_to_hold):
        return (f"uconsole-encrypt: After systemd-cryptenroll the header of /dev/mmcblk0p2 is not as it was to be: "
                f"it holds {holds}, and was to hold {was_to_hold}. Make sure before a restart that the passphrase "
                "unlocks the system: sudo cryptsetup open --test-passphrase /dev/mmcblk0p2\n")

    leaves = TestSystem().finished(keys=2, names=("12345678", "keychain"))
    leaves.state["wipe_leaves"] = True
    case("--remove-key tells when systemd-cryptenroll left the security key", run(leaves, "--remove-key", "1", "--yes"),
         1, remove_plan('the security key 1, "12345678",', one_stays),
         not_as_it_was("the key slots 0, 1, 2 and the tokens 0, 1", "the key slots 0, 2 and the tokens 1"),
         with_names("12345678", "keychain"), [wipe("1")], state=two_keys)
    leaves_all = TestSystem().finished(keys=2)
    leaves_all.state["wipe_leaves"] = True
    case("--remove-key all tells when systemd-cryptenroll left the security keys",
         run(leaves_all, "--remove-key", "all", "--yes"), 1, remove_plan("the 2 security keys"),
         not_as_it_was("the key slots 0, 1, 2 and the tokens 0, 1", "the key slots 0 and the tokens none"), kept,
         [wipe("fido2")], state=two_keys)
    takes_more = TestSystem().finished(keys=2)
    takes_more.state["wipe_also"] = ["0"]
    case("--remove-key tells when systemd-cryptenroll removed another key slot as well",
         run(takes_more, "--remove-key", "1", "--yes"), 1, remove_plan("the security key 1", one_stays),
         not_as_it_was("the key slots 2 and the tokens 1", "the key slots 0, 2 and the tokens 1"), kept, [wipe("1")],
         state={"keyslots": ["2"], "tokens": {"1": key_token("2")}})
    drops_token = TestSystem().finished(keys=2)
    drops_token.state["wipe_drops_token"] = "1"
    case("--remove-key tells when systemd-cryptenroll removed another token as well",
         run(drops_token, "--remove-key", "1", "--yes"), 1, remove_plan("the security key 1", one_stays),
         not_as_it_was("the key slots 0, 2 and the tokens none", "the key slots 0, 2 and the tokens 1"), kept,
         [wipe("1")], state={"keyslots": ["0", "2"], "tokens": {}})
    ten_stays = TestSystem().finished()
    ten_stays.state["keyslots"] = ["0", "2", "10"]
    ten_stays.state["tokens"] = {"0": key_token("10"), "1": key_token("2")}
    ten_stays.state["wipe_leaves"] = True
    case("--remove-key tells the key slots and tokens of such a header in the order of their numbers",
         run(ten_stays, "--remove-key", "10", "--yes"), 1, remove_plan("the security key 10", one_stays),
         not_as_it_was("the key slots 0, 2, 10 and the tokens 0, 1", "the key slots 0, 2 and the tokens 1"), kept,
         [wipe("10")], state={"keyslots": ["0", "2", "10"], "tokens": {"0": key_token("10"), "1": key_token("2")}})
    two_slots = TestSystem().finished()
    two_slots.state["keyslots"] = ["0", "2", "10"]
    two_slots.state["tokens"] = {"0": dict(key_token("10"), keyslots=["10", "2"])}
    case("--remove-key of a security key whose token has two key slots removes both",
         run(two_slots, "--remove-key", "2", "--yes"), 0, remove_plan("the security key 10,2") + REBUILD + removed,
         "", kept, [wipe("2,10"), UPDATE], state=no_key)
    names_stay = TestSystem().finished(keys=2, names=("12345678", "keychain"))
    names_stay.folders = [NAMES + ".new"]
    case("--remove-key tells when the names cannot be saved", run(names_stay, "--remove-key", "1", "--yes"), 1,
         remove_plan('the security key 1, "12345678",', one_stays),
         "uconsole-encrypt: Removed from the header of /dev/mmcblk0p2, but not from the names of the keys: "
         f"{unwritable}\n", with_names("12345678", "keychain"), [wipe("1")], state=first_gone)
    stale = TestSystem().finished(keys=1, names=("keychain",))
    stale.state["update_fails"] = True
    case("--remove-key when the initramfs cannot be rebuilt", run(stale, "--remove-key", "1", "--yes"), 1,
         remove_plan('the security key 1, "keychain",') + REBUILD,
         "uconsole-encrypt: Removed: the passphrase alone unlocks the system now. Rebuilding the initramfs failed: "
         "update-initramfs -u -k all ended with code 1:\nE: the hook failed\nThe initramfs still holds what a "
         "start with a security key needs, which does nothing now.\n", kept, [wipe("1"), UPDATE], state=no_key)
    for which in ("1", "all"):
        user_remove = TestSystem().finished(keys=1)
        user_remove.euid = 1000
        key_refused(f"--remove-key {which} by a user", user_remove,
                    f"Run it as root: sudo uconsole-encrypt --remove-key {which}", [], "--remove-key", which,
                    state=one_key)
    key_refused("--remove-key on a system that is not encrypted", TestSystem(),
                "The system is not encrypted; a security key unlocks an encrypted system. Encrypt it first with: "
                "sudo uconsole-encrypt --start", [], "--remove-key", "1", files=plain_files())

    # --key-setup, which the initramfs hook asks at every build.
    case("--key-setup on a system that is not encrypted", run(TestSystem(), "--key-setup"), 0, "", "", plain_files(),
         [])
    case("--key-setup on an encrypted system without a security key", run(TestSystem().finished(), "--key-setup"), 0,
         "", "", kept, [])
    setup = f"DEVICE=/dev/mmcblk0p2\nSOURCE=PARTUUID={PARTUUID}\nNAME=root_crypt\n"
    case("--key-setup on an encrypted system with a security key", run(TestSystem().finished(keys=1), "--key-setup"),
         0, setup, "", kept, [])
    case("--key-setup with two security keys", run(TestSystem().finished(keys=2), "--key-setup"), 0, setup, "",
         kept, [])
    no_partition = TestSystem().finished(keys=1)
    no_partition.state["partuuid"] = ""
    case("--key-setup of a device that is no partition", run(no_partition, "--key-setup"), 0, "", "", kept, [])

    # --check-initramfs where a security key is added.
    key_head = (f"  /boot/firmware/initramfs8: {{n}} files, for the kernel {RELEASE}\n"
                f"  /boot/firmware/cmdline.txt: root=UUID={FS_UUID}\n  its cryptroot opens root_crypt\n"
                "  security keys added: {keys}\n")
    whole = len(INITRAMFS) + 1 + len(KEY_PARTS)
    case("--check-initramfs with a security key", run(TestSystem().finished(keys=1), "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n" + key_head.format(n=whole, keys=1), "", kept, checked)

    def keyless(keys=1, lacks=tuple(KEY_PARTS)):
        system = TestSystem().finished(keys=keys)
        system.initramfs["files"] = [f for f in system.initramfs["files"]
                                     if f not in [KEY_PARTS[part] for part in lacks]]
        return system

    passphrase_only = ("the next start asks for the passphrase and not for the security key: "
                       "/boot/firmware/initramfs8 lacks ")
    all_parts = ("the security key's setup, fido2-token, cryptsetup's plugin for security keys "
                 "(libcryptsetup-token-systemd-fido2.so)")
    case("--check-initramfs with a security key and an initramfs built before it was added",
         run(keyless(), "--check-initramfs"), 0,
         "warning: " + passphrase_only + all_parts + "\n" + key_head.format(n=len(INITRAMFS) + 1, keys=1), "", kept,
         checked)
    no_script = TestSystem().finished(keys=1)
    no_script.initramfs["files"].remove(INITRAMFS["script"])
    case("--check-initramfs with a security key and an initramfs without uconsole-encrypt's script",
         run(no_script, "--check-initramfs"), 0,
         "warning: " + passphrase_only + "uconsole-encrypt's script\n" + key_head.format(n=whole - 1, keys=1), "",
         kept, checked)
    case("--check-initramfs with two security keys and such an initramfs", run(keyless(keys=2), "--check-initramfs"),
         0, "warning: " + passphrase_only.replace("security key:", "security keys:") + all_parts + "\n"
         + key_head.format(n=len(INITRAMFS) + 1, keys=2), "", kept, checked)
    case("--check-initramfs without the library that the plugin names",
         run(keyless(lacks=("libfido2-link", "libfido2")), "--check-initramfs"), 0,
         "warning: " + passphrase_only + "the library that the plugin loads (libfido2.so.1)\n"
         + key_head.format(n=whole - 2, keys=1), "", kept, checked)
    case("--check-initramfs takes the library by the name in the plugin's note, not by another",
         run(keyless(lacks=("libfido2-link",)), "--check-initramfs"), 0,
         "warning: " + passphrase_only + "the library that the plugin loads (libfido2.so.1)\n"
         + key_head.format(n=whole - 1, keys=1), "", kept, checked)
    other_name = TestSystem().finished(keys=1)
    other_name.files["/" + PLUGIN] = PLUGIN_NOTES.replace("libfido2.so.1", "libfido2.so.2")
    case("--check-initramfs wants the library that a newer plugin names",
         run(other_name, "--check-initramfs"), 0,
         "warning: " + passphrase_only + "the library that the plugin loads (libfido2.so.2)\n"
         + key_head.format(n=whole, keys=1), "", kept, checked)
    no_note = TestSystem().finished(keys=1)
    no_note.files["/" + PLUGIN] = "a plugin without notes"
    case("--check-initramfs with a plugin that names no library takes any libfido2",
         run(no_note, "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n" + key_head.format(n=whole, keys=1), "", kept, checked)
    no_note_no_library = keyless(lacks=("libfido2-link", "libfido2"))
    no_note_no_library.files["/" + PLUGIN] = "a plugin without notes"
    case("--check-initramfs with a plugin that names no library, without libfido2",
         run(no_note_no_library, "--check-initramfs"), 0,
         "warning: " + passphrase_only + "the library libfido2\n" + key_head.format(n=whole - 2, keys=1), "", kept,
         checked)
    as_modules = TestSystem().finished(keys=1)
    as_modules.files[f"/usr/lib/modules/{RELEASE}/modules.builtin"] = "kernel/drivers/hid/hid.ko\n"
    case("--check-initramfs wants the drivers of a USB key where the kernel has them as modules",
         run(as_modules, "--check-initramfs"), 0,
         "warning: " + passphrase_only + "the USB driver usbhid, the driver hid-generic\n"
         + key_head.format(n=whole, keys=1), "", kept, checked)
    as_modules.initramfs["files"] += [MODULES + "drivers/hid/usbhid/usbhid.ko.xz",
                                      MODULES + "drivers/hid/hid-generic.ko.xz"]
    case("--check-initramfs takes those drivers as modules in the initramfs",
         run(as_modules, "--check-initramfs"), 0,
         "ok: the next start unlocks the system\n" + key_head.format(n=whole + 2, keys=1), "", kept, checked)
    own_script = keyless()
    own_script.files["/etc/uconsole-encrypt/request"] = REQUEST
    own_script.initramfs = {"files": list(INITRAMFS.values()) + ["etc/uconsole-encrypt/request"], "crypttab": ""}
    case("--check-initramfs names both what is unfinished and what the key lacks",
         run(own_script, "--check-initramfs"), 0,
         "warning: the setup of the encryption is not finished: uconsole-encrypt's own script opens root_crypt, as "
         "cryptroot has no entry for it yet; "
         + passphrase_only + all_parts + f"\n  /boot/firmware/initramfs8: {len(INITRAMFS) + 1} files, for the kernel "
         f"{RELEASE}\n  /boot/firmware/cmdline.txt: root=UUID={FS_UUID}\n  its cryptroot opens nothing\n"
         "  security keys added: 1\n", "", dict(kept, **{"/etc/uconsole-encrypt/request": REQUEST}), checked)
    no_panel = keyless()
    no_panel.initramfs["files"].remove(INITRAMFS["panel"])
    case("--check-initramfs puts a start that cannot unlock the system before the key",
         run(no_panel, "--check-initramfs"), 1,
         "problem: the next start cannot unlock the system: /boot/firmware/initramfs8 lacks the panel driver "
         "panel-cwu50\n" + key_head.format(n=len(INITRAMFS), keys=1), "", kept, checked)
    hook_calls = [f"lsinitramfs {new_initrd}", f"unmkinitramfs {new_initrd} <folder>"]
    case("the update-initramfs hook says nothing of an initramfs that can use the security key",
         run(TestSystem().finished(keys=1), *hook_args), 0, "", "", kept, hook_calls)
    case("the update-initramfs hook tells, without failing, when a start could not use the security key",
         run(keyless(), *hook_args), 0, "",
         f"\nuconsole-encrypt: with {new_initrd}, the next start asks for the passphrase and not for the security "
         f"key: {new_initrd} lacks {all_parts}.\nuconsole-encrypt: The passphrase unlocks the system as before. "
         "Find out why with: sudo uconsole-check\n\n", kept, hook_calls)
    case("the update-initramfs hook warns of a start that cannot unlock the system, and not of the key",
         run(no_panel, *hook_args), 0, "",
         "\nuconsole-encrypt: WARNING: DO NOT RESTART THE UCONSOLE until this is cleared up:\n"
         f"uconsole-encrypt: with {new_initrd}, the next start cannot unlock the system: {new_initrd} lacks the "
         "panel driver panel-cwu50.\nuconsole-encrypt: Find out why with: sudo uconsole-check\n\n", kept, hook_calls)

    # --upgrade: the entry in /etc/crypttab that an earlier version wrote.
    gets_option = ("uconsole-encrypt: root_crypt in /etc/crypttab has the option x-initrd.attach now, so that "
                   "systemd does not try to close the system's device at a shutdown.\n")
    case("--upgrade gives the entry of an earlier version the option x-initrd.attach",
         run(TestSystem().finished(entry=OLD_ENTRY), "--upgrade"), 0, gets_option, "", kept, [])
    running = TestSystem().finished(entry=OLD_ENTRY)
    running.files["/run/systemd/system/.keep"] = ""
    case("--upgrade has a running systemd read the entry again", run(running, "--upgrade"), 0, gets_option, "",
         dict(kept, **{"/run/systemd/system/.keep": ""}), ["systemctl daemon-reload"])
    case("--upgrade leaves an entry that has the option", run(TestSystem().finished(), "--upgrade"), 0, "", "", kept,
         [])
    own_options = ("# the system\nroot_crypt  UUID=" + LUKS_UUID + "  none  luks,discard,tries=0  \n"
                   "other\t/dev/sda1\tnone\tluks\n")
    changed = TestSystem().finished()
    changed.files["/etc/crypttab"] = own_options
    case("--upgrade keeps the rest of the entry and of the file as it is", run(changed, "--upgrade"), 0, gets_option,
         "", dict(kept, **{"/etc/crypttab": own_options.replace("tries=0  \n", "tries=0,x-initrd.attach  \n")}), [])
    unencrypted = TestSystem()
    unencrypted.files["/etc/crypttab"] = CRYPTTAB + OLD_ENTRY
    case("--upgrade leaves the file alone on a system that is not on root_crypt", run(unencrypted, "--upgrade"), 0,
         "", "", plain_files(**{"/etc/crypttab": CRYPTTAB + OLD_ENTRY}), [])
    user_upgrade = TestSystem().finished(entry=OLD_ENTRY)
    user_upgrade.euid = 1000
    case("--upgrade by a user", run(user_upgrade, "--upgrade"), 1, "",
         "uconsole-encrypt: Run it as root: sudo uconsole-encrypt --upgrade\n",
         dict(kept, **{"/etc/crypttab": CRYPTTAB + OLD_ENTRY}), [])

    if FAILED:
        print(f"{len(FAILED)} tests failed: " + ", ".join(FAILED))
        return 1
    print("All tests passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
