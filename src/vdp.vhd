-- vdp.vhd — video display processor for the PicoRV32 RM.
--
-- Sits between pixel_gen's timing outputs and its TMDS encoder inputs.
-- Receives raw pixel coordinates and timing; produces pixel data and
-- delayed timing aligned to the same pipeline depth.
--
-- Pipeline threading rule:
--   For every registered stage in the data path, add one register to
--   de/hsync/vsync as well.  The TMDS encoders in pixel_gen will then
--   see pixel data and sync signals for the same pixel simultaneously.
--
-- Example with chargen_rom (1 registered stage: the address register):
--
--   Cycle K:   hcount_i → compute glyph_addr (combinatorial)
--              de_i     ─────────────────────────────────────► de_r  (registered)
--              hsync_i  ─────────────────────────────────────► hsync_r
--              vsync_i  ─────────────────────────────────────► vsync_r
--              glyph_addr ──────────────────────────────────► addr_r (registered)
--   Cycle K+1: glyph_o = rom(addr_r)           ← combinatorial from addr_r
--              pixel_bit = glyph_o(col_bit)    ← combinatorial
--              de_o    ← de_r
--              hsync_o ← hsync_r
--              vsync_o ← vsync_r
--              rgb_*_o ← pixel colour based on pixel_bit
--
-- For a deeper pipeline (e.g. char RAM + glyph ROM = 2 stages), add a
-- second set of delay registers.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity vdp is
  port (
    clk_i    : in  std_logic;

    -- Raw timing from pixel_gen (1-cycle registered, 720p60).
    -- hcount/vcount are the current pixel position; valid when de_i = '1'.
    hcount_i : in  std_logic_vector(10 downto 0);  -- 0 .. 1279
    vcount_i : in  std_logic_vector( 9 downto 0);  -- 0 .. 719
    de_i     : in  std_logic;
    hsync_i  : in  std_logic;
    vsync_i  : in  std_logic;

    -- Screen RAM interface (40×25 cell buffer, 4 chars per 32-bit word).
    -- Drive scrn_addr_o every cycle; scrn_rdata_i is valid 1 cycle later
    -- (registered inside screen_ram).  See pipeline notes at top of file.
    scrn_addr_o  : out std_logic_vector(7 downto 0);   -- word address 0..249
    scrn_rdata_i : in  std_logic_vector(31 downto 0);  -- 32-bit word from RAM

    -- Colour RAM interface.  Identical layout and timing as screen RAM;
    -- scrn_addr_o addresses both RAMs (their port Bs share the address in
    -- rm_top).  Per cell: [3:0] = foreground colour palette index,
    -- [7:4] reserved for future attributes (ignored here).
    clr_rdata_i  : in  std_logic_vector(31 downto 0);  -- 32-bit word from RAM

    -- CPU-visible video registers (register file lives in picosoc_top on
    -- sys_clk; CDC for the colour inputs is done here, CDC for raster_o is
    -- done on the sys_clk side).
    -- raster_o: current raster line, 0 .. V_TOTAL-1 (749 for 720p).  Counts
    -- straight through blanking, VIC-style: >= 720 means vertical blanking.
    raster_o       : out std_logic_vector(9 downto 0);
    -- Palette indices.  Foreground colour comes per-cell from colour RAM.
    bg_color_i     : in  std_logic_vector(7 downto 0);
    border_color_i : in  std_logic_vector(7 downto 0);

    -- Pixel data and delayed timing → pixel_gen TMDS encoders.
    -- de/hsync/vsync must be delayed by the same number of cycles
    -- as the pixel data path (see threading rule above).
    de_o     : out std_logic;
    hsync_o  : out std_logic;
    vsync_o  : out std_logic;
    rgb_r_o  : out std_logic_vector(7 downto 0);
    rgb_g_o  : out std_logic_vector(7 downto 0);
    rgb_b_o  : out std_logic_vector(7 downto 0)
  );
end entity vdp;

