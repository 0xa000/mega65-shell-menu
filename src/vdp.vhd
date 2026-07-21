-- vdp.vhd — video display processor for the PicoRV32 RM.
--
-- Owns the whole video pipeline from timing generation to TMDS codes:
--
--   video_timing ─► char fetch (screen/colour RAM + chargen_rom) ─► palette
--                ─► vga_to_hdmi (HDMI framing) ─► tmds_o[29:0] ─► shell OSERDES
--
-- 720p60: 1280×720 active, 1650×750 total, 74.25 MHz pixel clock
-- (hdmi_clk_i from the shell).
--
-- Pipeline threading rule:
--   For every registered stage in the data path, add one register to
--   de/hsync/vsync as well.  The TMDS encoders then see pixel data and
--   sync signals for the same pixel simultaneously.
--
-- Example with chargen_rom (1 registered stage: the address register):
--
--   Cycle K:   hcount → compute glyph_addr (combinatorial)
--              de     ─────────────────────────────────────► de_r  (registered)
--              hsync  ─────────────────────────────────────► hsync_r
--              vsync  ─────────────────────────────────────► vsync_r
--              glyph_addr ──────────────────────────────────► addr_r (registered)
--   Cycle K+1: glyph_o = rom(addr_r)           ← combinatorial from addr_r
--              pixel_bit = glyph_o(col_bit)    ← combinatorial
--              de/hsync/vsync ← *_r
--              rgb ← pixel colour based on pixel_bit
--
-- For a deeper pipeline (e.g. char RAM + glyph ROM = 2 stages), add a
-- second set of delay registers.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.types_pkg.all;   -- slv_9_0_t for the vga_to_hdmi TMDS bus

