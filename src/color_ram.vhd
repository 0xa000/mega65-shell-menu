-- color_ram.vhd — 40×25 colour RAM (true dual-port BRAM).
--
-- Port A: CPU write (sys_clk, 256 words × 32-bit with byte enables).
-- Port B: Video read (hdmi_clk, 256 words × 32-bit, 1-cycle latency).
--
-- One byte per character cell, same layout as screen_ram (4 cells per
-- 32-bit word, byte lane 0 = leftmost of the group), so screen and colour
-- RAM are addressed identically on both ports.
-- Bits [3:0]: foreground colour (palette index, see vdp).
-- Bits [7:4]: reserved for future attributes; stored and read back, but
-- ignored by the vdp.
-- 1000 cells total; word addresses 0..249 are valid, 250..255 padding.
--
-- Vivado infers this as a RAMB36 TDP block RAM.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity color_ram is
  port (
    -- Port A: CPU read/write (sys_clk domain)
    clk_a   : in  std_logic;
    we_a    : in  std_logic_vector(3 downto 0);  -- byte enables (from wstrb)
    addr_a  : in  std_logic_vector(7 downto 0);  -- word address 0..255
    wdata_a : in  std_logic_vector(31 downto 0);
    rdata_a : out std_logic_vector(31 downto 0);  -- 1-cycle registered latency

    -- Port B: video read (hdmi_clk domain), 1-cycle registered latency
    clk_b   : in  std_logic;
    addr_b  : in  std_logic_vector(7 downto 0);  -- word address 0..255
    rdata_b : out std_logic_vector(31 downto 0)
  );
end entity color_ram;

architecture rtl of color_ram is
  type color_t is array (0 to 255) of std_logic_vector(31 downto 0);
  signal mem : color_t := (others => (others => '0'));
  attribute ram_style       : string;
  attribute ram_style of mem: signal is "block";
begin

  -- Port A: CPU read (registered, read-first relative to writes on same cycle)
  p_read_a : process (clk_a)
  begin
    if rising_edge(clk_a) then
      rdata_a <= mem(to_integer(unsigned(addr_a)));
    end if;
  end process p_read_a;

  -- Port A: CPU write with byte enables
  p_write : process (clk_a)
  begin
    if rising_edge(clk_a) then
      if we_a(0) = '1' then mem(to_integer(unsigned(addr_a)))( 7 downto  0) <= wdata_a( 7 downto  0); end if;
      if we_a(1) = '1' then mem(to_integer(unsigned(addr_a)))(15 downto  8) <= wdata_a(15 downto  8); end if;
      if we_a(2) = '1' then mem(to_integer(unsigned(addr_a)))(23 downto 16) <= wdata_a(23 downto 16); end if;
      if we_a(3) = '1' then mem(to_integer(unsigned(addr_a)))(31 downto 24) <= wdata_a(31 downto 24); end if;
    end if;
  end process p_write;

  -- Port B: video read (registered output, 1-cycle latency)
  p_read : process (clk_b)
  begin
    if rising_edge(clk_b) then
      rdata_b <= mem(to_integer(unsigned(addr_b)));
    end if;
  end process p_read;

end architecture rtl;
