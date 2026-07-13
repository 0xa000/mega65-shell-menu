#!/usr/bin/env python3

import sys


def print_character(character):

    for y in range(8):
        print("".join("*" if (character[y] & (1 << (7 - x))) else " " for x in range(8)))


def write_chargen_rom(output_filename, rom):

    with open(output_filename, "w") as stream:

        print("library ieee;"                                                               , file=stream)
        print("use ieee.std_logic_1164.all;"                                                , file=stream)
        print("use ieee.numeric_std.all;"                                                   , file=stream)
        print(""                                                                            , file=stream)
        print("entity chargen_rom is"                                                       , file=stream)
        print("    port ("                                                                  , file=stream)
        print("        clk_i   : in std_logic;"                                             , file=stream)
        print("        addr_i  : in std_logic_vector(7 downto 0);"                          , file=stream)
        print("        glyph_o : out std_logic_vector(63 downto 0)"                         , file=stream)
        print("    );"                                                                      , file=stream)
        print("end chargen_rom;"                                                            , file=stream)
        print(""                                                                            , file=stream)
        print("architecture arch of chargen_rom is"                                         , file=stream)
        print("    type chargen_rom_t is array (0 to 255) of std_logic_vector(63 downto 0);", file=stream)
        print("    signal rom : chargen_rom_t := (", file=stream)

        for i in range(32):

            strings = []
            for j in range(8):

                value = 0
                for k in range(8):
                    value *= 256
                    value += rom[i*64+j*8+7-k]

                strings.append(f"x\"{value:016X}\"")

            if i < 31:
                print("        " + ", ".join(strings) + ",", file=stream)
            else:
                print("        " + ", ".join(strings), file=stream)

        print("    );"                                                                      , file=stream)
        print("    signal addr_r : std_logic_vector(7 downto 0) := x\"00\";"                , file=stream)
        print("begin"                                                                       , file=stream)
        print("    process (clk_i)"                                                         , file=stream)
        print("    begin"                                                                   , file=stream)
        print("        if rising_edge(clk_i) then"                                          , file=stream)
        print("            addr_r <= addr_i;"                                               , file=stream)
        print("        end if;"                                                             , file=stream)
        print("    end process;"                                                            , file=stream)
        print(""                                                                            , file=stream)
        print("    glyph_o <= rom(to_integer(unsigned(addr_r)));"                           , file=stream)
        print("end architecture arch;"                                                      , file=stream)


def main(input_filename, output_filename):

    with open(input_filename, "rb") as stream:
        rom = stream.read()
    rom = rom[4096:]

    # Uppercase
    # write_chargen_rom(output_filename, rom[:2048])

    # Lowercase
    write_chargen_rom(output_filename, rom[2048:])


if __name__ == "__main__":
    main(*sys.argv[1:])
