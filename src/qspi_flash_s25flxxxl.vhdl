library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- QSPI flash controller (S25FLxxxL series) for the PicoRV32 SoC.
--
-- Supported chips (init hard-checks the JEDEC ID): S25FL128L (01 60 18,
-- 16 MB — the Wukong board's S25FL128LAGMFI010) and S25FL256L (01 60 19,
-- 32 MB).
--
-- Memory map (offsets from base address, bus_addr = cpu_mem_addr[9:2]):
--   addr[9]='0', addr[2]='0'  QSPI_CTRL  write: action byte [7:0]
--                                                 0x60=init  0x61=read  0x62=verify
--                                                 0x63=program  0x64=erase4K
--                                                 0x67=erase32K  0x68=erase64K
--                                         read:  bit 0=error  bit 1=busy
--                                                bit 2=uninit_err  bit 3=internal_err
--   addr[9]='0', addr[3:2]="01"  QSPI_ADDR  32-bit flash block address (r/w)
--   addr[9]='0', addr[3:2]="10"  QSPI_ID    read-only: [7:0] JEDEC manufacturer,
--                                           [15:8]/[23:16] device ID bytes,
--                                           [31:24] detected size in MB
--                                           (0 until init has run)
--   addr[9]='0', addr[3:2]="11"  QSPI_REGS  read-only debug: [7:0] SR1,
--                                           [15:8] SR2, [23:16] CR1, [31:24] CR3
--                                           (last values fetched by the FSM)
--   addr[9]='1'               sector buffer  128 × 32-bit words (512 bytes)
--                              CPU: full r/w with byte-enables; FSM: byte writes
--
-- Bus protocol: 1-cycle registered latency (same as sd_spi_ctrl / GPIO).
-- Strobing a new action while busy is silently ignored.

entity qspi_flash is
  generic (
    -- FSM tick prescaler (SCK = clk / (2 * G_TICK_DIV)).  The flash clock
    -- reaches the chip through STARTUPE2.USRCCLKO (up to ~7.5 ns extra delay)
    -- and the flash needs ~8 ns clock-to-out, so read data arrives 15-20 ns
    -- after the FSM drives the falling edge.  At 100 MHz sys_clk the undivided
    -- FSM sampled only 10 ns after — every read returned stale bus.  Div 4
    -- gives a 40 ns sampling margin (12.5 MHz SCK).
    G_TICK_DIV : positive := 4
  );
  port (
    clk       : in  std_logic;
    resetn    : in  std_logic;
    -- MMIO bus
    sel       : in  std_logic;
    bus_valid : in  std_logic;
    bus_addr  : in  std_logic_vector(9 downto 2);
    bus_wdata : in  std_logic_vector(31 downto 0);
    bus_wstrb : in  std_logic_vector( 3 downto 0);
    bus_rdata : out std_logic_vector(31 downto 0);
    bus_ready : out std_logic;
    -- Physical QSPI pins
    qspi_db    : out std_logic_vector(3 downto 0);
    qspi_db_in : in  std_logic_vector(3 downto 0);
    qspi_db_oe : out std_logic;
    qspi_csn   : out std_logic;
    qspi_clock : out std_logic
  );
end entity qspi_flash;

