-- picosoc_top.vhd — PicoRV32 SoC for the M65 DFX shell RM.
--
-- Memory map:
--   0x0000_0000 – 0x0000_FFFF  64 KB BRAM  (instructions + data, 16 K words)
--   0x8000_0000                LED register [1:0]  write = drive LEDs
--   0x8000_0004                GPIO input   [0]    button
--   0x8000_0010                DESC_CTRL  write any = GO; read [0] busy,
--                              [1] err, [15:8] diag code (shell load
--                              descriptor — see shell_desc.h / desc_proxy)
--   0x8000_0014                DESC_MODE_PART [7:4] mode 0=raw/1=chain,
--                              [3:0] partition 0=auto/1..4=MBR slot
--   0x8000_0018                DESC_START  raw LBA or start cluster
--   0x8000_001C                DESC_LEN    byte count
--   0x8000_0080..0x8000_0090   C64 keyboard (kbd_ctrl: typing queue, modifier
--                              state, raw matrix window — see kbd_ctrl.vhd)
--   0x8000_0100                SD_CTRL  read={sdhc,err,busy}, write 1=read 2=reinit
--   0x8000_0104                SD_ADDR  sector address (32-bit)
--   0x8000_0200..0x8000_03FC   SD sector buffer (128 × 32-bit, little-endian)
--   0x8002_0000..0x8002_03E7   Screen RAM  (40×25 chars, 4 per 32-bit word)
--   0x8003_0000..0x8003_03E7   Colour RAM  (one byte per cell, same layout
--                              as screen RAM; [3:0] = foreground colour,
--                              [7:4] reserved for future attributes)
--   0x8004_0000                QSPI_CTRL  write: action byte; read: status bits
--   0x8004_0004                QSPI_ADDR  flash block address (32-bit)
--   0x8004_0200..0x8004_03FC   QSPI sector buffer (128 × 32-bit, read-only)
--   0x8006_0000                VID_RASTER [9:0] read-only raster line
--                              (0..749; counts through blanking, >=720 = vblank)
--   0x8006_0004                VID_BG     [7:0] background colour palette index
--   0x8006_0008                VID_BORDER [7:0] border colour palette index
--   0x8006_000C                reserved (was VID_TEXT; per-cell foreground
--                              colour now comes from colour RAM)
--
-- UART_BOOT generic (default true):
--   true  — CPU is held in reset; upload firmware via the bootloader protocol
--           before the CPU starts.  For standalone development builds.
--   false — CPU boots immediately from C_FIRMWARE.  Bootloader logic is
--           synthesised away.  For DFX RMs where C_FIRMWARE is baked in.
--
-- Bootloader protocol (UART_BOOT=true):
--   4 bytes  magic   0xBE 0xEF 0xCA 0xFE
--   2 bytes  word_count  (little-endian, 0..16383)
--   word_count × 4 bytes  program data (little-endian 32-bit words)
--   → CPU reset released; repeatable by sending magic again.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.firmware_pkg.all;

