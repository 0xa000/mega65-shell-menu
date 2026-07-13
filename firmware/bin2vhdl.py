#!/usr/bin/env python3
"""Convert a firmware binary to a VHDL package constant for synthesis ROM inference.

Vivado initialises the distributed RAM signal from the constant, exactly as
$readmemh would for Verilog, but without language-mixing in our own sources.
"""
import sys

MEM_WORDS = 16384

if len(sys.argv) != 3:
    print(f"usage: {sys.argv[0]} <input.bin> <output.vhd>", file=sys.stderr)
    sys.exit(1)

with open(sys.argv[1], "rb") as f:
    data = f.read()

while len(data) % 4:
    data += b"\x00"

if len(data) > MEM_WORDS * 4:
    print(f"error: firmware is {len(data)} bytes, exceeds {MEM_WORDS*4} B BRAM", file=sys.stderr)
    sys.exit(1)

words = [int.from_bytes(data[i : i + 4], "little") for i in range(0, len(data), 4)]

with open(sys.argv[2], "w") as f:
    f.write("-- Auto-generated from firmware binary — do not edit.\n")
    f.write("library ieee;\n")
    f.write("use ieee.std_logic_1164.all;\n\n")
    f.write("package firmware_pkg is\n")
    f.write(f"  type firmware_t is array(0 to {MEM_WORDS - 1}) of"
            " std_logic_vector(31 downto 0);\n")
    f.write("  constant C_FIRMWARE : firmware_t := (\n")

    # Emit only non-zero entries explicitly; 'others' covers the rest.
    last_nonzero = max((i for i, w in enumerate(words) if w != 0), default=-1)
    entries = [f'    {i} => x"{w:08x}"' for i, w in enumerate(words[: last_nonzero + 1])]
    entries.append('    others => x"00000000"')
    f.write(",\n".join(entries))

    f.write("\n  );\n")
    f.write("end package firmware_pkg;\n")