architecture behavioural of qspi_flash is

  type dev_state_t is (
    UNINITIALIZED,
    IDLE,
    FLASH_READ,
    FLASH_VERIFY,
    FLASH_PROGRAM,
    FLASH_PROGRAM_STEP_0,
    FLASH_PROGRAM_STEP_1,
    FLASH_PROGRAM_STEP_2,
    FLASH_PROGRAM_STEP_3,
    FLASH_PROGRAM_STEP_4,
    FLASH_ERASE,
    FLASH_ERASE_STEP_0,
    FLASH_ERASE_STEP_1,
    FLASH_RESET,
    FLASH_RESET_STEP_0,
    FLASH_RESET_STEP_1,
    FLASH_RESET_STEP_2,
    DELAY,
    READ_STATUS,
    READ_STATUS_STEP_0,
    READ_STATUS_REGISTER_1,
    STATUS_REGISTER_1_READ,
    READ_STATUS_REGISTER_2,
    STATUS_REGISTER_2_READ,
    READ_CONFIGURATION_REGISTER_1,
    CONFIGURATION_REGISTER_1_READ,
    READ_CONFIGURATION_REGISTER_2,
    CONFIGURATION_REGISTER_2_READ,
    READ_CONFIGURATION_REGISTER_3,
    CONFIGURATION_REGISTER_3_READ,
    ENABLE_QUAD_MODE,
    ENABLE_QUAD_MODE_STEP_0,
    ENABLE_QUAD_MODE_STEP_1,
    ENABLE_QUAD_MODE_STEP_2,
    WRITE_ENABLE,
    CLEAR_STATUS,
    CLEAR_STATUS_STEP_0,
    CLEAR_STATUS_STEP_1,
    CLEAR_STATUS_STEP_2,
    AWAIT_STATUS,
    AWAIT_STATUS_STEP_0,
    INITIALIZE,
    INITIALIZE_STEP_0,
    INITIALIZE_STEP_1,
    INITIALIZE_STEP_2,
    INITIALIZE_STEP_3,
    INITIALIZE_STEP_4,
    READ_ID,
    ID_READ,
    TRANSACTION,
    TRANSACTION_WRITE,
    TRANSACTION_READ,
    TRANSACTION_READ_QUAD,
    TRANSACTION_WRITE_QUAD,
    TRANSACTION_COMPLETE,
    IDLE_CLOCKS,
    IDLE_CLOCKS_STEP_0,
    WRITE_BYTE_X1_STEP_0,
    WRITE_BYTE_X1_STEP_1,
    READ_BYTE_X1_STEP_0,
    READ_BYTE_X1_STEP_1,
    WRITE_BYTE_X4_STEP_0,
    WRITE_BYTE_X4_STEP_1,
    WRITE_BYTE_X4_STEP_2,
    WRITE_BYTE_X4_STEP_3,
    READ_BYTE_X4_STEP_0,
    READ_BYTE_X4_STEP_1,
    READ_BYTE_X4_STEP_2,
    READ_BYTE_X4_STEP_3,
    INTERNAL_ERROR,
    ERROR_IDLE,
    ERROR_UNINITIALIZED,
    ERROR_INTERNAL_ERROR
  );

  signal dev_state : dev_state_t := UNINITIALIZED;

  type qspi_buffer_t is array(0 to 4) of unsigned(7 downto 0);

  signal qspi_rx_buffer : qspi_buffer_t;
  signal qspi_tx_buffer : qspi_buffer_t;

  type transaction_type_t is (
    TRANSACTION_X1,
    TRANSACTION_READ_X4,
    TRANSACTION_WRITE_X4
  );

  signal transaction_type : transaction_type_t := TRANSACTION_X1;

  signal post_read_status_state      : dev_state_t;
  signal post_clear_status_state     : dev_state_t;
  signal post_await_status_state     : dev_state_t;
  signal post_enable_quad_mode_state : dev_state_t;
  signal post_write_enable_state     : dev_state_t;
  signal post_read_id_state          : dev_state_t;
  signal post_read_sr1_state         : dev_state_t;
  signal post_read_sr2_state         : dev_state_t;
  signal post_read_cr1_state         : dev_state_t;
  signal post_read_cr2_state         : dev_state_t;
  signal post_read_cr3_state         : dev_state_t;
  signal post_transaction_state      : dev_state_t;
  signal post_idle_clocks_state      : dev_state_t;
  signal post_delay_state            : dev_state_t;

  signal read_x1_num_bytes  : integer range 0 to 5;
  signal read_x4_num_bytes  : integer range 0 to 512;
  signal write_x1_num_bytes : integer range 0 to 5;
  signal write_x4_num_bytes : integer range 0 to 512;

  signal qspi_byte_counter     : integer range 0 to 512;
  signal qspi_bit_counter      : integer range 0 to 7;
  signal qspi_idle_clock_count : integer range 0 to 255;
  signal qspi_nibble           : unsigned(3 downto 0);

  signal delay_counter : integer range 0 to 4095;

  signal qspi_csn_int   : std_logic := '1';
  signal qspi_clock_int : std_logic := '1';
  signal qspi_db_oe_int : std_logic := '0';

  signal sr1 : unsigned(7 downto 0) := (others => '0');
  signal sr2 : unsigned(7 downto 0) := (others => '0');
  signal cr1 : unsigned(7 downto 0) := (others => '0');
  signal cr2 : unsigned(7 downto 0) := (others => '0');
  signal cr3 : unsigned(7 downto 0) := (others => '0');

  type flash_id_t is array(0 to 2) of unsigned(7 downto 0);
  signal flash_id             : flash_id_t := (others => (others => '0'));
  signal flash_size           : integer range 0 to 255 := 0;
  signal flash_latency_cycles : integer range 0 to 15;

  signal flash_erase_block_size : unsigned(7 downto 0);
  signal flash_erase_command    : unsigned(7 downto 0);

  signal block_address     : unsigned(31 downto 0);
  signal block_address_int : unsigned(31 downto 0);

  signal dev_write       : std_logic := '0';
  signal dev_waddr       : integer range 0 to 511;
  signal dev_raddr       : integer range 0 to 511;
  signal dev_rdata       : unsigned(7 downto 0);
  signal dev_wdata       : unsigned(7 downto 0);
  signal dev_read_to_mem : std_logic;
  signal qspi_read_addr  : integer range 0 to 512;
  signal dev_error       : std_logic;
  signal dev_busy        : std_logic;

  -- Internal replacements for the removed external action/address interface
  signal action_strobe  : std_logic := '0';
  signal action_byte    : unsigned(7 downto 0) := (others => '0');
  signal spi_address_in : unsigned(31 downto 0) := (others => '0');

  -- FSM tick prescaler; action strobes from the full-rate bus are latched in
  -- action_pending/action_latched so a 1-cycle pulse is never missed.
  signal tick_count     : integer range 0 to G_TICK_DIV - 1 := 0;
  signal action_pending : std_logic := '0';
  signal action_latched : unsigned(7 downto 0) := (others => '0');

  -- 512-byte sector buffer (CPU reads as 128 × 32-bit words; FSM writes bytes)
  type sector_buf_t is array(0 to 511) of unsigned(7 downto 0);
  signal sector_buf : sector_buf_t := (others => (others => '0'));
  attribute ram_style        : string;
  attribute ram_style of sector_buf : signal is "distributed";

  -- Bus interface registers
  signal bus_ready_r : std_logic := '0';
  signal bus_rdata_r : std_logic_vector(31 downto 0) := (others => '0');

