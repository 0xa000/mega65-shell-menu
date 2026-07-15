-- Testbench for sd_spi_ctrl: behavioral SD card model, checks init framing.
--
-- Card model rules (SPI mode, byte-exact like a real card):
--   * counts every rising edge of sd_clk, split by CS level
--   * while CS low and idle, hunts for a start bit ('0' on MOSI at a rising
--     edge); collects 48 bits; checks the frame verbatim
--   * responds R1 starting at a byte boundary: N_cr = 8 clocks after the
--     48th command bit, driving MSB first on falling edges
--   * CMD0 -> 0x01, CMD8 -> 0x01 + R7 0x000001AA, CMD55 -> 0x01,
--     ACMD41 -> 0x01 twice then 0x00, CMD58 -> 0x00 + OCR 0xC0FF8000
-- Reports every frame received and the final SD_CTRL readback via the bus.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_sd_spi_ctrl is
  generic (
    -- Response starts this many clocks EARLY relative to the byte boundary.
    -- 0 = spec-compliant card (must PASS).  Non-zero models the off-boundary
    -- responses seen on hardware before the NCS lead-in fix (S_CMD_LEAD);
    -- the controller does not tolerate these (expected: S_ERROR, r1 shifted —
    -- e.g. 5 → the historical 0x3f signature).
    RESP_EARLY : natural := 0
  );
end entity;

architecture sim of tb_sd_spi_ctrl is
  signal clk     : std_logic := '0';
  signal resetn  : std_logic := '0';
  signal sel     : std_logic := '0';
  signal bus_valid : std_logic := '0';
  signal bus_addr  : std_logic_vector(9 downto 2) := (others => '0');
  signal bus_wdata : std_logic_vector(31 downto 0) := (others => '0');
  signal bus_wstrb : std_logic_vector(3 downto 0) := (others => '0');
  signal bus_rdata : std_logic_vector(31 downto 0);
  signal bus_ready : std_logic;
  signal sd_cs_n, sd_clk, sd_mosi : std_logic;
  signal sd_miso : std_logic := '1';

  signal done : boolean := false;

  -- card model state (signals so processes can share)
  signal edges_cs_high : natural := 0;
  signal edges_cs_low  : natural := 0;

  function hex48(v : std_logic_vector(47 downto 0)) return string is
    variable s : string(1 to 12);
    constant tab : string(1 to 16) := "0123456789ABCDEF";
  begin
    for i in 0 to 11 loop
      s(i+1) := tab(to_integer(unsigned(v(47-4*i downto 44-4*i))) + 1);
    end loop;
    return s;
  end function;

