-- char_gen.vhd — character generator for the PicoRV32 RM.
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

entity char_gen is
  port (
    clk_i    : in  std_logic;

    -- Raw timing from pixel_gen (1-cycle registered, 720p60).
    -- hcount/vcount are the current pixel position; valid when de_i = '1'.
    hcount_i : in  std_logic_vector(10 downto 0);  -- 0 .. 1279
    vcount_i : in  std_logic_vector( 9 downto 0);  -- 0 .. 719
    de_i     : in  std_logic;
    hsync_i  : in  std_logic;
    vsync_i  : in  std_logic;

    -- Screen RAM interface (80×25 cell buffer, 4 chars per 32-bit word).
    -- Drive scrn_addr_o every cycle; scrn_rdata_i is valid 1 cycle later
    -- (registered inside screen_ram).  See pipeline notes at top of file.
    scrn_addr_o  : out std_logic_vector(9 downto 0);   -- word address 0..999
    scrn_rdata_i : in  std_logic_vector(31 downto 0);  -- 32-bit word from RAM

    -- CPU-visible video registers (register file lives in picosoc_top on
    -- sys_clk; CDC for the colour inputs is done here, CDC for raster_o is
    -- done on the sys_clk side).
    -- raster_o: current raster line, 0 .. V_TOTAL-1 (749 for 720p).  Counts
    -- straight through blanking, VIC-style: >= 720 means vertical blanking.
    raster_o       : out std_logic_vector(9 downto 0);
    -- Palette indices (palette TBD; synchronized but not consumed yet).
    bg_color_i     : in  std_logic_vector(7 downto 0);
    border_color_i : in  std_logic_vector(7 downto 0);
    text_color_i   : in  std_logic_vector(7 downto 0);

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
end entity char_gen;

architecture rtl of char_gen is

  signal char_row   : unsigned(5 downto 0) := (others => '0');   -- 0 .. 49
  signal char_col   : unsigned(6 downto 0) := (others => '0');   -- 0 .. 79
  signal scrn_index : unsigned(11 downto 0) := (others => '0');  -- 0 .. 3999

  signal stage1_glyph_addr : std_logic_vector(7 downto 0) := (others => '0');
  signal stage2_glyph : std_logic_vector(63 downto 0) := (others => '0');

  signal stage1_scrn_index : unsigned(11 downto 0) := (others => '0');

  signal stage1_hcount : std_logic_vector(10 downto 0) := (others => '0');
  signal stage1_vcount : std_logic_vector( 9 downto 0) := (others => '0');
  signal stage1_de     : std_logic := '0';
  signal stage1_hsync  : std_logic := '0';
  signal stage1_vsync  : std_logic := '0';

  signal stage2_hcount : std_logic_vector(10 downto 0) := (others => '0');
  signal stage2_vcount : std_logic_vector( 9 downto 0) := (others => '0');
  signal stage2_de     : std_logic := '0';
  signal stage2_hsync  : std_logic := '0';
  signal stage2_vsync  : std_logic := '0';

  -- Colour registers synchronized into the hdmi_clk domain.  Quasi-static
  -- (the CPU writes them rarely), so a 2-FF-per-bit synchronizer is enough;
  -- a torn value can only be displayed briefly during the write itself.
  -- Not consumed yet — pixel colours below stay hardcoded until the palette
  -- exists — so synthesis trims all of this for now.
  signal bg_color_meta,     bg_color     : std_logic_vector(7 downto 0) := (others => '0');
  signal border_color_meta, border_color : std_logic_vector(7 downto 0) := (others => '0');
  signal text_color_meta,   text_color   : std_logic_vector(7 downto 0) := (others => '0');
  attribute async_reg : string;
  attribute async_reg of bg_color_meta, bg_color, border_color_meta,
    border_color, text_color_meta, text_color : signal is "true";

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
      text_color_meta   <= text_color_i;
      text_color        <= text_color_meta;
    end if;
  end process p_color_sync;

  char_row   <= resize(shift_right(unsigned(vcount_i) - 160, 3), 6);
  char_col   <= resize(shift_right(unsigned(hcount_i) - 320, 3), 7);
  scrn_index <= resize(char_row * to_unsigned(80, 7), 12) + char_col;

  scrn_addr_o <= std_logic_vector(scrn_index(11 downto 2));

  process (stage1_scrn_index, scrn_rdata_i)
  begin
    case stage1_scrn_index(1 downto 0) is
      when "00" =>
        stage1_glyph_addr <= scrn_rdata_i(7 downto 0);
      when "01" =>
        stage1_glyph_addr <= scrn_rdata_i(15 downto 8);
      when "10" =>
        stage1_glyph_addr <= scrn_rdata_i(23 downto 16);
      when "11" =>
        stage1_glyph_addr <= scrn_rdata_i(31 downto 24);
      when others =>
        stage1_glyph_addr <= (others => '0');
    end case;
  end process;

  i_chargen_rom : entity work.chargen_rom
  port map (
    clk_i   => clk_i,
    addr_i  => stage1_glyph_addr,
    glyph_o => stage2_glyph
  );

  process (clk_i)
  begin
    if rising_edge(clk_i) then

      de_o    <= stage2_de;
      hsync_o <= stage2_hsync;
      vsync_o <= stage2_vsync;

      rgb_r_o <= x"00";
      rgb_g_o <= x"00";
      rgb_b_o <= x"00";

      if stage2_de = '1' then
        if unsigned(stage2_vcount) >= 160 and unsigned(stage2_vcount) < 560 and
           unsigned(stage2_hcount) >= 320 and unsigned(stage2_hcount) < 960 then
          if stage2_glyph(to_integer(unsigned(stage2_vcount(2 downto 0) & not stage2_hcount(2 downto 0)))) = '1' then
            rgb_r_o <= x"55";
            rgb_g_o <= x"ff";
            rgb_b_o <= x"ff";
          end if;
        end if;
      end if;
    end if;
  end process;

  process (clk_i)
  begin
    if rising_edge(clk_i) then
      stage1_scrn_index <= scrn_index;

      stage1_hcount <= hcount_i;
      stage1_vcount <= vcount_i;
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
