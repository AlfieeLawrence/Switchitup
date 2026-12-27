"""The parts of an arm64 Mach-O executable the Linux host checks after the link and the signature: platform, segments, and the entitlements in the code signature."""
import struct
from typing import NamedTuple

MAGIC, LC_SEGMENT_64, LC_CODE_SIGNATURE, LC_BUILD_VERSION = 0xFEEDFACF, 0x19, 0x1D, 0x32
CSMAGIC_EMBEDDED, CSMAGIC_ENTITLEMENTS = 0xFADE0CC0, 0xFADE7171
PLATFORM_IOS = 2


class Segment(NamedTuple):
    name: str; vmaddr: int; vmsize: int; maxprot: int; initprot: int; sections: dict   # section name → (address, size, file offset)


def commands(d):   # (command, offset, size) of each load command
    if len(d) < 32: raise ValueError('not a Mach-O file')
    magic, cpu, _, _, n, _, _, _ = struct.unpack_from('<8I', d)
    if magic != MAGIC or cpu != 0x0100000C: raise ValueError('not a thin arm64 Mach-O file')
    at = 32
    for _ in range(n):
        cmd, size = struct.unpack_from('<2I', d, at)
        if size < 8 or at + size > len(d): raise ValueError('damaged load commands')
        yield cmd, at, size
        at += size


def _name(b): return b.rstrip(b'\0').decode()

def segments(d):
    out = {}
    for cmd, at, _ in commands(d):
        if cmd != LC_SEGMENT_64: continue
        name, addr, vsize, _, _, maxp, initp, nsect, _ = struct.unpack_from('<16s4Q4I', d, at + 8)
        sects = {}
        for i in range(nsect):
            s, _, a, z, off = struct.unpack_from('<16s16s2QI', d, at + 72 + 80 * i); sects[_name(s)] = (a, z, off)
        out[_name(name)] = Segment(_name(name), addr, vsize, maxp, initp, sects)
    return out


def platform(d):   # (platform, minimum version, SDK version), versions as (major, minor)
    for cmd, at, _ in commands(d):
        if cmd == LC_BUILD_VERSION:
            p, minos, sdk = struct.unpack_from('<3I', d, at + 8); v = lambda x: (x >> 16, x >> 8 & 0xFF)
            return p, v(minos), v(sdk)
    return None


def entitlements(d):   # the XML entitlements in the signature, None without a signature or entitlements
    for cmd, at, _ in commands(d):
        if cmd != LC_CODE_SIGNATURE: continue
        off, _ = struct.unpack_from('<2I', d, at + 8)
        magic, _, n = struct.unpack_from('>3I', d, off)
        if magic != CSMAGIC_EMBEDDED: raise ValueError('damaged code signature')
        for i in range(n):
            _, o = struct.unpack_from('>2I', d, off + 12 + 8 * i)
            m, size = struct.unpack_from('>2I', d, off + o)
            if m == CSMAGIC_ENTITLEMENTS: return bytes(d[off + o + 8:off + o + size])
    return None
