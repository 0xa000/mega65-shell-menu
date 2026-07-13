-- pixel_gen.vhd — 720p60 timing generator + TMDS output stage.
--
-- Sits between the M2M shell and the character generator.
-- Provides raw pixel-clock timing to char_gen, accepts delayed timing and
-- pixel data back, and serialises everything into tmds_o[29:0].
--
-- Data flow:
--
--   clk (hdmi_clk_i) ──► video_timing ──► hcount_o  ──┐
--                                          vcount_o  ──┤
--                                          de_o      ──┤  char_gen
--                                          hsync_o   ──┤  (outside)
--                                          vsync_o   ──┘
--                                                         │
--                    ┌─── de_i     ◄────────────────────  │
--                    │    hsync_i  ◄────────────────────  │
--                    │    vsync_i  ◄────────────────────  │
--                    │    rgb_r_i  ◄────────────────────  │
--                    │    rgb_g_i  ◄────────────────────  │
--                    │    rgb_b_i  ◄────────────────────  │
--                    │
--                    └──► tmds_encoder × 3 ──► tmds_o[29:0] ──► shell OSERDES
--
-- char_gen must delay de/hsync/vsync by the same number of pipeline stages
-- as its pixel data path, so they arrive at tmds_encoder aligned.
-- See char_gen.vhd for the threading pattern.

library ieee;
use ieee.std_logic_1164.all;

entity pixel_gen is
  port (
    clk  : in  std_logic;   -- pixel clock = hdmi_clk_i from shell (74.25 MHz)
    rst  : in  std_logic;   -- synchronous reset

    -- Raw timing outputs → char_gen (1-cycle registered from video_timing)
    -- hcount/vcount are valid when de_o = '1'
    hcount_o : out std_logic_vector(10 downto 0);  -- 0 .. 1279
    vcount_o : out std_logic_vector( 9 downto 0);  -- 0 .. 719
    de_o     : out std_logic;
    hsync_o  : out std_logic;
    vsync_o  : out std_logic;

    -- Delayed timing + pixel data ← char_gen → TMDS encoders
    -- These must be aligned: char_gen delays de/hsync/vsync to match
    -- the latency of its pixel data path.
    de_i     : in  std_logic;
    hsync_i  : in  std_logic;
    vsync_i  : in  std_logic;
    rgb_r_i  : in  std_logic_vector(7 downto 0);
    rgb_g_i  : in  std_logic_vector(7 downto 0);
    rgb_b_i  : in  std_logic_vector(7 downto 0);

    -- TMDS codes to shell ([9:0]=ch0 blue/sync, [19:10]=ch1 green, [29:20]=ch2 red)
    tmds_o   : out std_logic_vector(29 downto 0)
  );
end entity pixel_gen;

architecture rtl of pixel_gen is

begin

  -- 720p60: 1280×720 active, 1650×750 total, 74.25 MHz pixel clock.
  i_timing : entity work.video_timing
    generic map (
      H_ACTIVE => 1280, H_FP => 110, H_SYNC => 40, H_BP => 220,
      V_ACTIVE => 720,  V_FP => 5,   V_SYNC => 5,  V_BP => 20
    )
    port map (
      clk    => clk,
      rst    => rst,
      hcount => hcount_o,
      vcount => vcount_o,
      hsync  => hsync_o,
      vsync  => vsync_o,
      de     => de_o
    );

  -- TMDS encoders take delayed timing from char_gen, not directly from
  -- video_timing, so that pixel data and sync signals are aligned.

  -- Channel 0 (blue): carries hsync/vsync control tokens during blanking.
  i_enc_ch0 : entity work.tmds_encoder
    port map (
      clk => clk, rst => rst,
      de  => de_i, c0 => hsync_i, c1 => vsync_i,
      d   => rgb_b_i,
      q   => tmds_o(9 downto 0)
    );

  -- Channel 1 (green): control bits fixed '0' during blanking.
  i_enc_ch1 : entity work.tmds_encoder
    port map (
      clk => clk, rst => rst,
      de  => de_i, c0 => '0', c1 => '0',
      d   => rgb_g_i,
      q   => tmds_o(19 downto 10)
    );

  -- Channel 2 (red): control bits fixed '0' during blanking.
  i_enc_ch2 : entity work.tmds_encoder
    port map (
      clk => clk, rst => rst,
      de  => de_i, c0 => '0', c1 => '0',
      d   => rgb_r_i,
      q   => tmds_o(29 downto 20)
    );

end architecture rtl;
