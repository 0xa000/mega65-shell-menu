-- tmds_encoder.vhd — DVI 1.0 TMDS 8b/10b encoder.
--
-- One registered pipeline stage (1-cycle latency from inputs to q).
--
-- During blanking (de='0'): outputs a fixed control token from the DVI
-- Table 3.2 lookup and resets the DC-balance counter to zero.
-- During active video (de='1'): encodes d[7:0] in two steps —
--   1. Build q_m: XOR or XNOR chain to minimise bit transitions.
--   2. Optionally invert q_m[7:0] to correct running DC disparity.
--
-- Channel wiring convention (DVI):
--   ch0 (blue):  c0=hsync, c1=vsync
--   ch1 (green): c0='0',   c1='0'
--   ch2 (red):   c0='0',   c1='0'
--
-- Control tokens (DVI 1.0 Table 3.2, q[9:0] written MSB first):
--   c1 c0   q
--    0  0   1101010100
--    0  1   0010101011
--    1  0   0101010100
--    1  1   1010101011
--
-- DC-balance counter (cnt):
--   Tracks N1(output) - N0(output) across all 10 output bits per symbol.
--   Resets to 0 at reset and at the start of each control period.
--   The algorithm keeps |cnt| ≤ 8 for typical image content.

library ieee;
use ieee.std_logic_1164.all;

entity tmds_encoder is
  port (
    clk  : in  std_logic;
    rst  : in  std_logic;
    de   : in  std_logic;                    -- '1' = active video, '0' = blanking
    c0   : in  std_logic;                    -- control bit 0 (hsync on ch0, else '0')
    c1   : in  std_logic;                    -- control bit 1 (vsync on ch0, else '0')
    d    : in  std_logic_vector(7 downto 0); -- pixel byte to encode
    q    : out std_logic_vector(9 downto 0)  -- 10-bit TMDS output code
  );
end entity tmds_encoder;

architecture rtl of tmds_encoder is

  signal cnt : integer range -16 to 16 := 0;

begin

  p_enc : process (clk)
    variable n1_d  : integer range 0 to 8;
    variable n1_qm : integer range 0 to 8;
    variable diff  : integer range -8 to 8;  -- N1(q_m[7:0]) - N0(q_m[7:0])
    variable q_m   : std_logic_vector(8 downto 0);
  begin
    if rising_edge(clk) then
      if rst = '1' then
        cnt <= 0;
        q   <= (others => '0');

      elsif de = '0' then
        -- Control period: fixed token, running disparity reset.
        cnt <= 0;
        if    c1 = '0' and c0 = '0' then q <= "1101010100";
        elsif c1 = '0' and c0 = '1' then q <= "0010101011";
        elsif c1 = '1' and c0 = '0' then q <= "0101010100";
        else                              q <= "1010101011";
        end if;

      else
        -- -------------------------------------------------------------
        -- Step 1: build q_m — XOR or XNOR chain.
        --
        -- Count N1(d).  If N1 > 4, or (N1 = 4 and d[0] = 0), there are
        -- too many ones; use XNOR to clear them (q_m[8] = '0').
        -- Otherwise use XOR to preserve ones (q_m[8] = '1').
        -- q_m[8] tells the decoder which operation was used.
        -- -------------------------------------------------------------
        n1_d := 0;
        for i in 0 to 7 loop
          if d(i) = '1' then n1_d := n1_d + 1; end if;
        end loop;

        q_m(0) := d(0);
        if n1_d > 4 or (n1_d = 4 and d(0) = '0') then
          for k in 1 to 7 loop
            q_m(k) := q_m(k-1) xnor d(k);   -- XNOR: fewer ones
          end loop;
          q_m(8) := '0';
        else
          for k in 1 to 7 loop
            q_m(k) := q_m(k-1) xor d(k);    -- XOR: preserve ones
          end loop;
          q_m(8) := '1';
        end if;

        -- -------------------------------------------------------------
        -- Step 2: DC balance (DVI 1.0 Table 3.1).
        --
        -- diff = N1(q_m[7:0]) - N0(q_m[7:0]) = 2*N1 - 8, range -8..8.
        --
        -- Three cases:
        --   Neutral (cnt=0 or diff=0): no correction needed.
        --     Invert iff q_m[8]='0' (XNOR chain produces too few ones).
        --   Correction by inversion: same sign as imbalance → invert.
        --   No inversion needed: opposite sign, pass q_m[7:0] through.
        --
        -- cnt update derivations (counting all 10 output bits):
        --   q[9]=NOT q_m[8], q[8]=q_m[8]:  always contributes 0 to delta
        --   q[9]='1', q[8]=q_m[8]:          contributes 2*q_m[8] + 1 - 1... see below
        --
        -- Full derivation in tmds_encoder notes; formulae match DVI 1.0.
        -- -------------------------------------------------------------
        n1_qm := 0;
        for i in 0 to 7 loop
          if q_m(i) = '1' then n1_qm := n1_qm + 1; end if;
        end loop;
        diff := n1_qm - (8 - n1_qm);   -- range -8..8

        if cnt = 0 or diff = 0 then
          -- Neutral case
          q(8) <= q_m(8);
          q(9) <= not q_m(8);
          if q_m(8) = '1' then
            q(7 downto 0) <= q_m(7 downto 0);
            cnt <= cnt + diff;
          else
            q(7 downto 0) <= not q_m(7 downto 0);
            cnt <= cnt - diff;
          end if;

        elsif (cnt > 0 and diff > 0) or (cnt < 0 and diff < 0) then
          -- Invert q_m[7:0] to correct the running imbalance
          q(9)          <= '1';
          q(8)          <= q_m(8);
          q(7 downto 0) <= not q_m(7 downto 0);
          if q_m(8) = '1' then
            cnt <= cnt + 2 - diff;
          else
            cnt <= cnt - diff;
          end if;

        else
          -- No inversion needed
          q(9)          <= '0';
          q(8)          <= q_m(8);
          q(7 downto 0) <= q_m(7 downto 0);
          if q_m(8) = '0' then
            cnt <= cnt - 2 + diff;
          else
            cnt <= cnt + diff;
          end if;

        end if;
      end if;
    end if;
  end process p_enc;

end architecture rtl;
