#!/usr/bin/env python3
"""Wrap a bitstream in a MEGA65 .cor header (megaflash conventions).

Header layout (512 bytes, offsets per megaflash mf_selectcore.h):
  0x00  magic "MEGA65BITSTREAM0"
  0x10  core name    (32 chars, space padded)
  0x30  core version (32 chars, space padded)
  0x70  model id     (1 byte; 0 = unspecified)
  0x80  total length (uint32 LE, header + payload)
  0x84  crc32        (left 0 here: menu does not check it yet)

The payload should be the raw config stream (Vivado .bin); a .bit works
too since the config engine skips everything before the sync word.
"""

import argparse
import struct
import sys

MAGIC = b"MEGA65BITSTREAM0"


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("bitstream", help="input .bin (preferred) or .bit")
    p.add_argument("output", help="output .cor file")
    p.add_argument("--name", default="UNNAMED CORE", help="core name (32 chars max)")
    p.add_argument("--version", default="v0", help="core version (32 chars max)")
    p.add_argument("--model-id", type=lambda x: int(x, 0), default=0)
    args = p.parse_args()

    with open(args.bitstream, "rb") as f:
        payload = f.read()

    if MAGIC in payload[:512]:
        sys.exit("input already has a .cor header")

    hdr = bytearray(512)
    hdr[0x00:0x10] = MAGIC
    hdr[0x10:0x30] = args.name.encode("ascii")[:32].ljust(32)
    hdr[0x30:0x50] = args.version.encode("ascii")[:32].ljust(32)
    hdr[0x70] = args.model_id
    hdr[0x80:0x84] = struct.pack("<I", 512 + len(payload))

    with open(args.output, "wb") as f:
        f.write(bytes(hdr) + payload)

    print(f"{args.output}: {512 + len(payload)} bytes "
          f"(name={args.name!r} version={args.version!r})")


if __name__ == "__main__":
    main()
