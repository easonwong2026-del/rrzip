# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 rrzip contributors

"""Build ordinary ZIPs with explicit filename bytes in both sets of headers."""

import pathlib
import struct
import sys
import zlib

root = pathlib.Path(sys.argv[1])


def unicode_path(raw, name, *, valid_crc=True):
    crc = zlib.crc32(raw) ^ (not valid_crc)
    field = struct.pack("<BI", 1, crc) + name.encode()
    return struct.pack("<HH", 0x7075, len(field)) + field


def entry(name, body=b"", *, flags=0, local=b"", central=b"", method=0, mode=0o100644):
    raw = name.encode() if isinstance(name, str) else name
    return raw, body, flags, local, central, method, mode


def write_zip(name, entries, *, bad_payload_crc=False, reverse=False):
    local = bytearray()
    central = []
    for raw, body, flags, lextra, cextra, method, mode in entries:
        if method == 8:
            compressor = zlib.compressobj(wbits=-15)
            packed = compressor.compress(body) + compressor.flush()
        else:
            packed = body
        crc = zlib.crc32(body) ^ bad_payload_crc
        sizes = (crc, len(packed), len(body))
        common = (20, flags, method, 0, 0x5c8a)
        offset = len(local)
        local_sizes = (0, 0, 0) if flags & 8 else sizes
        local += struct.pack("<I5H3I2H", 0x04034b50, *common, *local_sizes, len(raw), len(lextra))
        local += raw + lextra + packed
        if flags & 8:
            local += struct.pack("<4I", 0x08074b50, *sizes)
        central.append(struct.pack("<I6H3I5H2I", 0x02014b50, 0x0314, *common, *sizes,
                                   len(raw), len(cextra), 0, 0, 0, mode << 16, offset) + raw + cextra)
    directory = b"".join(reversed(central) if reverse else central)
    end = struct.pack("<I4H2IH", 0x06054b50, 0, 0, len(entries), len(entries), len(directory), len(local), 0)
    (root / name).write_bytes(local + directory + end)


csv = "品名,数量\r\n晨星,7\r\n青石,12\r\n".encode("gbk")
(root / "indexed-expected.csv").write_bytes(csv)
legacy_dir = entry("虚构账册/".encode("gbk"), mode=0o40755)
legacy = entry("虚构账册/星河明细.csv".encode("gbk"), csv, method=8, flags=8)
central_name = entry(b"fallback.txt", b"central\n", central=unicode_path(b"fallback.txt", "中央名称.txt"))
both = unicode_path(b"both.txt", "共同名称.txt")
fallback = unicode_path(b"crc.txt", "忽略此名.txt", valid_crc=False)

write_zip("indexed-legacy.zip", [legacy_dir, legacy, entry("ascii.txt", b"ASCII\n")])
write_zip("indexed-mixed.bin", [legacy_dir, legacy, central_name,
    entry("both.txt", b"both\n", local=both, central=both, method=8),
    entry("保留原名.csv", b"untagged\n"),
    entry("标准标志.csv", b"flagged\n", flags=0x800, method=8),
    entry("卤.txt".encode("gbk"), b"valid UTF-8 wins\n"),
    entry("crc.txt", local=fallback, central=fallback)], reverse=True)
write_zip("indexed-conflict.zip", [legacy, entry("fallback.txt",
    local=unicode_path(b"fallback.txt", "本地.txt"), central=unicode_path(b"fallback.txt", "中央.txt"))])
write_zip("indexed-duplicate.zip", [legacy, entry("虚构账册/星河明细.csv", b"duplicate", flags=0x800)])
write_zip("indexed-parent-alias.zip", [legacy, entry("Été/one.txt"), entry("e\u0301te\u0301/two.txt")])
write_zip("indexed-file-parent.zip", [legacy, entry("parent"), entry("parent-side"), entry("parent/child")])
write_zip("indexed-corrupt.zip", [legacy], bad_payload_crc=True)
write_zip("indexed-unsupported.zip", [legacy, entry("link.txt", b"target.txt", mode=0o120777)])
write_zip("indexed-normal.zip", [entry("标准标志.csv", b"flagged\n", flags=0x800, method=8)])


def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


png = b"\x89PNG\r\n\x1a\n"
png += png_chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 2, 0, 0, 0))
png += png_chunk(b"IDAT", zlib.compress(b"\x00\x00\x80\xff"))
png += png_chunk(b"IEND", b"")
write_zip("indexed-thumb.zip", [entry("虚构图片.png".encode("gbk"), png, method=8)])
