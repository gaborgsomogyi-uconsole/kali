#!/usr/bin/python3
"""Checks the built Wi-Fi firmware against the vendor's own files.

nexmon's changes for the vendor's firmware 7.45.265 are the ones it has
for 7.45.206, at other addresses. A wrong address would show on the
hardware only, so the check compares the vendor's two versions: at every
place that the changes take hold of, both have to hold the same code, or
a pointer to the same function. Then the built file: at those places it
has to hold a change of the expected kind, the vendor's microcode and
template RAM have to be in it unchanged, and everything outside the
places that nexmon uses has to be the vendor's, byte for byte.

Usage: check-firmware.py <firmwares/bcm43455c0 of the source> <built file> <commit>
"""

import os
import struct
import sys
import zlib

RAM = 0x198000
folder, built_path, commit = sys.argv[1:4]


def read(*path):
    with open(os.path.join(*path), "rb") as f:
        return f.read()


OLD = read(folder, "7_45_206", "brcmfmac43455-sdio.bin")
NEW = read(folder, "7_45_265", "cyfmac43455-sdio-standard.bin")
BUILT = read(built_path)
FAILED = []


def expect(what, condition, detail):
    print(f"{'PASS' if condition else 'FAIL'} {what}: {detail}")
    if not condition:
        FAILED.append(what)


def at(image, address, size):
    return image[address - RAM:address - RAM + size]


def word(image, address):
    return struct.unpack("<I", at(image, address, 4))[0]


def call(image, address):
    """The address that the Thumb-2 instruction BL calls there, or None."""
    first, second = struct.unpack("<HH", at(image, address, 4))
    if first & 0xF800 != 0xF000 or second & 0xD000 != 0xD000:
        return None
    sign = first >> 10 & 1
    i1, i2 = 1 - (second >> 13 & 1 ^ sign), 1 - (second >> 11 & 1 ^ sign)
    offset = sign << 24 | i1 << 23 | i2 << 22 | (first & 0x3FF) << 12 | (second & 0x7FF) << 1
    return address + 4 + offset - (sign << 25)


# Where nexmon keeps its code, and the end of the space that it uses: the
# vendor's firmware has its microcode and data there that it needs only at
# its start, which nexmon stores compressed.
SPACE = (0x21F248, 0x22CAD4)
PATCH = (0x228AD4, 0x22CAD4)

expect("the vendor's version", b"Version: 7.45.265 (28bca26 CY) CRC: 68bafb8c" in NEW, "7.45.265 (28bca26 CY)")
expect("the size", len(BUILT) == len(NEW) == 609309, f"{len(BUILT)} bytes, the vendor's {len(NEW)}")

# The console's buffer is made larger: the same instruction in both.
for old, new in ((0x205484, 0x202AAC), (0x2054A0, 0x202AC8)):
    x, y, z = at(OLD, old, 4), at(NEW, new, 4), at(BUILT, new, 4)
    expect(f"the console's size at 0x{new:x}", x == y != z, f"{x.hex()} in 7.45.206, {y.hex()} in 7.45.265, {z.hex()} built")

# Two functions are called through pointers: sending a frame, and the
# commands from the driver. The vendor's pointers name the same function.
for what, old, new in (("sending", 0x2037C0, 0x200E20), ("commands", 0x20E264, 0x20B988)):
    x, y, z = word(OLD, old), word(NEW, new), word(BUILT, new)
    same = x == y if x < RAM else at(OLD, x & ~1, 24) == at(NEW, y & ~1, 24)
    expect(f"the pointer for {what} at 0x{new:x}", same and PATCH[0] <= z < PATCH[1] and z & 1,
           f"0x{x:x} in 7.45.206, 0x{y:x} in 7.45.265, the same function: {same}; 0x{z:x} built")

# Monitor mode: the call that hands a received frame on. The function that
# the vendor calls there is the same in both versions, apart from the bytes
# of a call inside it, which goes to the same address.
x, y, z = call(OLD, 0x1A6C98), call(NEW, 0x1A7604), call(BUILT, 0x1A7604)
around = at(OLD, 0x1A6C98 - 12, 12) + at(OLD, 0x1A6C98 + 4, 12) == at(NEW, 0x1A7604 - 12, 12) + at(NEW, 0x1A7604 + 4, 12)
same = (None not in (x, y) and at(OLD, x, 20) == at(NEW, y, 20) and call(OLD, x + 20) == call(NEW, y + 20) == 0x19A0F8
        and at(OLD, x + 24, 20) == at(NEW, y + 24, 20))
expect("monitor mode's call at 0x1a7604", around and same and z is not None and PATCH[0] <= z < PATCH[1],
       f"0x{x or 0:x} in 7.45.206, 0x{y or 0:x} in 7.45.265, the same function: {same}, the same code around: {around}; "
       f"0x{z or 0:x} built")