begin

  clk <= not clk after 5 ns when not done else '0';
  resetn <= '1' after 100 ns;

  dut : entity work.sd_spi_ctrl
    generic map ( CLK_HZ => 100_000_000 )
    port map (
      clk => clk, resetn => resetn,
      sel => sel, bus_valid => bus_valid, bus_addr => bus_addr,
      bus_wdata => bus_wdata, bus_wstrb => bus_wstrb,
      bus_rdata => bus_rdata, bus_ready => bus_ready,
      sd_cs_n => sd_cs_n, sd_clk => sd_clk, sd_mosi => sd_mosi,
      sd_miso => sd_miso );

  -- =====================================================================
  -- SD card model
  -- =====================================================================
  card : process
    variable frame     : std_logic_vector(47 downto 0);
    variable resp      : std_logic_vector(0 to 55) := (others => '1');
    variable resp_len  : natural := 0;   -- bits remaining to send
    variable resp_wait : integer := -1;  -- rising edges until response starts
    variable bitcnt    : natural := 0;
    variable in_frame  : boolean := false;
    variable acmd41_cnt: natural := 0;
    variable cmd       : natural;
    variable ncmd      : natural := 0;
  begin
    while not done loop
      wait until (sd_clk'event or sd_cs_n'event) and not done;
      if sd_cs_n = '1' then
        in_frame := false;
        resp_len := 0;
        resp_wait := -1;
        sd_miso <= '1';
        if rising_edge(sd_clk) then
          edges_cs_high <= edges_cs_high + 1;
        end if;
        next;
      end if;

      -- CS low
      if rising_edge(sd_clk) then
        edges_cs_low <= edges_cs_low + 1;

        -- command capture on rising edges
        if not in_frame then
          if sd_mosi = '0' and resp_len = 0 and resp_wait < 0 then
            in_frame := true;
            frame := (others => '0');
            frame(47) := sd_mosi;   -- start bit (0)
            bitcnt := 1;
          end if;
        else
          frame(47 - bitcnt) := sd_mosi;
          bitcnt := bitcnt + 1;
          if bitcnt = 48 then
            in_frame := false;
            ncmd := ncmd + 1;
            cmd := to_integer(unsigned(frame(45 downto 40)));
            report "CARD: frame " & integer'image(ncmd) &
                   " = 0x" & hex48(frame) & "  (CMD" & integer'image(cmd) & ")";
            -- build response, MSB first in resp(0..)
            resp := (others => '1');
            case cmd is
              when 0 =>
                assert frame = x"400000000095"
                  report "CARD: CMD0 frame corrupt!" severity error;
                resp(0 to 7) := x"01"; resp_len := 8;
              when 8 =>
                resp(0 to 7) := x"01";
                resp(8 to 39) := x"000001AA"; resp_len := 40;
              when 55 =>
                resp(0 to 7) := x"01"; resp_len := 8;
              when 41 =>
                if acmd41_cnt < 2 then
                  acmd41_cnt := acmd41_cnt + 1;
                  resp(0 to 7) := x"01";
                else
                  resp(0 to 7) := x"00";
                end if;
                resp_len := 8;
              when 58 =>
                resp(0 to 7) := x"00";
                resp(8 to 39) := x"C0FF8000"; resp_len := 40;
              when others =>
                resp(0 to 7) := x"04"; resp_len := 8;  -- illegal command
            end case;
            -- N_cr = 1 byte: response begins 8 clocks after command end.
            -- 9 because the command's own final falling edge also decrements.
            -- RESP_EARLY shifts the response off the byte boundary.
            resp_wait := 9 - RESP_EARLY;
            bitcnt := 0;
          end if;
        end if;
      end if;

      -- card shifts its output on falling edges
      if falling_edge(sd_clk) then
        if resp_wait > 0 then
          resp_wait := resp_wait - 1;
          sd_miso <= '1';
          if resp_wait = 0 then
            -- next falling edge starts the response
            resp_wait := -1;
            sd_miso <= resp(0);
            resp(0 to 54) := resp(1 to 55);
            resp_len := resp_len - 1;
          end if;
        elsif resp_len > 0 then
          sd_miso <= resp(0);
          resp(0 to 54) := resp(1 to 55);
          resp_len := resp_len - 1;
        else
          sd_miso <= '1';
        end if;
      end if;
    end loop;
    wait;
  end process card;

  -- =====================================================================
  -- Stimulus: wait for init to finish, then read SD_CTRL over the bus
  -- =====================================================================
  stim : process
    procedure bus_read(addr : in std_logic_vector(9 downto 2);
                       data : out std_logic_vector(31 downto 0)) is
    begin
      wait until rising_edge(clk);
      sel <= '1'; bus_valid <= '1'; bus_addr <= addr; bus_wstrb <= "0000";
      loop
        wait until rising_edge(clk);
        exit when bus_ready = '1';
      end loop;
      data := bus_rdata;
      sel <= '0'; bus_valid <= '0';
      wait until rising_edge(clk);
    end procedure;
    variable ctrl : std_logic_vector(31 downto 0);
    variable t0   : time;
  begin
    wait until resetn = '1';
    t0 := now;
    -- poll SD_CTRL until busy=0 or timeout
    loop
      bus_read("01000000", ctrl);   -- addr[9]=0,addr[8]=1,addr[2]=0 -> 0x100
      exit when ctrl(0) = '0';
      if now - t0 > 20 ms then
        report "TIMEOUT waiting for init" severity error;
        exit;
      end if;
      wait for 10 us;
    end loop;
    report "SD_CTRL = 0x" & hex48(x"0000" & ctrl)(5 to 12) &
           "  state=" & integer'image(to_integer(unsigned(ctrl(23 downto 16)))) &
           " r1=0x" & hex48(x"0000000000" & ctrl(31 downto 24))(11 to 12) &
           " raw=0x" & hex48(x"0000000000" & ctrl(15 downto 8))(11 to 12) &
           " resp_seen=" & std_logic'image(ctrl(3)) &
           " miso_low_seen=" & std_logic'image(ctrl(4)) &
           " sdhc=" & std_logic'image(ctrl(2)) &
           " err=" & std_logic'image(ctrl(1)) &
           " busy=" & std_logic'image(ctrl(0));
    report "edges: CS_high=" & integer'image(edges_cs_high) &
           " CS_low=" & integer'image(edges_cs_low);
    if ctrl(1) = '0' and ctrl(0) = '0' and
       to_integer(unsigned(ctrl(23 downto 16))) = 10 then   -- S_READY
      report "INIT PASS (S_READY, no error, sdhc=" & std_logic'image(ctrl(2)) & ")";
    else
      report "INIT FAIL" severity error;
    end if;
    done <= true;
    wait;
  end process stim;

end architecture sim;