architecture rtl of vdp is

  type palette_t is array (0 to 15, 0 to 2) of std_logic_vector(7 downto 0);

  constant palette : palette_t := (
    0  => (0 => x"00", 1 => x"00", 2 => x"00"),
    1  => (0 => x"FF", 1 => x"FF", 2 => x"FF"),
    2  => (0 => x"68", 1 => x"37", 2 => x"2B"),
    3  => (0 => x"70", 1 => x"A4", 2 => x"B2"),
    4  => (0 => x"6F", 1 => x"3D", 2 => x"86"),
    5  => (0 => x"58", 1 => x"8D", 2 => x"43"),
    6  => (0 => x"35", 1 => x"28", 2 => x"79"),
    7  => (0 => x"B8", 1 => x"C7", 2 => x"6F"),
    8  => (0 => x"6F", 1 => x"4F", 2 => x"25"),
    9  => (0 => x"43", 1 => x"39", 2 => x"00"),
    10 => (0 => x"9A", 1 => x"67", 2 => x"59"),
    11 => (0 => x"44", 1 => x"44", 2 => x"44"),
    12 => (0 => x"6C", 1 => x"6C", 2 => x"6C"),
    13 => (0 => x"9A", 1 => x"D2", 2 => x"84"),
    14 => (0 => x"6C", 1 => x"5E", 2 => x"B5"),
    15 => (0 => x"95", 1 => x"95", 2 => x"95")
  );

  signal char_row   : unsigned(4 downto 0) := (others => '0');   -- 0 .. 24
  signal char_col   : unsigned(5 downto 0) := (others => '0');   -- 0 .. 39
  signal scrn_index : unsigned(9 downto 0) := (others => '0');   -- 0 .. 999

  signal stage1_glyph_addr : std_logic_vector(7 downto 0) := (others => '0');
  signal stage2_glyph : std_logic_vector(63 downto 0) := (others => '0');

  -- Foreground colour, byte-selected from clr_rdata_i in lockstep with the
  -- glyph fetch: stage1 select is combinatorial, the register below aligns
  -- it with stage2_glyph (chargen_rom's address register adds the same
  -- 1-cycle delay on the glyph path).
  signal stage1_fg_color : std_logic_vector(7 downto 0);
  signal stage2_fg_color : std_logic_vector(7 downto 0) := (others => '0');

  signal stage1_scrn_index : unsigned(9 downto 0) := (others => '0');

  signal stage1_hcount : unsigned(10 downto 0) := (others => '0');
  signal stage1_vcount : unsigned( 9 downto 0) := (others => '0');
  signal stage1_de     : std_logic := '0';
  signal stage1_hsync  : std_logic := '0';
  signal stage1_vsync  : std_logic := '0';

  signal stage2_hcount : unsigned(10 downto 0) := (others => '0');
  signal stage2_vcount : unsigned( 9 downto 0) := (others => '0');
  signal stage2_de     : std_logic := '0';
  signal stage2_hsync  : std_logic := '0';
  signal stage2_vsync  : std_logic := '0';

  -- Colour registers synchronized into the hdmi_clk domain.  Quasi-static
  -- (the CPU writes them rarely), so a 2-FF-per-bit synchronizer is enough;
  -- a torn value can only be displayed briefly during the write itself.
  signal bg_color_meta,     bg_color     : std_logic_vector(7 downto 0) := (others => '0');
  signal border_color_meta, border_color : std_logic_vector(7 downto 0) := (others => '0');
  attribute async_reg : string;
  attribute async_reg of bg_color_meta, bg_color, border_color_meta,
    border_color : signal is "true";