# Aggregated frames are left out of monitor mode: a branch over the block
# that would copy them, from the same call to the same code after it.
x, y = call(OLD, 0x1B2A46), call(NEW, 0x1B3E6A)
after = at(OLD, 0x1B2A62, 16) == at(NEW, 0x1B3E86, 16)
expect("the branch over aggregated frames at 0x1b3e6a", x == y == 0x25AE8 and after and at(BUILT, 0x1B3E6A, 4) == bytes.fromhex("00f00cb8"),
       f"calls 0x{x or 0:x} and 0x{y or 0:x}; the code after it is the same: {after}; built {at(BUILT, 0x1B3E6A, 4).hex()}")

# The table of the ROM's corrections: for each, the address in the ROM, the
# size, 4, and where the four bytes are that go there. nexmon's build reads
# the vendor's with a disassembler and writes a table of its own, with one
# more: the space that a copied frame gets for monitor mode's header.


def corrections(image, start, end):
    table = {}
    for entry in range(start, end, 12):
        address, size, where = struct.unpack("<III", at(image, entry, 12))
        table[address] = at(image, where, 4) if size == 4 else None
    return table


vendors = corrections(NEW, 0x199000, 0x199BF4)
bounds = {(word(BUILT, a), word(BUILT, b)) for a, b in ((0x202D84, 0x202D80), (0x203008, 0x203004))}
own = corrections(BUILT, *min(bounds))
kept = sum(own.get(address) == data for address, data in vendors.items())
added = sorted(set(own) - set(vendors))
expect("the ROM's corrections", len(bounds) == 1 and None not in vendors.values() and kept == len(vendors) == 255 and added == [0x25AF2],
       f"{kept} of the vendor's {len(vendors)} are the same, and nexmon adds {', '.join(hex(a) for a in added) or 'none'}")

# The vendor's microcode, compressed, and its template RAM.
space = at(BUILT, SPACE[0], SPACE[1] - SPACE[0])
ucode = at(NEW, 0x21F24C, 0xCFA8)
start = space.find(b"\x78\x9c")
try:
    unpacked = zlib.decompressobj().decompress(space[start:]) if start >= 0 else b""
except zlib.error as e:
    unpacked = str(e).encode()
expect("the microcode", unpacked == ucode, f"{len(unpacked)} bytes once unpacked, the vendor's {len(ucode)}")
where = word(BUILT, 0x21F0E0)
expect("the template RAM", word(NEW, 0x21F0E0) == 0x22C1F4 and SPACE[0] <= where and at(BUILT, where, 0x8E0) == at(NEW, 0x22C1F4, 0x8E0),
       f"the vendor's {0x8E0} bytes at 0x{where:x}, where the firmware takes them from")

# The version that the driver shows.
version = f"7.45.265 (28bca26 CY nexmon.org: {commit[:8]}-1)".encode() + b"\0"
pointers = {word(BUILT, p) for p in (0x1A2B78, 0x2025EC, 0x2040B8, 0x20ACCC)}
expect("the version", len(pointers) == 1 and at(BUILT, min(pointers), len(version)) == version, version[:-1].decode())

# Everything else is the vendor's. The places: the table of the ROM's
# patches with its pointers, version, date and time, the changes above, the
# microcode's loader, and nexmon's space with the pointers to its bounds.
PLACES = [(0x198800, 0x199BF4), (0x19A3D8, 0x19A3DC), (0x1A2B74, 0x1A2B88), (0x1A7604, 0x1A7608), (0x1B3E6A, 0x1B3E6E),
          (0x200D10, 0x200D14), (0x200E20, 0x200E24), (0x2025EC, 0x2025F0), (0x202AAC, 0x202AB0), (0x202AC8, 0x202ACC),
          (0x202D80, 0x202D88), (0x203004, 0x20300C), (0x2040B8, 0x2040BC), (0x20ACCC, 0x20ACD0), (0x20B988, 0x20B98C),
          (0x20EF78, 0x20EF7C), (0x21F0E0, 0x21F0E4), SPACE]
elsewhere = [RAM + i for i in range(min(len(NEW), len(BUILT)))
             if NEW[i] != BUILT[i] and not any(a <= RAM + i < b for a, b in PLACES)]
expect("everything else is the vendor's", not elsewhere,
       f"{len(elsewhere)} bytes differ outside {len(PLACES)} places" + (f", the first at 0x{elsewhere[0]:x}" if elsewhere else ""))

print(f"{len(FAILED)} checks failed" if FAILED else "All checks passed.")
sys.exit(1 if FAILED else 0)