entity vdp is
  port (
    clk_i    : in  std_logic;   -- pixel clock = hdmi_clk_i from shell (74.25 MHz)
    rst_i    : in  std_logic;   -- synchronous reset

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

    -- TMDS codes to shell ([9:0]=ch0 blue/sync, [19:10]=ch1 green, [29:20]=ch2 red)
    tmds_o   : out std_logic_vector(29 downto 0)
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

  -- Raw timing from video_timing (1-cycle registered).
  -- hcount/vcount are the current pixel position; valid when vid_de = '1'.
  signal vid_hcount : std_logic_vector(10 downto 0);  -- 0 .. 1279
  signal vid_vcount : std_logic_vector( 9 downto 0);  -- 0 .. 719
  signal vid_de     : std_logic;
  signal vid_hsync  : std_logic;
  signal vid_vsync  : std_logic;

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

  -- End of pipeline: pixel data + aligned timing → TMDS encoders.
  signal stage3_de     : std_logic := '0';
  signal stage3_hsync  : std_logic := '0';
  signal stage3_vsync  : std_logic := '0';
  signal stage3_rgb_r  : std_logic_vector(7 downto 0) := (others => '0');
  signal stage3_rgb_g  : std_logic_vector(7 downto 0) := (others => '0');
  signal stage3_rgb_b  : std_logic_vector(7 downto 0) := (others => '0');

  -- Parallel TMDS symbols from vga_to_hdmi: (0)=ch0 blue/sync, (1)=green, (2)=red
  signal tmds_hdmi     : slv_9_0_t(0 to 2);

  -- Colour registers synchronized into the hdmi_clk domain.  Quasi-static
  -- (the CPU writes them rarely), so a 2-FF-per-bit synchronizer is enough;
  -- a torn value can only be displayed briefly during the write itself.
  signal bg_color_meta,     bg_color     : std_logic_vector(7 downto 0) := (others => '0');
  signal border_color_meta, border_color : std_logic_vector(7 downto 0) := (others => '0');
  attribute async_reg : string;
  attribute async_reg of bg_color_meta, bg_color, border_color_meta,
    border_color : signal is "true";

begin

  i_timing : entity work.video_timing
    generic map (
      H_ACTIVE => 1280, H_FP => 110, H_SYNC => 40, H_BP => 220,
      V_ACTIVE => 720,  V_FP => 5,   V_SYNC => 5,  V_BP => 20
    )
    port map (
      clk    => clk_i,
      rst    => rst_i,
      hcount => vid_hcount,
      vcount => vid_vcount,
      hsync  => vid_hsync,
      vsync  => vid_vsync,
      de     => vid_de
    );

  -- Raster line readback: vid_vcount is the registered video_timing counter,
  -- safe to cross domains from (no combinatorial logic on the path).
  raster_o <= vid_vcount;

  p_color_sync : process (clk_i)
  begin
    if rising_edge(clk_i) then
      bg_color_meta     <= bg_color_i;
      bg_color          <= bg_color_meta;
      border_color_meta <= border_color_i;
      border_color      <= border_color_meta;
    end if;
  end process p_color_sync;

  char_row   <= resize(shift_right(unsigned(vid_vcount) - 160, 4), 5);
  char_col   <= resize(shift_right(unsigned(vid_hcount) - 320, 4), 6);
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

      stage3_de    <= stage2_de;
      stage3_hsync <= stage2_hsync;
      stage3_vsync <= stage2_vsync;

      stage3_rgb_r <= x"00";
      stage3_rgb_g <= x"00";
      stage3_rgb_b <= x"00";

      if stage2_de = '1' then
        if (stage2_vcount >= 160 and stage2_vcount < 560 and
           stage2_hcount >= 320 and stage2_hcount < 960) then

          video_x := unsigned(stage2_hcount) - 320;
          video_y := unsigned(stage2_vcount) - 160;

          if stage2_glyph(to_integer(video_y(3 downto 1) & not video_x(3 downto 1))) = '1' then
            stage3_rgb_r <= palette(to_integer(unsigned(stage2_fg_color(3 downto 0))), 0);
            stage3_rgb_g <= palette(to_integer(unsigned(stage2_fg_color(3 downto 0))), 1);
            stage3_rgb_b <= palette(to_integer(unsigned(stage2_fg_color(3 downto 0))), 2);
          else
            stage3_rgb_r <= palette(to_integer(unsigned(bg_color)), 0);
            stage3_rgb_g <= palette(to_integer(unsigned(bg_color)), 1);
            stage3_rgb_b <= palette(to_integer(unsigned(bg_color)), 2);
          end if;

        elsif (stage2_vcount >= 88 and stage2_vcount < 632 and
               stage2_hcount >= 256 and stage2_hcount < 1024) then

            stage3_rgb_r <= palette(to_integer(unsigned(border_color)), 0);
            stage3_rgb_g <= palette(to_integer(unsigned(border_color)), 1);
            stage3_rgb_b <= palette(to_integer(unsigned(border_color)), 2);

        end if;

      end if;
    end if;
  end process;

  process (clk_i)
  begin
    if rising_edge(clk_i) then
      stage1_scrn_index <= scrn_index;

      stage2_fg_color <= stage1_fg_color;

      stage1_hcount <= unsigned(vid_hcount);
      stage1_vcount <= unsigned(vid_vcount);
      stage1_de     <= vid_de;
      stage1_hsync  <= vid_hsync;
      stage1_vsync  <= vid_vsync;

      stage2_hcount <= stage1_hcount;
      stage2_vcount <= stage1_vcount;
      stage2_de     <= stage1_de;
      stage2_hsync  <= stage1_hsync;
      stage2_vsync  <= stage1_vsync;
    end if;
  end process;

  -- Full HDMI framing (video guard bands + once-per-frame AVI InfoFrame) via
  -- the Tyto encoder shared with the M2M cores.  A bare-DVI stream (the old
  -- three tmds_encoder instances) is legal but some sinks refuse to lock it;
  -- emitting proper HDMI makes the menu behave like democore on every monitor.
  -- Audio is tied off (pcm_clken/pcm_acr held low); dvi='0' selects HDMI mode.
  -- stage3 RGB + sync feed it directly (same alignment the encoders needed).
  i_hdmi : entity work.vga_to_hdmi
    port map (
      select_44100 => '0',
      dvi          => '0',
      vic          => x"04",   -- CTA VIC 4 = 1280x720p60
      aspect       => "10",    -- 16:9
      pix_rep      => '0',
      vs_pol       => '1',     -- positive sync, matching video_timing
      hs_pol       => '1',
      vga_rst      => rst_i,
      vga_clk      => clk_i,
      vga_vs       => stage3_vsync,
      vga_hs       => stage3_hsync,
      vga_de       => stage3_de,
      vga_r        => stage3_rgb_r,
      vga_g        => stage3_rgb_g,
      vga_b        => stage3_rgb_b,
      pcm_rst      => rst_i,
      pcm_clk      => clk_i,
      pcm_clken    => '0',
      pcm_l        => (others => '0'),
      pcm_r        => (others => '0'),
      pcm_acr      => '0',
      pcm_n        => (others => '0'),
      pcm_cts      => (others => '0'),
      tmds         => tmds_hdmi
    );

  -- Pack into the 30-bit bus the shell serialiser expects
  -- (ch0 blue/sync, ch1 green, ch2 red).
  tmds_o( 9 downto  0) <= tmds_hdmi(0);
  tmds_o(19 downto 10) <= tmds_hdmi(1);
  tmds_o(29 downto 20) <= tmds_hdmi(2);

end architecture rtl;
