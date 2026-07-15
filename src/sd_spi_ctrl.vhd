-- sd_spi_ctrl.vhd — Read-only SPI SD-card controller for the PicoRV32 SoC.
--
-- Memory map (offsets from 0x8000_0000, word-aligned):
--   0x100  SD_CTRL  read  : [31:24] r1  [23:16] state  [15:8] raw poll byte
--                           [4] miso_low  [3] resp  [2:0] sdhc/err/busy
--                   write : 1 = start sector read, 2 = re-init
--   0x104  SD_ADDR  read/write : 32-bit sector number
--   0x200..0x3FC  sector buffer, 128 × 32-bit little-endian words (512 bytes)
--                 (byte 0 of sector → bits [7:0] of word 0, etc.)
--
-- Address decode (caller responsibility):
--   sel = '1' when cpu_mem_addr[31]='1' AND addr[9:8] /= "00"
--   This covers 0x8000_0100..0x8000_03FF (SD ctrl + buffer).
--   The GPIO area (0x8000_0000..0x8000_00FF) uses addr[9:8]="00" and is unaffected.
--
-- Bus protocol: 1-cycle registered latency (identical to GPIO in picosoc_top).
--   Firmware polls SD_CTRL until busy=0, then reads the sector buffer.
--
-- SPI: CPOL=0 CPHA=0 (SD card SPI mode).  MISO is sampled combinatorially at
--   the end of the high phase — adequate because MISO is stable for a full
--   SPI half-period before we latch it.  No explicit synchroniser needed at
--   25 MHz SPI / 100 MHz sys-clk.
--
-- Targets SD 2.0+ (SDHC/SDXC, block-addressed).  Falls back to SDSC byte-
--   addressing if CMD58 OCR CCS bit is clear.  Rejects SD 1.x (CMD8 error).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sd_spi_ctrl is
  generic (
    CLK_HZ : natural := 100_000_000
  );
  port (
    clk       : in  std_logic;
    resetn    : in  std_logic;
    -- bus interface (picosoc_top memory bus)
    sel       : in  std_logic;                      -- this peripheral selected
    bus_valid : in  std_logic;                      -- cpu_mem_valid
    bus_addr  : in  std_logic_vector(9 downto 2);  -- cpu_mem_addr[9:2]
    bus_wdata : in  std_logic_vector(31 downto 0);
    bus_wstrb : in  std_logic_vector( 3 downto 0);
    bus_rdata : out std_logic_vector(31 downto 0);
    bus_ready : out std_logic;
    -- SPI pins
    sd_cs_n   : out std_logic;
    sd_clk    : out std_logic;
    sd_mosi   : out std_logic;
    sd_miso   : in  std_logic
  );
end entity sd_spi_ctrl;