entity picosoc_top is
  generic (
    CLK_HZ    : natural := 100_000_000;
    BAUD      : natural := 2_000_000;
    UART_BOOT : boolean := true;
    -- false: S25FL128L/256L controller (Wukong); true: S25FL128S/256S/512S
    -- (MEGA65 R3-R6 flash). Same MMIO map; firmware detects geometry at init.
    QSPI_FLASH_S : boolean := false
  );
  port (
    clk       : in  std_logic;
    resetn    : in  std_logic;
    uart_rx_i : in  std_logic;   -- connected even when UART_BOOT=false (harmless)
    button    : in  std_logic;
    leds      : out std_logic_vector(1 downto 0);

    -- Keyboard matrix (0x8000_0080; typing queue in kbd_ctrl; the scanner
    -- lives in the board wrapper and presents the M2M matrix interface)
    matrix_col_i     : in  std_logic_vector(7 downto 0);
    matrix_col_idx_o : out integer range 0 to 9;
    -- SPI SD card (connect to board or tie off: sd_miso_i='1', others=open)
    sd_cs_n_o : out std_logic;
    sd_clk_o  : out std_logic;
    sd_mosi_o : out std_logic;
    sd_miso_i : in  std_logic;

    -- Screen RAM port (0x8002_0000; drives screen_ram Port A in rm_top).
    -- Byte-enable write: scrn_we_o[N]='1' writes byte N of scrn_wdata_o.
    -- scrn_we_o is pulsed for exactly one sys_clk cycle per bus transaction.
    -- Reads have 1-cycle latency (same timing as BRAM); scrn_rdata_i is the
    -- registered output of screen_ram Port A.
    scrn_we_o    : out std_logic_vector(3 downto 0);
    scrn_addr_o  : out std_logic_vector(7 downto 0);  -- word address 0..249
    scrn_wdata_o : out std_logic_vector(31 downto 0);
    scrn_rdata_i : in  std_logic_vector(31 downto 0);

    -- Colour RAM port (0x8003_0000; drives color_ram Port A in rm_top).
    -- Shares scrn_addr_o/scrn_wdata_o with the screen RAM port (both RAMs
    -- have the same word layout); only the write enables and read data
    -- differ.  Timing identical to the screen RAM port.
    clr_we_o     : out std_logic_vector(3 downto 0);
    clr_rdata_i  : in  std_logic_vector(31 downto 0);

    -- QSPI flash (0x8004_0000; connect to board QSPI pins or tie off)
    qspi_db_o    : out std_logic_vector(3 downto 0);
    qspi_db_i    : in  std_logic_vector(3 downto 0);
    qspi_db_oe_o : out std_logic;
    qspi_csn_o   : out std_logic;
    qspi_clk_o   : out std_logic;

    -- Video registers (0x8006_0000; connect to vdp in rm_top).
    -- raster_i is vdp's raster line in the hdmi_clk domain (async to
    -- clk; synchronized inside).  Colour outputs are registers held in the
    -- clk domain; vdp synchronizes them on its side.
    raster_i       : in  std_logic_vector(9 downto 0);
    bg_color_o     : out std_logic_vector(7 downto 0);
    border_color_o : out std_logic_vector(7 downto 0);

    -- Shell load-descriptor proxy over the reserved boundary pins
    -- (0x8000_0010; serialized register writes, see desc_proxy.vhd in the
    -- shell). Tie rsv_i to zeros for standalone builds.
    rsv_i : in  std_logic_vector(15 downto 0) := (others => '0');
    rsv_o : out std_logic_vector(15 downto 0)
  );
end entity picosoc_top;

