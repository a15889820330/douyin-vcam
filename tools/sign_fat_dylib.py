#!/usr/bin/env python3
"""Sign every slice of a 32-bit fat Mach-O dylib and rebuild the fat container."""

import os
import struct
import sys

from adhoc_sign import build_signature

FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA


def align_up(v, a):
    return (v + a - 1) & ~(a - 1)


def sign_fat(path, out_path, identifier):
    data = open(path, "rb").read()
    magic, nfat = struct.unpack_from(">II", data, 0)
    if magic != FAT_MAGIC:
        raise ValueError("expected big-endian FAT_MAGIC fat file")
    if nfat <= 0 or nfat > 32:
        raise ValueError("unexpected fat arch count")

    arches = []
    for i in range(nfat):
        cputype, cpusubtype, offset, size, algn = struct.unpack_from(">IIIII", data, 8 + i * 20)
        arches.append([cputype, cpusubtype, offset, size, algn])

    signed_slices = []
    tmpdir = os.path.join(os.path.dirname(os.path.abspath(out_path)), ".fat_sign_tmp")
    os.makedirs(tmpdir, exist_ok=True)
    try:
        for i, (cputype, cpusubtype, offset, size, algn) in enumerate(arches):
            slice_data = data[offset:offset + size]
            if len(slice_data) != size:
                raise ValueError("truncated slice")
            tmp_path = os.path.join(tmpdir, "slice_%d.dylib" % i)
            open(tmp_path, "wb").write(slice_data)
            build_signature(tmp_path, identifier=identifier)
            signed = open(tmp_path, "rb").read()
            signed_slices.append(signed)
    finally:
        for name in os.listdir(tmpdir):
            try:
                os.remove(os.path.join(tmpdir, name))
            except OSError:
                pass

    header_len = 8 + 20 * nfat
    offset = header_len
    new_arches = []
    for (cputype, cpusubtype, old_offset, old_size, algn), signed in zip(arches, signed_slices):
        offset = align_up(offset, 1 << algn)
        new_arches.append((cputype, cpusubtype, offset, len(signed), algn))
        offset += len(signed)

    out = bytearray()
    out += struct.pack(">II", FAT_MAGIC, nfat)
    for cputype, cpusubtype, offset, size, algn in new_arches:
        out += struct.pack(">IIIII", cputype, cpusubtype, offset, size, algn)
    for (_, _, offset, size, _), signed in zip(new_arches, signed_slices):
        if len(out) < offset:
            out += b"\0" * (offset - len(out))
        out += signed
    open(out_path, "wb").write(out)
    print("wrote", out_path, len(out), "bytes")
    for i, (cpu, sub, off, size, algn) in enumerate(new_arches):
        print("  slice", i, "cpu", cpu, "sub", hex(sub), "offset", hex(off), "size", size)
    return out


def main(argv):
    if len(argv) < 3 or len(argv) > 4:
        print("usage: sign_fat_dylib.py <input-fat-dylib> <output-dylib> [identifier]", file=sys.stderr)
        return 2
    identifier = argv[3].encode() if len(argv) == 4 else b"DouyinVCam"
    sign_fat(argv[1], argv[2], identifier)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