architecture rtl of sd_spi_ctrl is

  -- -------------------------------------------------------------------------
  -- SPI half-period counts (sys-clk cycles per SPI half-period)
  -- -------------------------------------------------------------------------
  constant SLOW_HALF : natural := CLK_HZ / (2 * 400_000);    -- ≈125 @ 100 MHz
  constant FAST_HALF : natural := CLK_HZ / (2 * 25_000_000); -- = 2  @ 100 MHz
  constant TOKEN_MAX : natural := 500_000;  -- poll timeout for 0xFE data token

  -- -------------------------------------------------------------------------
  -- SPI byte engine
  -- -------------------------------------------------------------------------
  type spi_st_t is (SPI_IDLE, SPI_LOW, SPI_HIGH);
  signal spi_st      : spi_st_t := SPI_IDLE;
  signal spi_half_r  : natural range 0 to SLOW_HALF := SLOW_HALF;
  signal spi_cnt     : natural range 0 to SLOW_HALF := 0;
  signal spi_bit_cnt : natural range 0 to 7  := 0;
  signal spi_tx_reg  : std_logic_vector(7 downto 0) := (others => '1');
  signal spi_rx_shift: std_logic_vector(7 downto 0) := (others => '0');
  -- Handshake between p_bus and p_spi:
  signal spi_tx_byte : std_logic_vector(7 downto 0) := (others => '1');
  signal spi_start   : std_logic := '0';  -- one-cycle pulse: p_sd → p_spi
  signal spi_rx_byte : std_logic_vector(7 downto 0) := (others => '0');
  signal spi_done    : std_logic := '0';  -- one-cycle pulse: p_spi → p_sd
  signal spi_fast    : std_logic := '0';  -- '0'=400 kHz init, '1'=25 MHz data

  -- -------------------------------------------------------------------------
  -- 512-byte sector buffer (128 × 32-bit): single full-word write port
  -- (SD side, p_sd) + registered word read port (bus side, p_bus).  Incoming
  -- bytes are packed into word_asm and committed one 32-bit word at a time so
  -- the array infers as a simple dual-port RAM rather than dissolving into
  -- flip-flops.  "distributed" → SLICEM LUTRAM (chosen: keeps BRAM columns
  -- free for the CPU); change to "block" for one RAMB18 if BRAM is preferred.
  -- -------------------------------------------------------------------------
  type sector_buf_t is array(0 to 127) of std_logic_vector(31 downto 0);
  signal sector_buf : sector_buf_t := (others => (others => '0'));
  attribute ram_style : string;
  attribute ram_style of sector_buf : signal is "distributed";

  -- little-endian byte assembly for the current buffer word (bytes 0..2;
  -- byte 3 is concatenated directly on the word write)
  signal word_asm : std_logic_vector(23 downto 0) := (others => '0');

  -- -------------------------------------------------------------------------
  -- SD card FSM
  -- -------------------------------------------------------------------------
  type sd_st_t is (
    S_POWER_UP,      -- ≥1 ms power-up delay
    S_SEND_CLOCKS,   -- 80+ dummy clocks, CS=1
    S_CMD_LEAD,      -- CS=0: drain 0xFF until MISO idle-high, then command
    S_CMD_SEND,      -- generic: shift-out 6-byte cmd_buf MSB-first
    S_CMD_RESP,      -- generic: poll 0xFF until valid R1 (≤64 tries)
    S_INIT_CHK0,     -- check CMD0 R1, dispatch CMD8
    S_INIT_TRAIL8,   -- discard 4 trailing R7 bytes, then dispatch CMD55
    S_INIT_ACMD41,   -- dispatch ACMD41 (called after CMD55 R1)
    S_INIT_ACMD_CHK, -- check ACMD41 R1: done / retry / error
    S_INIT_TRAIL58,  -- read 4 OCR bytes, extract CCS
    S_READY,         -- idle, waiting for firmware trigger
    S_READ_TOKEN,    -- poll for 0xFE data token
    S_READ_DATA,     -- receive 512 bytes into sector_buf
    S_READ_CRC,      -- receive and discard 2 CRC bytes
    S_READ_DESEL,    -- deassert CS, send 8 cleanup clocks
    S_ERROR          -- latched error; firmware writes 2 to SD_CTRL to reinit
  );
  signal sd_st     : sd_st_t := S_POWER_UP;
  signal next_st   : sd_st_t := S_READY;   -- S_CMD_RESP dispatch target

  signal cmd_buf   : std_logic_vector(47 downto 0) := (others => '0');
  signal cmd_step  : natural range 0 to 5 := 0;
  signal rx_try    : natural range 0 to 64 := 0;  -- R1 poll / lead-drain budget
  signal trail_cnt : natural range 0 to 3 := 0;
  signal acmd41_n  : natural range 0 to 4095 := 0;  -- ACMD41 retry counter
  signal r1_byte   : std_logic_vector(7 downto 0) := (others => '0');
  signal ocr_msb   : std_logic_vector(7 downto 0) := (others => '0');  -- OCR[31:24]
  signal sdhc      : std_logic := '0';   -- CCS bit from CMD58
  signal sd_busy   : std_logic := '1';   -- '1' during init or read
  signal sd_err    : std_logic := '0';
  signal resp_seen : std_logic := '0';   -- DEBUG: card returned >=1 valid R1
  signal miso_low_seen : std_logic := '0'; -- DEBUG: sd_miso ever driven low since power-up

  -- DEBUG: last raw byte seen while polling for R1.  History: shifted values
  -- here (e.g. 0x3f = R1 skewed 3..5 bits) diagnosed the missing post-CS
  -- lead-in clocks (NCS) that S_CMD_LEAD now provides — cards mis-anchor the
  -- command start bit without them.  Keep an eye on this if a new card fails.
  signal rx_raw    : std_logic_vector(7 downto 0) := (others => '0');

  signal sector_addr : std_logic_vector(31 downto 0) := (others => '0');

  -- buffer write position
  signal buf_word  : natural range 0 to 127 := 0;
  signal buf_byte  : natural range 0 to 3   := 0;
  signal crc_cnt   : natural range 0 to 1   := 0;

  -- token-wait counter
  signal tok_cnt   : natural range 0 to TOKEN_MAX := 0;

  -- power-up counter (≈2 ms at 100 MHz = 200 000 cycles)
  constant PU_TOP : natural := CLK_HZ / 500;
  signal pu_cnt    : natural range 0 to PU_TOP := PU_TOP;

  -- dummy-clock counter (10 bytes = 80 clocks, use 12 for margin)
  signal clk_cnt   : natural range 0 to 12 := 0;

  -- -------------------------------------------------------------------------
  -- Bus trigger pulses (driven by p_bus, read by p_sd)
  -- -------------------------------------------------------------------------
  signal start_read : std_logic := '0';  -- one-cycle pulse
  signal do_reinit  : std_logic := '0';  -- one-cycle pulse

  -- Bus response registers
  signal bus_ready_r : std_logic := '0';
  signal bus_rdata_r : std_logic_vector(31 downto 0) := (others => '0');

