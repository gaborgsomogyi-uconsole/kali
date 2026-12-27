#!/usr/bin/python3
"""Sends frames through the built Wi-Fi firmware's own code, in an emulator.

In monitor mode a program such as aireplay-ng hands frames of its own to
the driver, each behind a radiotap header that says how to send it. The
ones it sends in quick succession reach the firmware together, as a chain
of packets. nexmon's hook has to take every frame of the chain on its own:
the send queue follows a link that is left in a packet, and takes the next
one out as if it had been put in, which stops the chip.

The code that runs here is the built file's: the bus layer, which takes the
driver's header off each packet, and nexmon's hook with all that it calls.
The two functions where a frame leaves that code are stand-ins that write
down what they get: wlc_sendctl, in the chip's ROM, sends a frame as it is,
and wl_send, the vendor's, sends an ordinary one.

Usage: check-injection.py <built file>
"""

import struct
import sys

from unicorn import UC_ARCH_ARM, UC_HOOK_CODE, UC_MODE_THUMB, Uc, UcError
from unicorn.arm_const import (UC_ARM_REG_LR, UC_ARM_REG_PC, UC_ARM_REG_R0, UC_ARM_REG_R1, UC_ARM_REG_R2,
                               UC_ARM_REG_R3, UC_ARM_REG_SP, UC_CPU_ARM_CORTEX_R5)

RAM, RAM_SIZE = 0x198000, 0xC8000
BUS_LAYER = 0x19C940    # takes a chain of packets from the driver
FUNCTIONS = 0x200E14    # the Wi-Fi interface's functions, one of them for sending
PACKETS = 0x1986C0      # points to the table that finds a packet by its number
SENDCTL = 0x31CE8
WL_SEND = 0x1A2830

# The memory of this check: what the code above reads, then the packets.
BOX = 0x400000
BUS, HEADER, INTERFACE, WL, WLC, HARDWARE, BAND, TABLE = (BOX + 0x1000 * i for i in range(1, 9))
STACK, END = BOX + 0x1F000, BOX + 0x1F800
PACKET = BOX + 0x20000
QUEUE, STATION = 0xA0000000, 0xB0000000     # handed on only, never read

emulator = Uc(UC_ARCH_ARM, UC_MODE_THUMB)
emulator.ctl_set_cpu_model(UC_CPU_ARM_CORTEX_R5)
emulator.mem_map(RAM, RAM_SIZE)
with open(sys.argv[1], "rb") as f:
    emulator.mem_write(RAM, f.read())
emulator.mem_map(BOX, 0x100000)
emulator.mem_map(SENDCTL & ~0xFFF, 0x1000)


def get(address, form="<I"):
    return struct.unpack(form, emulator.mem_read(address, struct.calcsize(form)))[0]


def put(address, value, form="<I"):
    emulator.mem_write(address, struct.pack(form, value))


for address, value in ((BUS + 0x04, BOX), (BUS + 0x0C, HEADER), (BUS + 0x3C, INTERFACE), (HEADER + 0x08, BOX),
                       (HEADER + 0x48, 4), (INTERFACE + 0x10, FUNCTIONS), (INTERFACE + 0x18, WL), (WL + 0x08, WLC),
                       (WLC + 0x10, HARDWARE), (WLC + 0x20, BAND), (WLC + 0x5D0, QUEUE), (HARDWARE + 0xAC, 1),
                       (BAND + 0x00, 2), (BAND + 0x18, STATION), (PACKETS, TABLE)):
    put(address, value)

calls = []


def register(name):
    return emulator.reg_read(name)


def stand_in(address, taken):
    def on_code(uc, *_):
        calls.append(taken())
        uc.reg_write(UC_ARM_REG_R0, 0)
        uc.reg_write(UC_ARM_REG_PC, uc.reg_read(UC_ARM_REG_LR) | 1)

    emulator.hook_add(UC_HOOK_CODE, on_code, begin=address, end=address)


def chain(packet):
    """The frames from this packet on, as the send queue would find them."""
    frames = []
    while packet:
        frames.append(bytes(emulator.mem_read(get(packet + 0x08), get(packet + 0x0C, "<H"))))
        packet = get(TABLE + 4 * get(packet + 0x16, "<H"))
    return frames