architecture rtl of picosoc_top is

  component picorv32 is
    generic (
      COMPRESSED_ISA  : integer := 0;
      ENABLE_MUL      : integer := 0;
      ENABLE_DIV      : integer := 0;
      ENABLE_COUNTERS : integer := 1;
      REGS_INIT_ZERO  : integer := 0
    );
    port (
      clk       : in  std_logic;
      resetn    : in  std_logic;
      mem_valid : out std_logic;
      mem_instr : out std_logic;
      mem_ready : in  std_logic;
      mem_addr  : out std_logic_vector(31 downto 0);
      mem_wdata : out std_logic_vector(31 downto 0);
      mem_wstrb : out std_logic_vector( 3 downto 0);
      mem_rdata : in  std_logic_vector(31 downto 0)
    );
  end component picorv32;

  -- -----------------------------------------------------------------------
  -- Constants
  -- -----------------------------------------------------------------------
  constant MEM_WORDS : natural := 16384;    -- 64 KB
  constant CLK_DIV   : natural := CLK_HZ / BAUD;

  -- -----------------------------------------------------------------------
  -- 64 KB BRAM — Vivado SDP inference (separate write/read processes).
  -- C_FIRMWARE from firmware_pkg provides the initial contents.
  -- -----------------------------------------------------------------------
  attribute ram_style        : string;
  signal bram                : firmware_t := C_FIRMWARE;
  attribute ram_style of bram: signal is "block";

  signal bram_rdout : std_logic_vector(31 downto 0) := (others => '0');

  -- BRAM write-port mux (boot FSM vs CPU)
  signal bram_we    : std_logic;
  signal bram_be    : std_logic_vector(3 downto 0);
  signal bram_waddr : natural range 0 to MEM_WORDS-1;
  signal bram_wdata : std_logic_vector(31 downto 0);
  signal bram_raddr : natural range 0 to MEM_WORDS-1;

  -- -----------------------------------------------------------------------
  -- PicoRV32 bus
  -- -----------------------------------------------------------------------
  signal cpu_mem_valid : std_logic;
  signal cpu_mem_instr : std_logic;
  signal cpu_mem_ready : std_logic;
  signal cpu_mem_addr  : std_logic_vector(31 downto 0);
  signal cpu_mem_wdata : std_logic_vector(31 downto 0);
  signal cpu_mem_wstrb : std_logic_vector( 3 downto 0);
  signal cpu_mem_rdata : std_logic_vector(31 downto 0);

  signal sel_ram      : std_logic;
  signal sel_gpio     : std_logic;
  signal sel_kbd      : std_logic;
  signal sel_sd       : std_logic;
  signal sel_scrn     : std_logic;
  signal sel_clr      : std_logic;
  signal sel_qspi     : std_logic;
  signal sel_vid      : std_logic;
  signal cpu_wr_en    : std_logic;     -- CPU RAM write this cycle

  signal mem_ready_r  : std_logic := '0';
  signal sel_ram_d    : std_logic := '0';  -- sel_ram delayed 1 cycle for rdata mux
  signal sel_scrn_d   : std_logic := '0'; -- sel_scrn delayed 1 cycle for rdata mux
  signal sel_clr_d    : std_logic := '0'; -- sel_clr delayed 1 cycle for rdata mux
  signal gpio_rdata_r : std_logic_vector(31 downto 0) := (others => '0');
  signal leds_r       : std_logic_vector(1 downto 0)  := (others => '0');

  -- SD controller bus signals
  signal sd_bus_ready   : std_logic := '0';
  signal sd_bus_rdata   : std_logic_vector(31 downto 0) := (others => '0');

  -- QSPI controller bus signals
  signal qspi_bus_ready : std_logic := '0';
  signal qspi_bus_rdata : std_logic_vector(31 downto 0) := (others => '0');

  -- keyboard controller bus signals
  signal kbd_bus_ready : std_logic := '0';
  signal kbd_bus_rdata : std_logic_vector(31 downto 0) := (others => '0');

  -- Shell load descriptor (0x8000_0010): held registers + the serializer
  -- that clocks them into the shell's desc_proxy over rsv_o (10 items:
  -- MODE_PART, START MSB..LSB, LEN MSB..LSB, GO; toggle handshake per item).
  signal desc_mode_part : std_logic_vector(7 downto 0) := (others => '0');
  signal desc_start     : std_logic_vector(31 downto 0) := (others => '0');
  signal desc_len       : std_logic_vector(31 downto 0) := (others => '0');
  signal ser_go         : std_logic := '0';  -- pulse from p_bus
  signal ser_busy       : std_logic := '0';
  signal ser_req_r      : std_logic := '0';
  signal ser_idx_r      : unsigned(3 downto 0) := (others => '0');
  signal ser_data_r     : std_logic_vector(7 downto 0) := (others => '0');
  signal ser_wait       : std_logic := '0';

  -- Video registers (0x8006_0000)
  signal bg_color_r     : std_logic_vector(7 downto 0) := (others => '0');
  signal border_color_r : std_logic_vector(7 downto 0) := (others => '0');
  -- raster_i CDC (hdmi_clk → clk): 2-FF sync per bit, then commit only when
  -- two consecutive samples agree.  The raster line changes once per
  -- scanline (~1350 pixel clocks), so a sample torn across the increment
  -- never repeats and is dropped by the equality check.
  signal raster_meta : std_logic_vector(9 downto 0) := (others => '0');
  signal raster_sync : std_logic_vector(9 downto 0) := (others => '0');
  signal raster_prev : std_logic_vector(9 downto 0) := (others => '0');
  signal raster_r    : std_logic_vector(9 downto 0) := (others => '0');

  -- -----------------------------------------------------------------------
  -- CPU reset (external AND boot FSM)
  -- -----------------------------------------------------------------------
  signal cpu_resetn       : std_logic;
  signal cpu_boot_resetn  : std_logic := '0';  -- '1' = running

  -- -----------------------------------------------------------------------
  -- UART RX (8N1)
  -- -----------------------------------------------------------------------
  type rx_state_t is (RX_IDLE, RX_START, RX_DATA, RX_STOP);
  -- 2-FF synchronizer: uart_rx_i is the raw async pad (the shell forwards
  -- rsrx unregistered across the DFX boundary); the FSM must only ever see
  -- rx_sync(1).
  signal rx_sync    : std_logic_vector(1 downto 0) := (others => '1');
  attribute async_reg : string;
  attribute async_reg of rx_sync : signal is "true";
  attribute async_reg of raster_meta, raster_sync : signal is "true";
  signal rx_state   : rx_state_t              := RX_IDLE;
  signal rx_clk_cnt : natural range 0 to CLK_DIV := 0;
  signal rx_bit_cnt : natural range 0 to 7    := 0;
  signal rx_shift   : std_logic_vector(7 downto 0) := (others => '0');
  signal rx_valid   : std_logic               := '0';
  signal rx_byte    : std_logic_vector(7 downto 0) := (others => '0');

  -- -----------------------------------------------------------------------
  -- Boot FSM
  -- -----------------------------------------------------------------------
  type boot_state_t is (S_MAGIC0, S_MAGIC1, S_MAGIC2, S_MAGIC3,
                        S_COUNT0, S_COUNT1, S_RECV, S_RUNNING);
  signal boot_state   : boot_state_t         := S_MAGIC0;
  signal word_count   : unsigned(13 downto 0) := (others => '0');
  signal boot_addr    : unsigned(13 downto 0) := (others => '0');
  signal byte_in_word : unsigned( 1 downto 0) := (others => '0');
  signal word_buf     : std_logic_vector(23 downto 0) := (others => '0');
  signal boot_wr_en   : std_logic             := '0';
  signal boot_wr_addr : unsigned(13 downto 0) := (others => '0');
  signal boot_wr_data : std_logic_vector(31 downto 0) := (others => '0');
  -- Escape decoder: upload.py replaces 0xAA→0xAA 0x00 in the payload to
  -- prevent the shell's ICAP loader sync word 0xAA995566 from appearing.
  signal in_escape    : std_logic             := '0';