begin

  dev_busy   <= '0' when dev_state = IDLE or dev_state = UNINITIALIZED or dev_state = INTERNAL_ERROR else '1';
  bus_ready  <= bus_ready_r;
  bus_rdata  <= bus_rdata_r;
  qspi_csn   <= qspi_csn_int;
  qspi_clock <= qspi_clock_int;
  qspi_db_oe <= qspi_db_oe_int;

  -- =========================================================================
  -- Sector buffer: single write authority to avoid multiple-driver conflicts.
  --
  -- FSM writes one byte at a time via dev_write/dev_waddr/dev_wdata.
  -- CPU writes are detected by snooping the bus signals with the same accept
  -- condition used in p_bus (sel='1', bus_valid='1', bus_ready_r='0').
  -- Both happen at the same clock edge as the corresponding bus_ready_r pulse,
  -- so a CPU read on the immediately following cycle sees the updated value.
  -- FSM writes take priority (FSM never runs concurrently with a CPU bus cycle
  -- in normal operation, but priority is defined here for completeness).
  -- =========================================================================
  p_buf : process(clk)
    variable word_idx : natural range 0 to 127;
  begin
    if rising_edge(clk) then
      -- Registered read replicates the 1-cycle latency of the original external RAM.
      dev_rdata <= sector_buf(dev_raddr);
      if dev_write = '1' then
        sector_buf(dev_waddr) <= dev_wdata;
      elsif sel = '1' and bus_valid = '1' and bus_ready_r = '0'
            and bus_addr(9) = '1' and bus_wstrb /= "0000" then
        word_idx := to_integer(unsigned(bus_addr(8 downto 2)));
        if bus_wstrb(0) = '1' then sector_buf(word_idx * 4    ) <= unsigned(bus_wdata( 7 downto  0)); end if;
        if bus_wstrb(1) = '1' then sector_buf(word_idx * 4 + 1) <= unsigned(bus_wdata(15 downto  8)); end if;
        if bus_wstrb(2) = '1' then sector_buf(word_idx * 4 + 2) <= unsigned(bus_wdata(23 downto 16)); end if;
        if bus_wstrb(3) = '1' then sector_buf(word_idx * 4 + 3) <= unsigned(bus_wdata(31 downto 24)); end if;
      end if;
    end if;
  end process p_buf;

  -- =========================================================================
  -- Bus interface
  --
  -- Address decode (bus_addr = cpu_mem_addr[9:2]):
  --   addr[9]='1'              → sector buffer  (word index = addr[8:2])
  --   addr[9]='0', addr[2]='0' → QSPI_CTRL      (write: action byte; read: status)
  --   addr[9]='0', addr[2]='1' → QSPI_ADDR      (32-bit flash block address)
  --
  -- 1-cycle registered response.
  -- =========================================================================
  p_bus : process(clk)
    variable word_idx : natural range 0 to 127;
  begin
    if rising_edge(clk) then
      bus_ready_r   <= '0';
      action_strobe <= '0';

      if resetn = '0' then
        spi_address_in <= (others => '0');
      elsif sel = '1' and bus_valid = '1' and bus_ready_r = '0' then
        bus_ready_r <= '1';

        if bus_addr(9) = '1' then
          -- Sector buffer: read path (writes handled in p_buf)
          word_idx    := to_integer(unsigned(bus_addr(8 downto 2)));
          bus_rdata_r <= std_logic_vector(sector_buf(word_idx * 4 + 3)) &
                         std_logic_vector(sector_buf(word_idx * 4 + 2)) &
                         std_logic_vector(sector_buf(word_idx * 4 + 1)) &
                         std_logic_vector(sector_buf(word_idx * 4));

        else
          case bus_addr(3 downto 2) is

            when "00" =>
              -- QSPI_CTRL
              if bus_wstrb /= "0000" then
                action_byte   <= unsigned(bus_wdata(7 downto 0));
                action_strobe <= '1';
              end if;
              bus_rdata_r <= (others => '0');
              bus_rdata_r(0) <= dev_error;
              bus_rdata_r(1) <= dev_busy;
              if dev_state = UNINITIALIZED   then bus_rdata_r(2) <= '1'; end if;
              if dev_state = INTERNAL_ERROR  then bus_rdata_r(3) <= '1'; end if;

            when "01" =>
              -- QSPI_ADDR
              if bus_wstrb /= "0000" then
                spi_address_in <= unsigned(bus_wdata);
              end if;
              bus_rdata_r <= std_logic_vector(spi_address_in);

            when "10" =>
              -- QSPI_ID: raw JEDEC ID + detected size, readable even when
              -- init rejected the chip (that is its whole point)
              bus_rdata_r <= std_logic_vector(to_unsigned(flash_size, 8)) &
                             std_logic_vector(flash_id(2)) &
                             std_logic_vector(flash_id(1)) &
                             std_logic_vector(flash_id(0));

            when others =>
              -- QSPI_REGS: last SR/CR values the FSM fetched
              bus_rdata_r <= std_logic_vector(cr3) &
                             std_logic_vector(cr1) &
                             std_logic_vector(sr2) &
                             std_logic_vector(sr1);

          end case;
        end if;
      end if;
    end if;
  end process p_bus;

  -- =========================================================================
  -- Flash FSM
  -- =========================================================================
  process (clk) is
  begin

    if rising_edge(clk) then

      if resetn = '0' then
        dev_state <= FLASH_RESET;
        block_address <= (others => '0');
        dev_error <= '0';
        dev_write <= '0';
        dev_read_to_mem <= '0';
        flash_erase_block_size <= x"10";
        qspi_csn_int   <= '1';
        qspi_clock_int <= '1';
        qspi_db_oe_int <= '0';
        tick_count     <= 0;
        action_pending <= '0';
      elsif tick_count /= G_TICK_DIV - 1 then
        tick_count <= tick_count + 1;
        if action_strobe = '1' then
          action_pending <= '1';
          action_latched <= action_byte;
        end if;
      else
        tick_count <= 0;
        dev_write <= '0';

        if action_pending = '1' and dev_busy = '0' then
          if dev_state = UNINITIALIZED then
            if action_latched = x"60" then
              dev_error <= '0';
              dev_state <= FLASH_RESET;
            else
              dev_state <= ERROR_UNINITIALIZED;
            end if;
          elsif dev_state = IDLE then
            dev_error <= '0';
            case action_latched is
              when x"60" =>
                dev_state <= FLASH_RESET;
              when x"61" =>
                block_address <= spi_address_in;
                dev_state     <= FLASH_READ;
              when x"62" =>
                block_address <= spi_address_in;
                dev_state     <= FLASH_VERIFY;
              when x"63" =>
                block_address <= spi_address_in;
                dev_state     <= FLASH_PROGRAM;
              when x"64" =>
                block_address          <= spi_address_in;
                flash_erase_block_size <= x"01";
                dev_state              <= FLASH_ERASE;
              when x"67" =>
                block_address          <= spi_address_in;
                flash_erase_block_size <= x"08";
                dev_state              <= FLASH_ERASE;
              when x"68" =>
                block_address          <= spi_address_in;
                flash_erase_block_size <= x"10";
                dev_state              <= FLASH_ERASE;
              when others =>
                dev_state <= ERROR_IDLE;
            end case;
          end if;
        end if;

        -- Pending action consumed (or dropped while busy, matching the old
        -- strobe semantics); a strobe landing on this same edge re-latches.
        action_pending <= '0';
        if action_strobe = '1' then
          action_pending <= '1';
          action_latched <= action_byte;
        end if;

        case dev_state is

          when UNINITIALIZED =>
            null;

          when IDLE =>
            null;

          when FLASH_READ | FLASH_VERIFY =>

            if dev_state = FLASH_READ then
              dev_read_to_mem <= '1';
            else
              dev_read_to_mem <= '0';
            end if;

            read_x4_num_bytes <= 512;

            qspi_tx_buffer(0) <= x"6c";
            qspi_tx_buffer(1) <= block_address(31 downto 24);
            qspi_tx_buffer(2) <= block_address(23 downto 16);
            qspi_tx_buffer(3) <= block_address(15 downto 8);
            qspi_tx_buffer(4) <= block_address(7 downto 0);
            write_x1_num_bytes <= 5;
            transaction_type <= TRANSACTION_READ_X4;
            post_transaction_state <= IDLE;
            dev_state <= TRANSACTION;

          when FLASH_PROGRAM =>

            post_write_enable_state <= FLASH_PROGRAM_STEP_0;
            post_clear_status_state <= WRITE_ENABLE;
            dev_state <= CLEAR_STATUS;

          when FLASH_PROGRAM_STEP_0 =>

            write_x4_num_bytes <= 256;
            block_address_int <= block_address + x"100";

            qspi_tx_buffer(0) <= x"34";
            qspi_tx_buffer(1) <= block_address(31 downto 24);
            qspi_tx_buffer(2) <= block_address(23 downto 16);
            qspi_tx_buffer(3) <= block_address(15 downto 8);
            qspi_tx_buffer(4) <= block_address(7 downto 0);
            write_x1_num_bytes <= 5;
            qspi_read_addr <= 0;
            transaction_type <= TRANSACTION_WRITE_X4;
            post_transaction_state <= FLASH_PROGRAM_STEP_1;
            dev_state <= TRANSACTION;

          when FLASH_PROGRAM_STEP_1 =>

            post_await_status_state <= FLASH_PROGRAM_STEP_2;
            dev_state <= AWAIT_STATUS;

          when FLASH_PROGRAM_STEP_2 =>

            post_write_enable_state <= FLASH_PROGRAM_STEP_3;
            post_clear_status_state <= WRITE_ENABLE;
            dev_state <= CLEAR_STATUS;

          when FLASH_PROGRAM_STEP_3 =>

            write_x4_num_bytes <= 256;

            qspi_tx_buffer(0) <= x"34";
            qspi_tx_buffer(1) <= block_address_int(31 downto 24);
            qspi_tx_buffer(2) <= block_address_int(23 downto 16);
            qspi_tx_buffer(3) <= block_address_int(15 downto 8);
            qspi_tx_buffer(4) <= block_address_int(7 downto 0);
            write_x1_num_bytes <= 5;
            qspi_read_addr <= 256;
            transaction_type <= TRANSACTION_WRITE_X4;
            post_transaction_state <= FLASH_PROGRAM_STEP_4;
            dev_state <= TRANSACTION;

          when FLASH_PROGRAM_STEP_4 =>

            post_await_status_state <= IDLE;
            dev_state <= AWAIT_STATUS;

          when FLASH_ERASE =>

            post_write_enable_state <= FLASH_ERASE_STEP_0;
            post_clear_status_state <= WRITE_ENABLE;
            dev_state <= CLEAR_STATUS;

            if flash_erase_block_size(4) = '1' then
                flash_erase_command <= x"dc";
            elsif flash_erase_block_size(3) = '1' then
                flash_erase_command <= x"53";
            elsif flash_erase_block_size(0) = '1' then
                flash_erase_command <= x"21";
            else
                dev_state <= ERROR_IDLE;
            end if;

          when FLASH_ERASE_STEP_0 =>

            qspi_tx_buffer(0) <= flash_erase_command;
            qspi_tx_buffer(1) <= block_address(31 downto 24);
            qspi_tx_buffer(2) <= block_address(23 downto 16);
            qspi_tx_buffer(3) <= block_address(15 downto 8);
            qspi_tx_buffer(4) <= block_address(7 downto 0);
            write_x1_num_bytes <= 5;
            read_x1_num_bytes <= 0;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= FLASH_ERASE_STEP_1;
            dev_state <= TRANSACTION;

          when FLASH_ERASE_STEP_1 =>

            post_await_status_state <= IDLE;
            dev_state <= AWAIT_STATUS;

          when FLASH_RESET =>

            qspi_idle_clock_count <= 255;
            post_idle_clocks_state <= FLASH_RESET_STEP_0;
            dev_state <= IDLE_CLOCKS;

          when FLASH_RESET_STEP_0 =>

            qspi_tx_buffer(0) <= x"66";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 0;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= FLASH_RESET_STEP_1;
            dev_state <= TRANSACTION;

          when FLASH_RESET_STEP_1 =>

            qspi_tx_buffer(0) <= x"99";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 0;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= FLASH_RESET_STEP_2;
            dev_state <= TRANSACTION;

          when FLASH_RESET_STEP_2 =>

            delay_counter <= 4095;
            post_delay_state <= INITIALIZE;
            dev_state <= DELAY;

          when DELAY =>

            if delay_counter = 0 then
              dev_state <= post_delay_state;
            else
              delay_counter <= delay_counter - 1;
            end if;

          when INITIALIZE =>

            post_read_id_state <= INITIALIZE_STEP_0;
            dev_state <= READ_ID;

          when INITIALIZE_STEP_0 =>

            post_read_cr1_state <= INITIALIZE_STEP_1;
            dev_state <= READ_CONFIGURATION_REGISTER_1;

          when INITIALIZE_STEP_1 =>

            post_read_cr3_state <= INITIALIZE_STEP_2;
            dev_state <= READ_CONFIGURATION_REGISTER_3;

          when INITIALIZE_STEP_2 =>

            if flash_id(0) /= x"01" or flash_id(1) /= x"60" then
              dev_state <= ERROR_UNINITIALIZED;
            elsif flash_id(2) /= x"18" and flash_id(2) /= x"19" then
              dev_state <= ERROR_UNINITIALIZED;
            else
              if flash_id(2) = x"18" then
                flash_size <= 16;
              else
                flash_size <= 32;
              end if;

              flash_latency_cycles <= to_integer(cr3(3 downto 0));

              if cr1(1) = '0' then
                post_enable_quad_mode_state <= INITIALIZE_STEP_3;
                dev_state <= ENABLE_QUAD_MODE;
              else
                dev_state <= IDLE;
              end if;
            end if;

          when INITIALIZE_STEP_3 =>

            post_read_cr1_state <= INITIALIZE_STEP_4;
            dev_state <= READ_CONFIGURATION_REGISTER_1;

          when INITIALIZE_STEP_4 =>

            if cr1(1) = '0' then
              dev_state <= ERROR_UNINITIALIZED;
            else
              dev_state <= IDLE;
            end if;

          when READ_ID =>

            qspi_tx_buffer(0) <= x"9f";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 3;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= ID_READ;
            dev_state <= TRANSACTION;

          when ID_READ =>

            flash_id(0) <= qspi_rx_buffer(0);
            flash_id(1) <= qspi_rx_buffer(1);
            flash_id(2) <= qspi_rx_buffer(2);
            dev_state <= post_read_id_state;

          when ENABLE_QUAD_MODE =>

            post_read_sr1_state <= ENABLE_QUAD_MODE_STEP_0;
            dev_state <= READ_STATUS_REGISTER_1;

          when ENABLE_QUAD_MODE_STEP_0 =>

            post_read_cr1_state <= ENABLE_QUAD_MODE_STEP_1;
            dev_state <= READ_CONFIGURATION_REGISTER_1;

          when ENABLE_QUAD_MODE_STEP_1 =>

            -- WREN (06h), not 50h: the WRR must program CR1NV, since the
            -- SPIx4 bitstream needs QE=1 at cold boot; volatile-only QE is
            -- lost on power-off and bricks master-SPI configuration.
            post_write_enable_state <= ENABLE_QUAD_MODE_STEP_2;
            dev_state <= WRITE_ENABLE;

          when ENABLE_QUAD_MODE_STEP_2 =>

            qspi_tx_buffer(0) <= x"01";
            qspi_tx_buffer(1) <= sr1;
            qspi_tx_buffer(2) <= cr1(7 downto 2) & "1" & cr1(0);
            write_x1_num_bytes <= 3;
            read_x1_num_bytes <= 0;
            transaction_type <= TRANSACTION_X1;
            post_await_status_state <= post_enable_quad_mode_state;
            post_transaction_state <= AWAIT_STATUS;
            dev_state <= TRANSACTION;

          when WRITE_ENABLE =>

            qspi_tx_buffer(0) <= x"06";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 0;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= post_write_enable_state;
            dev_state <= TRANSACTION;

          when READ_STATUS_REGISTER_1 =>

            qspi_tx_buffer(0) <= x"05";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 1;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= STATUS_REGISTER_1_READ;
            dev_state <= TRANSACTION;

          when STATUS_REGISTER_1_READ =>

            sr1 <= qspi_rx_buffer(0);
            dev_state <= post_read_sr1_state;

          when READ_STATUS_REGISTER_2 =>

            qspi_tx_buffer(0) <= x"07";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 1;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= STATUS_REGISTER_2_READ;
            dev_state <= TRANSACTION;

          when STATUS_REGISTER_2_READ =>

            sr2 <= qspi_rx_buffer(0);
            dev_state <= post_read_sr2_state;

          when READ_CONFIGURATION_REGISTER_1 =>

            qspi_tx_buffer(0) <= x"35";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 1;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= CONFIGURATION_REGISTER_1_READ;
            dev_state <= TRANSACTION;

          when CONFIGURATION_REGISTER_1_READ =>

            cr1 <= qspi_rx_buffer(0);
            dev_state <= post_read_cr1_state;

          when READ_CONFIGURATION_REGISTER_2 =>

            qspi_tx_buffer(0) <= x"15";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 1;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= CONFIGURATION_REGISTER_2_READ;
            dev_state <= TRANSACTION;

          when CONFIGURATION_REGISTER_2_READ =>

            cr2 <= qspi_rx_buffer(0);
            dev_state <= post_read_cr2_state;

          when READ_CONFIGURATION_REGISTER_3 =>

            qspi_tx_buffer(0) <= x"33";
            write_x1_num_bytes <= 1;
            read_x1_num_bytes <= 1;
            transaction_type <= TRANSACTION_X1;
            post_transaction_state <= CONFIGURATION_REGISTER_3_READ;
            dev_state <= TRANSACTION;

          when CONFIGURATION_REGISTER_3_READ =>

            cr3 <= qspi_rx_buffer(0);
            dev_state <= post_read_cr3_state;

          when READ_STATUS =>

            post_read_sr1_state <= READ_STATUS_STEP_0;
            dev_state <= READ_STATUS_REGISTER_1;

          when READ_STATUS_STEP_0 =>

            post_read_sr2_state <= post_read_status_state;
            dev_state <= READ_STATUS_REGISTER_2;

          when CLEAR_STATUS =>

            post_read_status_state <= CLEAR_STATUS_STEP_0;
            dev_state <= READ_STATUS;

          when CLEAR_STATUS_STEP_0 =>

            if sr1(0) = '1' or sr2(5) = '1' or sr2(6) = '1' then
              qspi_tx_buffer(0) <= x"30";
              write_x1_num_bytes <= 1;
              read_x1_num_bytes <= 0;
              transaction_type <= TRANSACTION_X1;
              post_transaction_state <= CLEAR_STATUS;
              dev_state <= TRANSACTION;
            else
              dev_state <= CLEAR_STATUS_STEP_1;
            end if;

          when CLEAR_STATUS_STEP_1 =>

            post_read_status_state <= CLEAR_STATUS_STEP_2;
            dev_state <= READ_STATUS;

          when CLEAR_STATUS_STEP_2 =>

            if sr1(1) = '1' then
              qspi_tx_buffer(0) <= x"04";
              write_x1_num_bytes <= 1;
              read_x1_num_bytes <= 0;
              transaction_type <= TRANSACTION_X1;
              post_transaction_state <= CLEAR_STATUS_STEP_1;
              dev_state <= TRANSACTION;
            else
              dev_state <= post_clear_status_state;
            end if;

          when AWAIT_STATUS =>

            post_read_status_state <= AWAIT_STATUS_STEP_0;
            dev_state <= READ_STATUS;

          when AWAIT_STATUS_STEP_0 =>

            if sr1(0) = '1' or sr1(1) = '1' then
              if sr2(5) = '1' or sr2(6) = '1' then
                post_clear_status_state <= ERROR_IDLE;
                dev_state <= CLEAR_STATUS;
              else
                dev_state <= AWAIT_STATUS;
              end if;
            else
              dev_state <= post_await_status_state;
            end if;

          when TRANSACTION =>

            qspi_csn_int   <= '0';
            qspi_clock_int <= '1';
            qspi_db_oe_int <= '0';

            qspi_byte_counter <= 0;
            dev_state <= TRANSACTION_WRITE;

          when TRANSACTION_WRITE =>

            qspi_db_oe_int <= '1';

            if qspi_byte_counter = write_x1_num_bytes then

              qspi_byte_counter <= 0;

              if transaction_type = TRANSACTION_X1 then
                qspi_db_oe_int <= '0';
                dev_state <= TRANSACTION_READ;

              elsif transaction_type = TRANSACTION_READ_X4 then
                qspi_db_oe_int <= '0';
                qspi_idle_clock_count <= flash_latency_cycles;
                post_idle_clocks_state <= TRANSACTION_READ_QUAD;
                dev_state <= IDLE_CLOCKS;

              elsif transaction_type = TRANSACTION_WRITE_X4 then
                dev_raddr <= qspi_read_addr;
                dev_state <= TRANSACTION_WRITE_QUAD;
              else
                dev_state <= ERROR_INTERNAL_ERROR;
              end if;
            else
              qspi_bit_counter <= 7;
              dev_state <= WRITE_BYTE_X1_STEP_0;
            end if;

          when TRANSACTION_READ =>

            if qspi_byte_counter = read_x1_num_bytes then
              dev_state <= TRANSACTION_COMPLETE;
            else
              qspi_bit_counter <= 7;
              dev_state <= READ_BYTE_X1_STEP_0;
            end if;

          when TRANSACTION_READ_QUAD =>

            if qspi_byte_counter = read_x4_num_bytes then
              dev_state <= TRANSACTION_COMPLETE;
            else
              dev_state <= READ_BYTE_X4_STEP_0;
            end if;

          when TRANSACTION_WRITE_QUAD =>

            if qspi_byte_counter = write_x4_num_bytes then
              dev_state <= TRANSACTION_COMPLETE;
            else
              dev_state <= WRITE_BYTE_X4_STEP_0;
            end if;

          when TRANSACTION_COMPLETE =>

            qspi_csn_int   <= '1';
            qspi_clock_int <= '1';
            qspi_db_oe_int <= '0';

            dev_state <= post_transaction_state;

          when IDLE_CLOCKS =>

            if qspi_idle_clock_count = 0 then
              dev_state <= post_idle_clocks_state;
            else
              qspi_clock_int <= '0';
              dev_state <= IDLE_CLOCKS_STEP_0;
            end if;

          when IDLE_CLOCKS_STEP_0 =>

            qspi_clock_int <= '1';
            qspi_idle_clock_count <= qspi_idle_clock_count - 1;
            dev_state <= IDLE_CLOCKS;

          when WRITE_BYTE_X1_STEP_0 =>

            qspi_clock_int <= '0';
            qspi_db <= "111" & std_logic(qspi_tx_buffer(qspi_byte_counter)(qspi_bit_counter));
            dev_state <= WRITE_BYTE_X1_STEP_1;

          when WRITE_BYTE_X1_STEP_1 =>

            qspi_clock_int <= '1';
            if qspi_bit_counter = 0 then
              qspi_byte_counter <= qspi_byte_counter + 1;
              dev_state <= TRANSACTION_WRITE;
            else
              qspi_bit_counter <= qspi_bit_counter - 1;
              dev_state <= WRITE_BYTE_X1_STEP_0;
            end if;

          when READ_BYTE_X1_STEP_0 =>

            qspi_clock_int <= '0';
            dev_state <= READ_BYTE_X1_STEP_1;

          when READ_BYTE_X1_STEP_1 =>

            qspi_rx_buffer(qspi_byte_counter)(qspi_bit_counter) <= qspi_db_in(1);
            qspi_clock_int <= '1';

            if qspi_bit_counter = 0 then
              qspi_byte_counter <= qspi_byte_counter + 1;
              dev_state <= TRANSACTION_READ;
            else
              qspi_bit_counter <= qspi_bit_counter - 1;
              dev_state <= READ_BYTE_X1_STEP_0;
            end if;

          when WRITE_BYTE_X4_STEP_0 =>

            qspi_clock_int <= '0';
            qspi_db  <= std_logic_vector(dev_rdata(7 downto 4));
            dev_state   <= WRITE_BYTE_X4_STEP_1;

          when WRITE_BYTE_X4_STEP_1 =>

            qspi_clock_int <= '1';
            dev_state <= WRITE_BYTE_X4_STEP_2;

          when WRITE_BYTE_X4_STEP_2 =>

            qspi_clock_int <= '0';
            qspi_db  <= std_logic_vector(dev_rdata(3 downto 0));
            dev_state <= WRITE_BYTE_X4_STEP_3;

          when WRITE_BYTE_X4_STEP_3 =>

            qspi_clock_int <= '1';
            qspi_byte_counter <= qspi_byte_counter + 1;
            qspi_read_addr <= qspi_read_addr + 1;
            dev_raddr <= qspi_read_addr + 1;
            dev_state <= TRANSACTION_WRITE_QUAD;

          when READ_BYTE_X4_STEP_0 =>

            dev_state <= READ_BYTE_X4_STEP_1;
            qspi_clock_int <= '0';

            dev_raddr <= qspi_byte_counter;

          when READ_BYTE_X4_STEP_1 =>

            dev_state <= READ_BYTE_X4_STEP_2;
            qspi_nibble <= unsigned(qspi_db_in);
            qspi_clock_int <= '1';

            -- NOTE: dev_rdata is NOT valid here yet. The registered read in p_buf
            -- has a 1-cycle latency: dev_raddr was set in STEP_0 (edge T), so
            -- dev_rdata updates at edge T+1 (this step). Stable from STEP_2 onwards;
            -- the verify comparison is therefore deferred to STEP_3.

          when READ_BYTE_X4_STEP_2 =>

            dev_state <= READ_BYTE_X4_STEP_3;
            qspi_clock_int <= '0';

          when READ_BYTE_X4_STEP_3 =>

            if dev_read_to_mem = '1' then
              dev_waddr <= qspi_byte_counter;
              dev_wdata(7 downto 4) <= qspi_nibble;
              dev_wdata(3 downto 0) <= unsigned(qspi_db_in);
              dev_write <= '1';
            end if;

            if dev_read_to_mem = '0' then
              if dev_rdata(7 downto 4) /= qspi_nibble or
                 dev_rdata(3 downto 0) /= unsigned(qspi_db_in) then
                post_transaction_state <= ERROR_IDLE;
              end if;
            end if;

            qspi_clock_int <= '1';
            qspi_byte_counter <= qspi_byte_counter + 1;
            dev_state <= TRANSACTION_READ_QUAD;

          when INTERNAL_ERROR =>
            null;

          when ERROR_IDLE =>
            dev_error <= '1';
            dev_state <= IDLE;

          when ERROR_UNINITIALIZED =>
            dev_error <= '1';
            dev_state <= UNINITIALIZED;

          when ERROR_INTERNAL_ERROR =>
            dev_error <= '1';
            dev_state <= INTERNAL_ERROR;

          when others =>
            dev_state <= ERROR_INTERNAL_ERROR;

        end case;
      end if;
    end if;
  end process;

end behavioural;