stand_in(SENDCTL, lambda: ("wlc_sendctl", chain(register(UC_ARM_REG_R1)), get(register(UC_ARM_REG_SP) + 4) / 2,
                           (register(UC_ARM_REG_R2), register(UC_ARM_REG_R3)) == (QUEUE, STATION)))
stand_in(WL_SEND, lambda: ("wl_send", chain(register(UC_ARM_REG_R2))))


def sent(monitor, frames):
    """What the stand-ins get when the driver sends these frames together."""
    put(WLC + 0x20C, monitor)
    for number, frame in enumerate(frames, 1):
        packet = PACKET + 0x1000 * number
        body = bytes([0x20, 0, 0, 0]) + frame   # behind the header that the driver puts before each
        emulator.mem_write(packet, bytes(0x60))
        emulator.mem_write(packet + 0x800, body)
        put(packet + 0x00, number, "<H")
        put(packet + 0x08, packet + 0x800)
        put(packet + 0x0C, len(body), "<H")
        put(packet + 0x16, number + 1 if number < len(frames) else 0, "<H")
        put(TABLE + 4 * number, packet)
    calls.clear()
    emulator.reg_write(UC_ARM_REG_SP, STACK)
    emulator.reg_write(UC_ARM_REG_LR, END | 1)
    emulator.reg_write(UC_ARM_REG_R0, BUS)
    emulator.reg_write(UC_ARM_REG_R1, PACKET + 0x1000)
    try:
        emulator.emu_start(BUS_LAYER | 1, END, count=100000)
        if register(UC_ARM_REG_PC) != END:
            calls.append((f"still running at 0x{register(UC_ARM_REG_PC):x}",))
    except UcError as e:
        calls.append((f"stopped at 0x{register(UC_ARM_REG_PC):x}: {e}",))
    return list(calls)


FAILED = []


def expect(what, wanted, got):
    print(f"{'PASS' if got == wanted else 'FAIL'} {what}: {len(got)} calls")
    if got != wanted:
        FAILED.append(what)
        for call in wanted:
            print("     expected:", *call)
        for call in got:
            print("     got:     ", *call)


# The four frames that aireplay-ng's injection test sends to an access
# point 10 microseconds apart, each behind aireplay-ng's radiotap header,
# which asks for 1 Mbit/s.
HEAD = bytes.fromhex("00000c000480000002001800")
AP, STA, ALL = bytes.fromhex("020000000001"), bytes.fromhex("020000000002"), b"\xff" * 6
PROBE = bytes.fromhex("40000000") + ALL + STA + ALL + bytes.fromhex("0000000001010882848b960c121824")
RTS = bytes.fromhex("b4004e04") + AP + STA
NULL_DATA = bytes.fromhex("48013a01") + AP + STA + AP + bytes.fromhex("e01b")
AUTHENTICATION = bytes.fromhex("b0003a01") + AP + STA + AP + bytes.fromhex("0000000001000000")
FOUR = [PROBE, RTS, NULL_DATA, AUTHENTICATION]
# An ordinary frame, and one whose address begins like a radiotap header.
ORDINARY = AP + STA + bytes.fromhex("0800") + b"ordinary"
ZEROS = bytes.fromhex("00005e000101") + STA + bytes.fromhex("0800") + b"ordinary"


def injected(frame):
    return ("wlc_sendctl", [frame], 1.0, True)


expect("a frame to inject, alone", [injected(PROBE)], sent(1, [HEAD + PROBE]))
expect("four frames to inject, together", [injected(f) for f in FOUR], sent(1, [HEAD + f for f in FOUR]))
expect("an ordinary frame between two to inject", [injected(PROBE), ("wl_send", [ORDINARY]), injected(RTS)],
       sent(1, [HEAD + PROBE, ORDINARY, HEAD + RTS]))
expect("ordinary frames, monitor mode off", [("wl_send", [ORDINARY, ZEROS, ORDINARY])], sent(0, [ORDINARY, ZEROS, ORDINARY]))

print(f"{len(FAILED)} checks failed" if FAILED else "All checks passed.")
sys.exit(1 if FAILED else 0)
