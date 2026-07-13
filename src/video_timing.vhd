-- video_timing.vhd — sync / display-enable / pixel-position generator.
--
-- Defaults target 720p60 (pixel clock 74.25 MHz, vclk_sel="010" in the
-- M2M Wukong shell).  All outputs are registered; one clock latency from
-- the raw counter to the output.
--
-- Coordinate convention (after the pipeline register):
--   hcount  0 .. H_ACTIVE-1  during the active-video portion of each line
--   vcount  0 .. V_ACTIVE-1  during the active-video portion of each frame
--   de      '1' exactly when both counters are inside the active window
--   hsync / vsync  positive polarity (high during the sync pulse)
--
-- Timing diagram for one horizontal line (not to scale):
--
--   |<--- H_ACTIVE --->|<-- H_FP -->|<- H_SYNC ->|<--- H_BP --->|
--   |  active pixels   |            |  ____       |              |
--   de ________________|            | |    |      |              |
--   hsync             _______________|    |_________________________
--
-- Generalising to vertical: replace H with V, hcount with vcount.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity video_timing is
  generic (
    H_ACTIVE : natural := 1280;
    H_FP     : natural := 110;    -- front porch
    H_SYNC   : natural := 40;     -- sync pulse width
    H_BP     : natural := 220;    -- back porch
    V_ACTIVE : natural := 720;
    V_FP     : natural := 5;
    V_SYNC   : natural := 5;
    V_BP     : natural := 20
  );
  port (
    clk    : in  std_logic;
    rst    : in  std_logic;
    -- Registered outputs (valid one clock after the counter advances)
    hcount : out std_logic_vector(10 downto 0);  -- 0 .. H_ACTIVE-1
    vcount : out std_logic_vector( 9 downto 0);  -- 0 .. V_ACTIVE-1
    hsync  : out std_logic;   -- positive polarity
    vsync  : out std_logic;   -- positive polarity
    de     : out std_logic    -- display enable: '1' during active video
  );
end entity video_timing;

architecture rtl of video_timing is

  constant H_TOTAL : natural := H_ACTIVE + H_FP + H_SYNC + H_BP;
  constant V_TOTAL : natural := V_ACTIVE + V_FP + V_SYNC + V_BP;

  -- Sync pulse windows (first pixel of the pulse, first pixel after the pulse)
  constant HS_BEG : natural := H_ACTIVE + H_FP;
  constant HS_END : natural := HS_BEG + H_SYNC;
  constant VS_BEG : natural := V_ACTIVE + V_FP;
  constant VS_END : natural := VS_BEG + V_SYNC;

  signal hcnt : natural range 0 to H_TOTAL - 1 := 0;
  signal vcnt : natural range 0 to V_TOTAL - 1 := 0;

begin

  p_timing : process (clk)
  begin
    if rising_edge(clk) then
      -- Advance counters
      if hcnt = H_TOTAL - 1 then
        hcnt <= 0;
        if vcnt = V_TOTAL - 1 then
          vcnt <= 0;
        else
          vcnt <= vcnt + 1;
        end if;
      else
        hcnt <= hcnt + 1;
      end if;

      -- Registered decode (combinatorial decode of the CURRENT counter,
      -- result appears one cycle later alongside the next counter value)
      de     <= '1' when hcnt < H_ACTIVE and vcnt < V_ACTIVE else '0';
      hsync  <= '1' when hcnt >= HS_BEG  and hcnt < HS_END   else '0';
      vsync  <= '1' when vcnt >= VS_BEG  and vcnt < VS_END   else '0';
      hcount <= std_logic_vector(to_unsigned(hcnt, 11));
      vcount <= std_logic_vector(to_unsigned(vcnt, 10));

      if rst = '1' then
        hcnt  <= 0;
        vcnt  <= 0;
        de    <= '0';
        hsync <= '0';
        vsync <= '0';
      end if;
    end if;
  end process p_timing;

end architecture rtl;