begin

  bus_ready <= bus_ready_r;
  bus_rdata <= bus_rdata_r;

  -- =========================================================================
  -- SPI byte engine  (CPOL=0 CPHA=0)
  --   Idle: CLK=0, CS controlled by SD FSM.
  --   Data captured on rising CLK; MOSI changes on falling CLK (or before first).
  --   Transfer: set MOSI=bit7, then toggle CLK for each of 8 bits.
  -- =========================================================================
  p_spi : process(clk)
  begin
    if rising_edge(clk) then
      spi_done <= '0';

      case spi_st is

        when SPI_IDLE =>
          sd_clk <= '0';
          if spi_start = '1' then
            spi_tx_reg  <= spi_tx_byte;
            spi_bit_cnt <= 7;
            sd_mosi     <= spi_tx_byte(7);  -- first bit before first rising edge
            if spi_fast = '1' then
              spi_half_r <= FAST_HALF;
              spi_cnt    <= FAST_HALF - 1;
            else
              spi_half_r <= SLOW_HALF;
              spi_cnt    <= SLOW_HALF - 1;
            end if;
            spi_st <= SPI_LOW;
          end if;

        when SPI_LOW =>
          if spi_cnt = 0 then
            sd_clk  <= '1';
            spi_cnt <= spi_half_r - 1;
            spi_st  <= SPI_HIGH;
          else
            spi_cnt <= spi_cnt - 1;
          end if;

        when SPI_HIGH =>
          if spi_cnt = 0 then
            -- sample MISO at end of high phase (after setup time from SD card)
            spi_rx_shift <= spi_rx_shift(6 downto 0) & sd_miso;
            sd_clk       <= '0';
            if spi_bit_cnt = 0 then
              spi_rx_byte <= spi_rx_shift(6 downto 0) & sd_miso;
              spi_done    <= '1';
              spi_st      <= SPI_IDLE;
            else
              spi_bit_cnt <= spi_bit_cnt - 1;
              spi_tx_reg  <= spi_tx_reg(6 downto 0) & '0';
              sd_mosi     <= spi_tx_reg(6);  -- next bit on falling edge
              spi_cnt     <= spi_half_r - 1;
              spi_st      <= SPI_LOW;
            end if;
          else
            spi_cnt <= spi_cnt - 1;
          end if;

      end case;

      if resetn = '0' then
        spi_st   <= SPI_IDLE;
        sd_clk   <= '0';
        sd_mosi  <= '1';   -- p_spi is the sole driver of sd_mosi; idle high
        spi_done <= '0';
      end if;
    end if;
  end process p_spi;

  -- =========================================================================
  -- SD card FSM
  --
  -- Generic command-send pattern:
  --   1. Set cmd_buf (6 bytes), cmd_step=0, next_st; go to S_CMD_SEND.
  --   2. S_CMD_SEND shifts cmd_buf left each byte, sends [47:40] via SPI.
  --   3. After byte 5, goes to S_CMD_RESP.
  --   4. S_CMD_RESP polls 0xFF bytes until MSB=0 (valid R1); captures r1_byte.
  --   5. Transitions to next_st.
  --
  -- SPI start pattern (used in every state that reads/writes SPI):
  --   IF  spi_done='1'  → process result, then issue next spi_start if needed.
  --   ELSIF spi_start='0' AND spi_st=SPI_IDLE → first-entry kick: issue spi_start.
  --   The ELSIF fires exactly once on state entry; subsequent bytes are kicked
  --   from the spi_done='1' branch.
  -- =========================================================================
  p_sd : process(clk)
  begin
    if rising_edge(clk) then
      spi_start <= '0';  -- default: clear; each state re-asserts as needed

      if resetn = '0' then
        sd_st    <= S_POWER_UP;
        sd_cs_n  <= '1';
        spi_fast <= '0';
        sd_busy  <= '1';
        sd_err   <= '0';
        sdhc     <= '0';
        resp_seen<= '0';
        miso_low_seen <= '0';
        rx_raw   <= (others => '0');
        pu_cnt   <= PU_TOP;
      else

        -- DEBUG sticky: latch if the card ever drives MISO low (i.e. it is
        -- selected, clocked, and responding). Overridden to '0' in S_POWER_UP
        -- so it only reflects activity from init onward (and after reinit).
        if sd_miso = '0' then
          miso_low_seen <= '1';
        end if;

        case sd_st is

          -- -----------------------------------------------------------------
          when S_POWER_UP =>
            sd_cs_n   <= '1';
            resp_seen <= '0';   -- covers reinit path (do_reinit → S_POWER_UP)
            miso_low_seen <= '0';
            if pu_cnt = 0 then
              clk_cnt <= 12;   -- 12 × 8 = 96 dummy clocks (≥74 required)
              sd_st   <= S_SEND_CLOCKS;
            else
              pu_cnt <= pu_cnt - 1;
            end if;

          -- -----------------------------------------------------------------
          -- CS=1, MOSI=1: clock the card into SPI mode with 96 dummy clocks.
          -- -----------------------------------------------------------------
          when S_SEND_CLOCKS =>
            if spi_done = '1' then
              if clk_cnt = 0 then
                -- assert CS, send CMD0 (GO_IDLE_STATE); CRC=0x95 required
                sd_cs_n    <= '0';
                cmd_buf    <= x"40_00_00_00_00_95";
                cmd_step   <= 0;
                next_st    <= S_INIT_CHK0;
                sd_st      <= S_CMD_LEAD;
              else
                clk_cnt     <= clk_cnt - 1;
                spi_tx_byte <= x"FF";
                spi_start   <= '1';
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- Command lead-in (QNICE-parity): CS is already low; clock 0xFF
          -- until MISO reads idle-high (drains an in-flight response/stream)
          -- or the budget runs out, then send the command.  rx_try doubles
          -- as the drain budget here; S_CMD_SEND re-zeros it for S_CMD_RESP.
          -- -----------------------------------------------------------------
          when S_CMD_LEAD =>
            if spi_done = '1' then
              if spi_rx_byte = x"FF" or rx_try = 64 then
                sd_st <= S_CMD_SEND;
              else
                rx_try      <= rx_try + 1;
                spi_tx_byte <= x"FF";
                spi_start   <= '1';
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              rx_try      <= 0;
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- Generic: shift-out 6-byte cmd_buf MSB-first.
          -- On each spi_done: shift buf left by 8, send new [47:40].
          -- After byte 5: go to S_CMD_RESP.
          -- -----------------------------------------------------------------
          when S_CMD_SEND =>
            if spi_done = '1' then
              if cmd_step = 5 then
                rx_try  <= 0;
                sd_st   <= S_CMD_RESP;
              else
                cmd_step    <= cmd_step + 1;
                -- send next byte (currently at [39:32], will be [47:40] after shift)
                spi_tx_byte <= cmd_buf(39 downto 32);
                spi_start   <= '1';
                cmd_buf     <= cmd_buf(39 downto 0) & x"FF";
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= cmd_buf(47 downto 40);
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- Generic: poll 0xFF until R1 (MSB=0), capture in r1_byte.
          -- 64 retries before declaring error; rx_raw keeps the last byte the
          -- wire carried for the SD_CTRL diagnostic readback.
          -- -----------------------------------------------------------------
          when S_CMD_RESP =>
            if spi_done = '1' then
              rx_raw <= spi_rx_byte;
              if spi_rx_byte(7) = '0' then
                r1_byte   <= spi_rx_byte;
                resp_seen <= '1';   -- DEBUG: card answered at least one command
                sd_st     <= next_st;
              elsif rx_try = 64 then
                sd_st   <= S_ERROR;
              else
                rx_try      <= rx_try + 1;
                spi_tx_byte <= x"FF";
                spi_start   <= '1';
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- After CMD0 R1: expect 0x01 (idle).  Dispatch CMD8.
          -- CMD8: SEND_IF_COND; VHS=1 (2.7–3.6 V), check pattern=0xAA.
          -- CRC 0x87 is correct for CMD8 + argument 0x000001AA.
          -- -----------------------------------------------------------------
          when S_INIT_CHK0 =>
            if r1_byte = x"01" then
              trail_cnt  <= 3;  -- will read 4 extra R7 bytes in TRAIL8
              cmd_buf    <= x"48_00_00_01_AA_87";
              cmd_step   <= 0;
              next_st    <= S_INIT_TRAIL8;
              sd_st      <= S_CMD_LEAD;
            else
              sd_st <= S_ERROR;  -- card did not enter SPI mode
            end if;

          -- -----------------------------------------------------------------
          -- After CMD8 R1: discard 4 trailing R7 bytes, then send CMD55.
          -- R1=0x05 (illegal command) means SD 1.x — not supported.
          -- -----------------------------------------------------------------
          when S_INIT_TRAIL8 =>
            if r1_byte = x"05" then
              sd_st <= S_ERROR;   -- SD 1.x not supported
            elsif spi_done = '1' then
              if trail_cnt = 0 then
                -- 4 bytes read; dispatch CMD55 (APP_CMD prefix for ACMD41)
                acmd41_n   <= 0;
                cmd_buf    <= x"77_00_00_00_00_FF";
                cmd_step   <= 0;
                next_st    <= S_INIT_ACMD41;
                sd_st      <= S_CMD_LEAD;
              else
                trail_cnt   <= trail_cnt - 1;
                spi_tx_byte <= x"FF";
                spi_start   <= '1';
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- After CMD55 R1: dispatch ACMD41 with HCS=1.
          -- -----------------------------------------------------------------
          when S_INIT_ACMD41 =>
            cmd_buf    <= x"69_40_00_00_00_FF";  -- ACMD41, HCS=1
            cmd_step   <= 0;
            next_st    <= S_INIT_ACMD_CHK;
            sd_st      <= S_CMD_LEAD;

          -- -----------------------------------------------------------------
          -- After ACMD41 R1:
          --   0x00 = card ready → CMD58 to read OCR
          --   0x01 = still initialising → retry (CMD55 + ACMD41 again)
          --   other = error
          -- -----------------------------------------------------------------
          when S_INIT_ACMD_CHK =>
            if r1_byte = x"00" then
              -- Card ready; read OCR via CMD58 to detect SDHC (CCS bit)
              trail_cnt  <= 3;
              cmd_buf    <= x"7A_00_00_00_00_FF";
              cmd_step   <= 0;
              next_st    <= S_INIT_TRAIL58;
              sd_st      <= S_CMD_LEAD;
            elsif r1_byte = x"01" then
              if acmd41_n = 4000 then
                sd_st <= S_ERROR;  -- init timeout (~1 s at 400 kHz)
              else
                acmd41_n   <= acmd41_n + 1;
                cmd_buf    <= x"77_00_00_00_00_FF";  -- retry CMD55
                cmd_step   <= 0;
                next_st    <= S_INIT_ACMD41;
                sd_st      <= S_CMD_LEAD;
              end if;
            else
              sd_st <= S_ERROR;
            end if;

          -- -----------------------------------------------------------------
          -- After CMD58 R1: read 4 OCR bytes.  First byte contains CCS (bit 6).
          -- After all 4: switch to fast clock and enter S_READY.
          -- -----------------------------------------------------------------
          when S_INIT_TRAIL58 =>
            if spi_done = '1' then
              if trail_cnt = 3 then
                ocr_msb <= spi_rx_byte;  -- capture OCR[31:24]; CCS = bit 6
              end if;
              if trail_cnt = 0 then
                sdhc     <= ocr_msb(6);
                spi_fast <= '1';
                sd_busy  <= '0';
                sd_cs_n  <= '1';
                sd_st    <= S_READY;
              else
                trail_cnt   <= trail_cnt - 1;
                spi_tx_byte <= x"FF";
                spi_start   <= '1';
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- Idle.  CS=1.  Wait for firmware to write 1 (read) or 2 (reinit).
          -- -----------------------------------------------------------------
          when S_READY =>
            sd_busy <= '0';
            sd_cs_n <= '1';
            if do_reinit = '1' then
              sd_err   <= '0';
              sd_busy  <= '1';
              spi_fast <= '0';
              sdhc     <= '0';
              pu_cnt   <= PU_TOP;
              sd_st    <= S_POWER_UP;
            elsif start_read = '1' then
              sd_busy   <= '1';
              sd_cs_n   <= '0';
              tok_cnt   <= 0;
              cmd_step  <= 0;
              next_st   <= S_READ_TOKEN;
              -- Build CMD17: block read.
              -- SDHC: argument = sector number (block address).
              -- SDSC: argument = byte address = sector_addr * 512.
              if sdhc = '1' then
                cmd_buf <= x"51" & sector_addr & x"FF";
              else
                cmd_buf <= x"51" &
                           std_logic_vector(
                             shift_left(unsigned(sector_addr), 9)
                           ) & x"FF";
              end if;
              sd_st <= S_CMD_LEAD;
            end if;

          -- -----------------------------------------------------------------
          -- After CMD17 R1: poll 0xFF until we see data token 0xFE.
          -- 0x0X with bit7=0 and bit4=0 is a data error token.
          -- -----------------------------------------------------------------
          when S_READ_TOKEN =>
            if spi_done = '1' then
              if spi_rx_byte = x"FE" then
                buf_word <= 0;
                buf_byte <= 0;
                sd_st    <= S_READ_DATA;
              elsif spi_rx_byte(4) = '0' and spi_rx_byte(7) = '0' then
                sd_st <= S_ERROR;  -- data error token
              elsif tok_cnt = TOKEN_MAX then
                sd_st <= S_ERROR;  -- read timeout
              else
                tok_cnt     <= tok_cnt + 1;
                spi_tx_byte <= x"FF";
                spi_start   <= '1';
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- Receive 512 bytes into sector_buf (little-endian word packing).
          -- -----------------------------------------------------------------
          when S_READ_DATA =>
            if spi_done = '1' then
              -- Pack bytes 0..2 into word_asm; on byte 3 commit the whole
              -- 32-bit word in a single write (little-endian).
              case buf_byte is
                when 0 => word_asm( 7 downto  0) <= spi_rx_byte;
                when 1 => word_asm(15 downto  8) <= spi_rx_byte;
                when 2 => word_asm(23 downto 16) <= spi_rx_byte;
                when 3 => sector_buf(buf_word) <= spi_rx_byte & word_asm;
              end case;
              if buf_byte = 3 then
                buf_byte <= 0;
                if buf_word = 127 then
                  crc_cnt <= 1;
                  sd_st   <= S_READ_CRC;
                else
                  buf_word    <= buf_word + 1;
                  spi_tx_byte <= x"FF";
                  spi_start   <= '1';
                end if;
              else
                buf_byte    <= buf_byte + 1;
                spi_tx_byte <= x"FF";
                spi_start   <= '1';
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- Receive and discard 2 CRC bytes.
          -- -----------------------------------------------------------------
          when S_READ_CRC =>
            if spi_done = '1' then
              if crc_cnt = 0 then
                sd_st <= S_READ_DESEL;
              else
                crc_cnt     <= crc_cnt - 1;
                spi_tx_byte <= x"FF";
                spi_start   <= '1';
              end if;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- Deassert CS, send 8 cleanup clocks (SD spec requirement).
          -- -----------------------------------------------------------------
          when S_READ_DESEL =>
            sd_cs_n <= '1';
            if spi_done = '1' then
              sd_busy <= '0';
              sd_st   <= S_READY;
            elsif spi_start = '0' and spi_st = SPI_IDLE then
              spi_tx_byte <= x"FF";
              spi_start   <= '1';
            end if;

          -- -----------------------------------------------------------------
          -- Error: latch sd_err='1'.  Firmware writes 2 to SD_CTRL to reinit.
          -- -----------------------------------------------------------------
          when S_ERROR =>
            sd_busy <= '0';
            sd_err  <= '1';
            sd_cs_n <= '1';
            if do_reinit = '1' then
              sd_err   <= '0';
              sd_busy  <= '1';
              spi_fast <= '0';
              sdhc     <= '0';
              pu_cnt   <= PU_TOP;
              sd_st    <= S_POWER_UP;
            end if;

        end case;
      end if;
    end if;
  end process p_sd;

  -- =========================================================================
  -- Bus interface
  --
  -- Address decode within the SD peripheral (bus_addr = cpu_mem_addr[9:2]):
  --   0x40  (bit6=1, bit7=0)  SD_CTRL  read/write
  --   0x41  (bit6=1, bit7=0)  SD_ADDR  read/write
  --   0x80..0xFF (bit7=1)     sector buffer word [6:0]
  --
  -- Generates start_read and do_reinit as one-cycle pulses.
  -- Responds in 1 registered cycle (same latency as GPIO in picosoc_top).
  -- =========================================================================
  p_bus : process(clk)
    variable word_idx : natural range 0 to 127;
  begin
    if rising_edge(clk) then
      bus_ready_r <= '0';
      start_read  <= '0';
      do_reinit   <= '0';

      if resetn = '0' then
        sector_addr <= (others => '0');
      elsif sel = '1' and bus_valid = '1' and bus_ready_r = '0' then
        bus_ready_r <= '1';

        if bus_addr(9) = '1' then
          -- ---------------------------------------------------------------
          -- Sector buffer read  (0x8000_0200..0x8000_03FC)
          -- bus_addr[9:2] = cpu_mem_addr[9:2]; bit9='1' → buffer region.
          -- word index = bus_addr[8:2] (7 bits → 0..127)
          -- ---------------------------------------------------------------
          word_idx    := to_integer(unsigned(bus_addr(8 downto 2)));
          bus_rdata_r <= sector_buf(word_idx);

        elsif bus_addr(2) = '0' then
          -- ---------------------------------------------------------------
          -- SD_CTRL  (0x8000_0100)
          -- ---------------------------------------------------------------
          if bus_wstrb /= "0000" then
            if bus_wdata(0) = '1' then
              start_read <= '1';
            end if;
            if bus_wdata(1) = '1' then
              do_reinit <= '1';
            end if;
          end if;
          -- [31:24] last R1, [23:16] FSM state (sd_st_t'pos; S_READY=10,
          -- S_ERROR=15), [15:8] last raw poll byte, [4] miso_low_seen,
          -- [3] resp_seen, [2:0] sdhc/err/busy.  At S_ERROR: raw=0xFF ⇒ card
          -- silent; raw with stray zeros ⇒ card answered off byte boundary
          -- (historically: missing NCS lead-in clocks — see S_CMD_LEAD).
          bus_rdata_r <= r1_byte
                       & std_logic_vector(to_unsigned(sd_st_t'pos(sd_st), 8))
                       & rx_raw
                       & "000" & miso_low_seen & resp_seen
                       & sdhc & sd_err & sd_busy;

        else
          -- ---------------------------------------------------------------
          -- SD_ADDR  (0x8000_0104)
          -- ---------------------------------------------------------------
          if bus_wstrb /= "0000" then
            sector_addr <= bus_wdata;
          end if;
          bus_rdata_r <= sector_addr;

        end if;
      end if;
    end if;
  end process p_bus;

end architecture rtl;
