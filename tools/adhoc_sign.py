#!/usr/bin/env python3
"""Add a minimal linker-style ad-hoc Mach-O code signature.

This mirrors the structure of the signatures already present in the supplied
dylibs: one SHA-256 CodeDirectory inside a SuperBlob, no requirements blob and
no entitlements.  It is intended for arm64/arm64e iOS thin Mach-O dylibs.
"""

import hashlib
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_CODEDIRECTORY = 0xFADE0C02
CS_ADHOC = 0x00000002
CS_LINKER_SIGNED = 0x00020000
CD_VERSION = 0x00020400
PAGE_SIZE = 4096


def align_up(value, alignment):
    return (value + alignment - 1) & ~(alignment - 1)


def build_signature(path, identifier=b"DouyinMerged"):
    data = bytearray(open(path, "rb").read())
    if len(data) < 32:
        raise ValueError("file is too small to be Mach-O")
    magic = struct.unpack_from("<I", data, 0)[0]
    if magic != MH_MAGIC_64:
        raise ValueError("only thin 64-bit little-endian Mach-O files are supported")

    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    cmd_end = 32 + sizeofcmds
    pos = 32
    text_vmaddr = text_vmsize = None
    linkedit = None
    first_section = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, pos)
        if cmd == LC_CODE_SIGNATURE:
            raise ValueError("file already contains LC_CODE_SIGNATURE")
        if cmd == LC_SEGMENT_64:
            segname = bytes(data[pos + 8:pos + 24]).rstrip(b"\0")
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", data, pos + 24)
            nsects = struct.unpack_from("<I", data, pos + 64)[0]
            if segname == b"__TEXT":
                text_vmaddr, text_vmsize = vmaddr, vmsize
            if segname == b"__LINKEDIT":
                linkedit = (pos, vmaddr, vmsize, fileoff, filesize)
            for si in range(nsects):
                secpos = pos + 72 + si * 80
                sec_off = struct.unpack_from("<I", data, secpos + 48)[0]
                if sec_off:
                    first_section = sec_off if first_section is None else min(first_section, sec_off)
        pos += cmdsize

    if pos != cmd_end:
        raise ValueError("load-command area is malformed")
    if linkedit is None:
        raise ValueError("no __LINKEDIT segment")
    if first_section is None:
        raise ValueError("no section file offsets found")
    if cmd_end + 16 > first_section:
        raise ValueError("not enough header padding for LC_CODE_SIGNATURE")
    if any(data[cmd_end:cmd_end + 16]):
        # The area is normally zero padding.  Refuse to silently overwrite data.
        raise ValueError("header padding is not empty")

    # Reserve 16-byte aligned space after the current end of file.
    dataoff = align_up(len(data), 16)
    if dataoff > len(data):
        data.extend(b"\0" * (dataoff - len(data)))

    ncode = (dataoff + PAGE_SIZE - 1) // PAGE_SIZE
    ident_len = align_up(len(identifier) + 1, 8)
    hash_offset = 88 + ident_len
    cd_len = hash_offset + ncode * 32
    blob_len = 24 + cd_len
    sig_len = align_up(blob_len, 16)

    # Patch __LINKEDIT filesize/vmsize for the soon-to-be-appended signature.
    link_pos, link_vmaddr, link_vmsize, link_fileoff, link_filesize = linkedit
    new_filesize = (dataoff + sig_len) - link_fileoff
    new_vmsize = max(link_vmsize, align_up(new_filesize, 0x4000))
    struct.pack_into("<Q", data, link_pos + 32, new_vmsize)
    struct.pack_into("<Q", data, link_pos + 48, new_filesize)

    # Append LC_CODE_SIGNATURE.
    struct.pack_into("<IIII", data, cmd_end, LC_CODE_SIGNATURE, 16, dataoff, sig_len)
    struct.pack_into("<II", data, 16, ncmds + 1, sizeofcmds + 16)

    # Build the CodeDirectory.  The identifier is followed by NUL padding.
    flavor = bytearray()
    flavor += struct.pack(">IIII", CSMAGIC_CODEDIRECTORY, cd_len, CD_VERSION,
                          CS_ADHOC | CS_LINKER_SIGNED)
    flavor += struct.pack(">IIIII", hash_offset, 0x58, 0, ncode, dataoff)
    flavor += bytes([32, 2, 0, 12])  # SHA-256, no platform, 4 KiB pages
    flavor += struct.pack(">IIII", 0, 0, 0, 0)
    flavor += struct.pack(">QQQQ", 0, text_vmaddr or 0, text_vmsize or 0, 0)
    if len(flavor) != 0x58:
        raise AssertionError("unexpected CodeDirectory header size")
    flavor += identifier + b"\0"
    flavor += b"\0" * (ident_len - len(identifier) - 1)
    if len(flavor) != hash_offset:
        raise AssertionError("unexpected hash offset")

    # Hash every 4 KiB page up to codeLimit, zero-padding the final page.
    for i in range(ncode):
        start = i * PAGE_SIZE
        end = min(start + PAGE_SIZE, dataoff)
        page = bytes(data[start:end])
        if len(page) < PAGE_SIZE:
            page += b"\0" * (PAGE_SIZE - len(page))
        flavor += hashlib.sha256(page).digest()

    if len(flavor) != cd_len:
        raise AssertionError("unexpected CodeDirectory length")

    blob = struct.pack(">III", CSMAGIC_EMBEDDED_SIGNATURE, blob_len, 1)
    blob += struct.pack(">II", 0, 0x18)
    blob += b"\0" * 4  # CodeDirectory is 8-byte aligned
    blob += bytes(flavor)
    blob += b"\0" * (sig_len - len(blob))

    # Everything has now been hashed and must not change afterwards.
    if len(data) != dataoff:
        raise AssertionError("code limit mismatch")
    data += blob
    open(path, "wb").write(data)

    print("signed", path)
    print("  codeLimit:", dataoff, "code pages:", ncode, "signature bytes:", sig_len)
    print("  identifier:", identifier.decode())
    print("  new file size:", len(data))
    return data


def main(argv):
    if len(argv) != 2:
        print("usage: adhoc_sign.py <thin-arm64-macho-dylib>", file=sys.stderr)
        return 2
    build_signature(argv[1])
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
