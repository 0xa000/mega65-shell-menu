#!/usr/bin/env python3
"""Upload firmware to the PicoRV32 SoC via the UART bootloader.

Protocol:
  4 bytes  magic       0xBE 0xEF 0xCA 0xFE  (unescaped)
  2 bytes  word_count  little-endian (0..16383, counts original words not escaped bytes)
  N×4 bytes payload    escaped: every 0xAA byte becomes 0xAA 0x00

The escape prevents the M2M shell's ICAP sync word 0xAA995566 from appearing
verbatim in the byte stream.  The boot FSM in picosoc_top.vhd decodes it.

The magic and word_count bytes contain no 0xAA (magic = BEEFCAFE; count high
byte is ≤ 0x3F), so only the payload needs escaping.

Usage:
  python3 scripts/upload.py [--port /dev/ttyUSB0] [--baud 2000000] firmware.bin
"""

import argparse
import struct
import sys
import time

try:
    import serial
except ImportError:
    sys.exit("error: pyserial not found — install with: pip install pyserial")

MAGIC     = bytes([0xBE, 0xEF, 0xCA, 0xFE])
MAX_WORDS = 16384


def escape(data: bytes) -> bytes:
    """Escape 0xAA → 0xAA 0x00 so the ICAP sync word can never appear."""
    out = bytearray()
    for b in data:
        out.append(b)
        if b == 0xAA:
            out.append(0x00)
    return bytes(out)

def main():
    p = argparse.ArgumentParser(description="PicoRV32 UART firmware uploader")
    p.add_argument("firmware", help="firmware binary (.bin)")
    p.add_argument("--port", default="/dev/ttyUSB0", help="serial port")
    p.add_argument("--baud", type=int, default=2_000_000, help="baud rate")
    p.add_argument("--delay", type=float, default=0.0,
                   help="inter-byte delay in ms (use if board drops bytes)")
    args = p.parse_args()

    with open(args.firmware, "rb") as f:
        data = f.read()

    # Pad to 4-byte boundary
    while len(data) % 4:
        data += b"\x00"

    word_count = len(data) // 4
    if word_count > MAX_WORDS:
        sys.exit(f"error: firmware is {len(data)} bytes, exceeds {MAX_WORDS*4} B BRAM")
    if word_count == 0:
        sys.exit("error: empty firmware")

    payload = escape(data)
    aa_count = data.count(0xAA)
    print(f"Uploading {len(data)} bytes ({word_count} words) → "
          f"{len(payload)} bytes on wire "
          f"({aa_count} escape{'s' if aa_count != 1 else ''}) "
          f"to {args.port} @ {args.baud} baud")

    with serial.Serial(args.port, args.baud, timeout=1) as ser:
        def send(b: bytes):
            if args.delay > 0:
                for byte in b:
                    ser.write(bytes([byte]))
                    time.sleep(args.delay / 1000.0)
            else:
                ser.write(b)

        # Magic + word count (no escaping needed — see module docstring)
        header = MAGIC + struct.pack("<H", word_count)
        send(header)

        # Escaped payload
        sent = 0
        chunk = 256
        for i in range(0, len(payload), chunk):
            send(payload[i : i + chunk])
            sent += min(chunk, len(payload) - i)
            pct = sent * 100 // len(payload)
            print(f"\r  {pct:3d}%  {sent}/{len(payload)} wire-bytes", end="", flush=True)
        print()

    print("Done — CPU should now be running the new firmware.")

if __name__ == "__main__":
    main()