begin

  -- -----------------------------------------------------------------------
  -- CPU reset: held by boot FSM (UART_BOOT=true) or directly by resetn
  -- -----------------------------------------------------------------------
  cpu_resetn <= resetn when not UART_BOOT
                else (resetn and cpu_boot_resetn);

  -- -----------------------------------------------------------------------
  -- PicoRV32
  -- -----------------------------------------------------------------------
  i_cpu : picorv32
    generic map (
      COMPRESSED_ISA  => 1,
      ENABLE_MUL      => 0,
      ENABLE_DIV      => 0,
      ENABLE_COUNTERS => 0,
      REGS_INIT_ZERO  => 1
    )
    port map (
      clk       => clk,
      resetn    => cpu_resetn,
      mem_valid => cpu_mem_valid,
      mem_instr => cpu_mem_instr,
      mem_ready => cpu_mem_ready,
      mem_addr  => cpu_mem_addr,
      mem_wdata => cpu_mem_wdata,
      mem_wstrb => cpu_mem_wstrb,
      mem_rdata => cpu_mem_rdata
    );

  cpu_mem_ready <= mem_ready_r or sd_bus_ready or qspi_bus_ready or kbd_bus_ready;
  cpu_mem_rdata <= bram_rdout        when sel_ram_d     = '1'
                   else scrn_rdata_i  when sel_scrn_d   = '1'
                   else clr_rdata_i   when sel_clr_d    = '1'
                   else sd_bus_rdata  when sd_bus_ready  = '1'
                   else qspi_bus_rdata when qspi_bus_ready = '1'
                   else kbd_bus_rdata when kbd_bus_ready = '1'
                   else gpio_rdata_r;
  leds          <= leds_r;

  -- Screen/colour RAM write outputs: pulsed for exactly one cycle per bus
  -- transaction (cpu_mem_valid='1' and mem_ready_r='0' is the first and only
  -- active cycle).  Address and write data are shared by both RAMs.
  scrn_we_o    <= cpu_mem_wstrb when (cpu_mem_valid = '1' and mem_ready_r = '0'
                                      and sel_scrn = '1') else (others => '0');
  clr_we_o     <= cpu_mem_wstrb when (cpu_mem_valid = '1' and mem_ready_r = '0'
                                      and sel_clr = '1') else (others => '0');
  scrn_addr_o  <= cpu_mem_addr(9 downto 2);
  scrn_wdata_o <= cpu_mem_wdata;

  -- -----------------------------------------------------------------------
  -- Address decode
  --   RAM:   addr[31:16] = 0x0000
  --   GPIO:  addr[31]='1', addr[18:17]="00", addr[9:7]="000" → 0x8000_0000..0x8000_007F
  --   KBD:   addr[31]='1', addr[18:17]="00", addr[9:7]="001" → 0x8000_0080..0x8000_00FF
  --   SD:    addr[31]='1', addr[18:17]="00", addr[9:8]/="00" → 0x8000_0100..0x8000_03FF
  --   SCRN:  addr[31]='1', addr[18:17]="01", addr[16]='0'    → 0x8002_0000..
  --   CLR:   addr[31]='1', addr[18:17]="01", addr[16]='1'    → 0x8003_0000..
  --   QSPI:  addr[31]='1', addr[18:17]="10"                  → 0x8004_0000..
  --   VID:   addr[31]='1', addr[18:17]="11"                  → 0x8006_0000..
  -- -----------------------------------------------------------------------
  sel_ram  <= '1' when cpu_mem_addr(31 downto 16) = x"0000" else '0';
  sel_gpio <= '1' when cpu_mem_addr(31) = '1'
                   and cpu_mem_addr(18 downto 17) = "00"
                   and cpu_mem_addr(9 downto 8) = "00"
                   and cpu_mem_addr(7) = '0' else '0';
  sel_kbd  <= '1' when cpu_mem_addr(31) = '1'
                   and cpu_mem_addr(18 downto 17) = "00"
                   and cpu_mem_addr(9 downto 8) = "00"
                   and cpu_mem_addr(7) = '1' else '0';
  sel_sd   <= '1' when cpu_mem_addr(31) = '1'
                   and cpu_mem_addr(18 downto 17) = "00"
                   and cpu_mem_addr(9 downto 8) /= "00" else '0';
  sel_scrn <= '1' when cpu_mem_addr(31) = '1'
                   and cpu_mem_addr(18 downto 17) = "01"
                   and cpu_mem_addr(16) = '0' else '0';
  sel_clr  <= '1' when cpu_mem_addr(31) = '1'
                   and cpu_mem_addr(18 downto 17) = "01"
                   and cpu_mem_addr(16) = '1' else '0';
  sel_qspi <= '1' when cpu_mem_addr(31) = '1'
                   and cpu_mem_addr(18 downto 17) = "10" else '0';
  sel_vid  <= '1' when cpu_mem_addr(31) = '1'
                   and cpu_mem_addr(18 downto 17) = "11" else '0';

  -- CPU is writing to RAM this cycle (for bram_we mux)
  cpu_wr_en <= '1' when cpu_mem_valid = '1' and mem_ready_r = '0'
                        and sel_ram = '1' and cpu_mem_wstrb /= "0000"
               else '0';

  -- -----------------------------------------------------------------------
  -- BRAM write-port mux: boot FSM takes priority while cpu_boot_resetn='0'
  -- -----------------------------------------------------------------------
  bram_we    <= boot_wr_en  when (UART_BOOT and cpu_boot_resetn = '0')
                else cpu_wr_en;
  bram_be    <= "1111"      when (UART_BOOT and cpu_boot_resetn = '0')
                else cpu_mem_wstrb;
  bram_waddr <= to_integer(boot_wr_addr)
                when (UART_BOOT and cpu_boot_resetn = '0')
                else to_integer(unsigned(cpu_mem_addr(15 downto 2)));
  bram_wdata <= boot_wr_data
                when (UART_BOOT and cpu_boot_resetn = '0')
                else cpu_mem_wdata;

  -- Read address is always the CPU address (CPU is the only reader)
  bram_raddr <= to_integer(unsigned(cpu_mem_addr(15 downto 2)));

  -- -----------------------------------------------------------------------
  -- BRAM write process (Vivado SDP write port)
  -- -----------------------------------------------------------------------
  p_bram_wr : process (clk)
  begin
    if rising_edge(clk) then
      if bram_we = '1' then
        if bram_be(0) = '1' then bram(bram_waddr)( 7 downto  0) <= bram_wdata( 7 downto  0); end if;
        if bram_be(1) = '1' then bram(bram_waddr)(15 downto  8) <= bram_wdata(15 downto  8); end if;
        if bram_be(2) = '1' then bram(bram_waddr)(23 downto 16) <= bram_wdata(23 downto 16); end if;
        if bram_be(3) = '1' then bram(bram_waddr)(31 downto 24) <= bram_wdata(31 downto 24); end if;
      end if;
    end if;
  end process p_bram_wr;

  -- -----------------------------------------------------------------------
  -- BRAM read process (Vivado SDP read port — 1-cycle registered latency)
  -- -----------------------------------------------------------------------
  p_bram_rd : process (clk)
  begin
    if rising_edge(clk) then
      bram_rdout <= bram(bram_raddr);
    end if;
  end process p_bram_rd;

  -- -----------------------------------------------------------------------
  -- CPU bus: mem_ready + GPIO
  -- -----------------------------------------------------------------------
  p_bus : process (clk)
  begin
    if rising_edge(clk) then
      mem_ready_r <= '0';
      sel_ram_d   <= '0';
      sel_scrn_d  <= '0';
      sel_clr_d   <= '0';
      ser_go      <= '0';
      if cpu_resetn = '0' then
        leds_r         <= (others => '0');
        bg_color_r     <= (others => '0');
        border_color_r <= (others => '0');
      elsif cpu_mem_valid = '1' and mem_ready_r = '0' then
        if sel_ram = '1' then
          -- BRAM: registered read gives bram_rdout valid next cycle; assert
          -- ready now so CPU samples it on that same next posedge.
          mem_ready_r <= '1';
          sel_ram_d   <= '1';
        elsif sel_scrn = '1' then
          -- Screen RAM: write handled combinatorially by scrn_we_o; read data
          -- arrives 1 cycle later via scrn_rdata_i (same pattern as BRAM).
          mem_ready_r <= '1';
          sel_scrn_d  <= '1';
        elsif sel_clr = '1' then
          -- Colour RAM: same pattern as screen RAM (clr_we_o / clr_rdata_i).
          mem_ready_r <= '1';
          sel_clr_d   <= '1';
        elsif sel_gpio = '1' then
          if cpu_mem_addr(4) = '0' then
            -- legacy LED/button registers (0x00/0x04)
            if cpu_mem_wstrb /= "0000" and cpu_mem_addr(2) = '0' then
              leds_r <= cpu_mem_wdata(1 downto 0);
            end if;
            if cpu_mem_addr(2) = '1' then
              gpio_rdata_r <= (31 downto 1 => '0') & button;
            else
              gpio_rdata_r <= (31 downto 2 => '0') & leds_r;
            end if;
          else
            -- shell load-descriptor block (0x10..0x1C)
            if cpu_mem_wstrb /= "0000" then
              case cpu_mem_addr(3 downto 2) is
                when "00" =>
                  -- GO: refused while the serializer or the shell is busy
                  if ser_busy = '0' and rsv_i(9) = '0' then
                    ser_go <= '1';
                  end if;
                when "01"   => desc_mode_part <= cpu_mem_wdata(7 downto 0);
                when "10"   => desc_start     <= cpu_mem_wdata;
                when others => desc_len       <= cpu_mem_wdata;
              end case;
            end if;
            case cpu_mem_addr(3 downto 2) is
              when "00" =>
                gpio_rdata_r <= (31 downto 16 => '0')
                                & rsv_i(7 downto 0)          -- diag code
                                & "000000"
                                & rsv_i(8)                   -- err latched
                                & (ser_busy or rsv_i(9));    -- busy
              when "01"   => gpio_rdata_r <= (31 downto 8 => '0') & desc_mode_part;
              when "10"   => gpio_rdata_r <= desc_start;
              when others => gpio_rdata_r <= desc_len;
            end case;
          end if;
          mem_ready_r <= '1';
        elsif sel_vid = '1' then
          -- Video registers; reads reuse gpio_rdata_r (the fallback leg of
          -- the cpu_mem_rdata mux).
          if cpu_mem_wstrb /= "0000" then
            case cpu_mem_addr(3 downto 2) is
              when "01"   => bg_color_r     <= cpu_mem_wdata(7 downto 0);
              when "10"   => border_color_r <= cpu_mem_wdata(7 downto 0);
              when others => null;   -- VID_RASTER read-only; 0x0C reserved
            end case;
          end if;
          case cpu_mem_addr(3 downto 2) is
            when "00"   => gpio_rdata_r <= (31 downto 10 => '0') & raster_r;
            when "01"   => gpio_rdata_r <= (31 downto  8 => '0') & bg_color_r;
            when "10"   => gpio_rdata_r <= (31 downto  8 => '0') & border_color_r;
            when others => gpio_rdata_r <= (others => '0');  -- reserved
          end case;
          mem_ready_r <= '1';
        end if;
      end if;
    end if;
  end process p_bus;

  -- -----------------------------------------------------------------------
  -- Shell-descriptor serializer: on GO, clock the 10 descriptor items into
  -- the shell's desc_proxy over rsv_o. Item = idx+data driven together with
  -- the req toggle flip (the proxy's 2-FF sync guarantees the payload is
  -- stable by the time it samples — drp_proxy pattern). rsv layout:
  -- [15] req toggle, [14:11] item index, [7:0] data.
  -- -----------------------------------------------------------------------
  rsv_o <= ser_req_r & std_logic_vector(ser_idx_r) & "000" & ser_data_r;

  p_desc_ser : process (clk)
    variable item : std_logic_vector(7 downto 0);
  begin
    if rising_edge(clk) then
      if cpu_resetn = '0' then
        ser_busy  <= '0';
        ser_req_r <= '0';
        ser_idx_r <= (others => '0');
        ser_wait  <= '0';
      elsif ser_busy = '0' then
        if ser_go = '1' then
          ser_busy  <= '1';
          ser_idx_r <= (others => '0');
          ser_wait  <= '0';
        end if;
      elsif ser_wait = '0' then
        -- drive item ser_idx_r and flip the toggle
        case to_integer(ser_idx_r) is
          when 0      => item := desc_mode_part;
          when 1      => item := desc_start(31 downto 24);
          when 2      => item := desc_start(23 downto 16);
          when 3      => item := desc_start(15 downto 8);
          when 4      => item := desc_start(7 downto 0);
          when 5      => item := desc_len(31 downto 24);
          when 6      => item := desc_len(23 downto 16);
          when 7      => item := desc_len(15 downto 8);
          when 8      => item := desc_len(7 downto 0);
          when others => item := x"01";              -- GO
        end case;
        ser_data_r <= item;
        ser_req_r  <= not ser_req_r;
        ser_wait   <= '1';
      else
        -- wait for the shell's ack toggle to match
        if rsv_i(15) = ser_req_r then
          if ser_idx_r = 9 then
            ser_busy <= '0';
          else
            ser_idx_r <= ser_idx_r + 1;
          end if;
          ser_wait <= '0';
        end if;
      end if;
    end if;
  end process p_desc_ser;

  -- -----------------------------------------------------------------------
  -- Video register plumbing.  Colour outputs are plain held registers;
  -- raster_i is synchronized from the hdmi_clk domain (see the signal
  -- declarations for the stability-filter rationale).
  -- -----------------------------------------------------------------------
  bg_color_o     <= bg_color_r;
  border_color_o <= border_color_r;

  p_raster_sync : process (clk)
  begin
    if rising_edge(clk) then
      raster_meta <= raster_i;
      raster_sync <= raster_meta;
      raster_prev <= raster_sync;
      if raster_sync = raster_prev then
        raster_r <= raster_sync;
      end if;
    end if;
  end process p_raster_sync;

  -- -----------------------------------------------------------------------
  -- UART RX (8N1, oversampled at CLK_DIV = CLK_HZ / BAUD)
  -- When UART_BOOT=false Vivado trims this (rx_valid never drives anything).
  -- -----------------------------------------------------------------------
  p_uart_rx : process (clk)
  begin
    if rising_edge(clk) then
      rx_sync  <= rx_sync(0) & uart_rx_i;
      rx_valid <= '0';
      if resetn = '0' then
        rx_state <= RX_IDLE;
      else
        case rx_state is
          when RX_IDLE =>
            if rx_sync(1) = '0' then
              rx_clk_cnt <= CLK_DIV / 2 - 1;
              rx_state   <= RX_START;
            end if;

          when RX_START =>
            if rx_clk_cnt = 0 then
              if rx_sync(1) = '0' then
                rx_clk_cnt <= CLK_DIV - 1;
                rx_bit_cnt <= 0;
                rx_state   <= RX_DATA;
              else
                rx_state <= RX_IDLE;   -- glitch, abort
              end if;
            else
              rx_clk_cnt <= rx_clk_cnt - 1;
            end if;

          when RX_DATA =>
            if rx_clk_cnt = 0 then
              rx_shift   <= rx_sync(1) & rx_shift(7 downto 1);  -- LSB first
              rx_clk_cnt <= CLK_DIV - 1;
              if rx_bit_cnt = 7 then
                rx_state <= RX_STOP;
              else
                rx_bit_cnt <= rx_bit_cnt + 1;
              end if;
            else
              rx_clk_cnt <= rx_clk_cnt - 1;
            end if;

          when RX_STOP =>
            if rx_clk_cnt = 0 then
              rx_valid <= '1';
              rx_byte  <= rx_shift;
              rx_state <= RX_IDLE;
            else
              rx_clk_cnt <= rx_clk_cnt - 1;
            end if;
        end case;
      end if;
    end if;
  end process p_uart_rx;

  -- -----------------------------------------------------------------------
  -- Boot FSM
  -- When UART_BOOT=false the generic makes cpu_boot_resetn irrelevant and
  -- synthesis trims the entire FSM.
  -- -----------------------------------------------------------------------
  p_boot : process (clk)
  begin
    if rising_edge(clk) then
      boot_wr_en <= '0';
      if resetn = '0' then
        boot_state      <= S_MAGIC0;
        cpu_boot_resetn <= '0';
        in_escape       <= '0';
      elsif rx_valid = '1' then

        -- Escape decoder (active only in S_RECV):
        -- upload.py sends 0xAA → 0xAA 0x00 so that the shell's ICAP sync
        -- word 0xAA995566 never appears verbatim in the UART stream.
        -- When in_escape='1' the current byte is the dummy 0x00; discard it.
        if boot_state = S_RECV and in_escape = '1' then
          in_escape <= '0';
        else
          case boot_state is

            when S_MAGIC0 =>
              if rx_byte = x"BE" then boot_state <= S_MAGIC1; end if;

            when S_MAGIC1 =>
              if    rx_byte = x"EF" then boot_state <= S_MAGIC2;
              elsif rx_byte = x"BE" then null;
              else                       boot_state <= S_MAGIC0;
              end if;

            when S_MAGIC2 =>
              if    rx_byte = x"CA" then boot_state <= S_MAGIC3;
              else                       boot_state <= S_MAGIC0;
              end if;

            when S_MAGIC3 =>
              if    rx_byte = x"FE" then boot_state <= S_COUNT0;
              else                       boot_state <= S_MAGIC0;
              end if;

            when S_COUNT0 =>
              word_count(7 downto 0) <= unsigned(rx_byte);
              boot_state <= S_COUNT1;

            when S_COUNT1 =>
              word_count(13 downto 8) <= unsigned(rx_byte(5 downto 0));
              boot_addr    <= (others => '0');
              byte_in_word <= (others => '0');
              in_escape    <= '0';   -- clean slate for new payload
              boot_state   <= S_RECV;

            when S_RECV =>
              -- 0xAA is the real data byte; next byte from sender is a dummy.
              -- (If this is also the last byte of the last word the clean-exit
              -- assignment below overrides in_escape back to '0' — correct,
              -- because the dummy will arrive in S_RUNNING and be ignored.)
              if rx_byte = x"AA" then
                in_escape <= '1';
              end if;

              case byte_in_word is
                when "00"   => word_buf( 7 downto  0) <= rx_byte;
                when "01"   => word_buf(15 downto  8) <= rx_byte;
                when "10"   => word_buf(23 downto 16) <= rx_byte;
                when others =>
                  boot_wr_data <= rx_byte & word_buf;
                  boot_wr_addr <= boot_addr;
                  boot_wr_en   <= '1';
                  if boot_addr = word_count - 1 then
                    in_escape       <= '0';   -- override: no pending dummy on exit
                    cpu_boot_resetn <= '1';
                    boot_state      <= S_RUNNING;
                  else
                    boot_addr <= boot_addr + 1;
                  end if;
              end case;
              byte_in_word <= byte_in_word + 1;

            when S_RUNNING =>
              if rx_byte = x"BE" then
                cpu_boot_resetn <= '0';
                in_escape       <= '0';
                boot_state      <= S_MAGIC1;
              end if;

          end case;
        end if;
      end if;
    end if;
  end process p_boot;

  -- -----------------------------------------------------------------------
  -- SD SPI controller
  -- -----------------------------------------------------------------------
  i_sd : entity work.sd_spi_ctrl
    generic map (
      CLK_HZ => CLK_HZ
    )
    port map (
      clk       => clk,
      resetn    => resetn,
      sel       => sel_sd,
      bus_valid => cpu_mem_valid,
      bus_addr  => cpu_mem_addr(9 downto 2),
      bus_wdata => cpu_mem_wdata,
      bus_wstrb => cpu_mem_wstrb,
      bus_rdata => sd_bus_rdata,
      bus_ready => sd_bus_ready,
      sd_cs_n   => sd_cs_n_o,
      sd_clk    => sd_clk_o,
      sd_mosi   => sd_mosi_o,
      sd_miso   => sd_miso_i
    );

  -- -----------------------------------------------------------------------
  -- C64 keyboard controller (0x8000_0080)
  -- -----------------------------------------------------------------------
  i_kbd : entity work.kbd_ctrl
    generic map (
      CLK_HZ => CLK_HZ
    )
    port map (
      clk       => clk,
      resetn    => resetn,
      sel       => sel_kbd,
      bus_valid => cpu_mem_valid,
      bus_addr  => cpu_mem_addr(4 downto 2),
      bus_wdata => cpu_mem_wdata,
      bus_wstrb => cpu_mem_wstrb,
      bus_rdata => kbd_bus_rdata,
      bus_ready => kbd_bus_ready,
      matrix_col_i     => matrix_col_i,
      matrix_col_idx_o => matrix_col_idx_o
    );

  -- -----------------------------------------------------------------------
  -- QSPI flash controller (0x8004_0000), board flash family per generic
  -- -----------------------------------------------------------------------
  gen_qspi : if QSPI_FLASH_S generate
    i_qspi : entity work.qspi_flash_s25flxxxs
      port map (
        clk        => clk,
        resetn     => resetn,
        sel        => sel_qspi,
        bus_valid  => cpu_mem_valid,
        bus_addr   => cpu_mem_addr(9 downto 2),
        bus_wdata  => cpu_mem_wdata,
        bus_wstrb  => cpu_mem_wstrb,
        bus_rdata  => qspi_bus_rdata,
        bus_ready  => qspi_bus_ready,
        qspi_db    => qspi_db_o,
        qspi_db_in => qspi_db_i,
        qspi_db_oe => qspi_db_oe_o,
        qspi_csn   => qspi_csn_o,
        qspi_clock => qspi_clk_o
      );
  else generate
    i_qspi : entity work.qspi_flash
      port map (
        clk        => clk,
        resetn     => resetn,
        sel        => sel_qspi,
        bus_valid  => cpu_mem_valid,
        bus_addr   => cpu_mem_addr(9 downto 2),
        bus_wdata  => cpu_mem_wdata,
        bus_wstrb  => cpu_mem_wstrb,
        bus_rdata  => qspi_bus_rdata,
        bus_ready  => qspi_bus_ready,
        qspi_db    => qspi_db_o,
        qspi_db_in => qspi_db_i,
        qspi_db_oe => qspi_db_oe_o,
        qspi_csn   => qspi_csn_o,
        qspi_clock => qspi_clk_o
      );
  end generate;

end architecture rtl;