begin

  -- Raster line readback: vcount_i is the registered video_timing counter,
  -- safe to cross domains from (no combinatorial logic on the path).
  raster_o <= vcount_i;

  p_color_sync : process (clk_i)
  begin
    if rising_edge(clk_i) then
      bg_color_meta     <= bg_color_i;
      bg_color          <= bg_color_meta;
      border_color_meta <= border_color_i;
      border_color      <= border_color_meta;
    end if;
  end process p_color_sync;

  char_row   <= resize(shift_right(unsigned(vcount_i) - 160, 4), 5);
  char_col   <= resize(shift_right(unsigned(hcount_i) - 320, 4), 6);
  scrn_index <= resize(char_row * to_unsigned(40, 6), 10) + char_col;

  scrn_addr_o <= std_logic_vector(scrn_index(9 downto 2));

  process (stage1_scrn_index, scrn_rdata_i, clr_rdata_i)
  begin
    case stage1_scrn_index(1 downto 0) is
      when "00" =>
        stage1_glyph_addr <= scrn_rdata_i(7 downto 0);
        stage1_fg_color   <= clr_rdata_i(7 downto 0);
      when "01" =>
        stage1_glyph_addr <= scrn_rdata_i(15 downto 8);
        stage1_fg_color   <= clr_rdata_i(15 downto 8);
      when "10" =>
        stage1_glyph_addr <= scrn_rdata_i(23 downto 16);
        stage1_fg_color   <= clr_rdata_i(23 downto 16);
      when "11" =>
        stage1_glyph_addr <= scrn_rdata_i(31 downto 24);
        stage1_fg_color   <= clr_rdata_i(31 downto 24);
      when others =>
        stage1_glyph_addr <= (others => '0');
        stage1_fg_color   <= (others => '0');
    end case;
  end process;

  i_chargen_rom : entity work.chargen_rom
  port map (
    clk_i   => clk_i,
    addr_i  => stage1_glyph_addr,
    glyph_o => stage2_glyph
  );

  process (clk_i)
    variable video_x : unsigned(10 downto 0);
    variable video_y : unsigned(9 downto 0);
  begin
    if rising_edge(clk_i) then

      de_o    <= stage2_de;
      hsync_o <= stage2_hsync;
      vsync_o <= stage2_vsync;

      rgb_r_o <= x"00";
      rgb_g_o <= x"00";
      rgb_b_o <= x"00";

      if stage2_de = '1' then
        if (stage2_vcount >= 160 and stage2_vcount < 560 and
           stage2_hcount >= 320 and stage2_hcount < 960) then

          video_x := unsigned(stage2_hcount) - 320;
          video_y := unsigned(stage2_vcount) - 160;

          if stage2_glyph(to_integer(video_y(3 downto 1) & not video_x(3 downto 1))) = '1' then
            rgb_r_o <= palette(to_integer(unsigned(stage2_fg_color(3 downto 0))), 0);
            rgb_g_o <= palette(to_integer(unsigned(stage2_fg_color(3 downto 0))), 1);
            rgb_b_o <= palette(to_integer(unsigned(stage2_fg_color(3 downto 0))), 2);
          else
            rgb_r_o <= palette(to_integer(unsigned(bg_color)), 0);
            rgb_g_o <= palette(to_integer(unsigned(bg_color)), 1);
            rgb_b_o <= palette(to_integer(unsigned(bg_color)), 2);
          end if;

        elsif (stage2_vcount >= 88 and stage2_vcount < 632 and
               stage2_hcount >= 256 and stage2_hcount < 1024) then

            rgb_r_o <= palette(to_integer(unsigned(border_color)), 0);
            rgb_g_o <= palette(to_integer(unsigned(border_color)), 1);
            rgb_b_o <= palette(to_integer(unsigned(border_color)), 2);

        end if;

      end if;
    end if;
  end process;

  process (clk_i)
  begin
    if rising_edge(clk_i) then
      stage1_scrn_index <= scrn_index;

      stage2_fg_color <= stage1_fg_color;

      stage1_hcount <= unsigned(hcount_i);
      stage1_vcount <= unsigned(vcount_i);
      stage1_de     <= de_i;
      stage1_hsync  <= hsync_i;
      stage1_vsync  <= vsync_i;

      stage2_hcount <= stage1_hcount;
      stage2_vcount <= stage1_vcount;
      stage2_de     <= stage1_de;
      stage2_hsync  <= stage1_hsync;
      stage2_vsync  <= stage1_vsync;
    end if;
  end process;

end architecture rtl;
