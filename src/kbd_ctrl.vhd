-- kbd_ctrl.vhd — C64 keyboard controller for the PicoRV32 SoC.
--
-- Wraps the M2M c64kbd_to_matrix scanner (vendored from
-- MiSTer2MEGA65/M2M/vhdl/wukong, real C64 keyboard on the Wukong's J12
-- header) and turns key presses into ASCII typing events for the CPU.
--
-- Memory map (offsets from 0x8000_0000, word-aligned):
--   0x080  KBD_ASCII     read : ASCII of oldest queued event, 0 = queue empty
--                        write: pop one event (KBD_ASCII/KBD_MOD advance together)
--   0x084  KBD_MOD       read : modifiers held when the head event was typed
--                               (read-only, 0 when queue empty)
--   0x088  KBD_MOD_LIVE  read : current (debounced) modifier state (read-only)
--   0x08C  KBD_COL       r/w  : matrix column select, 0..8
--   0x090  KBD_ROWS      read : rows of the selected column, bit N = row N,
--                               active low: '0' = key pressed (C64/CIA
--                               convention; note the modifier registers are
--                               active high).  The C64 keyboard has no
--                               column 8, so column 8 always reads 0xFF.
--
-- Modifier bits (KBD_MOD and KBD_MOD_LIVE):
--   bit 4 = ALT   (synthesized: left AND right shift — C64 has no ALT key)
--   bit 3 = C=    (Commodore/MEGA)
--   bit 2 = CTRL
--   bit 1 = right shift
--   bit 0 = left shift
--
-- Key + modifiers → ASCII follows the MEGA65 keyboard spec: the tables and
-- their selection priority (C= > ALT > SHIFT > CTRL > normal) are transcribed
-- from mega65-core's matrix_to_ascii.vhdl, key_num = column*8 + row in the
-- C65 matrix.  Deviations, all C64-keyboard-specific:
--   * The scanner reports SHIFT+CRSR-DOWN/RIGHT as the MEGA65's dedicated
--     cursor up/left keys (matrix column 9, rows 1/2) and suppresses the raw
--     down/right while doing so; those synthesized keys emit 0x91 / 0x9D here.
--   * The four modifier positions (keys 15/52/58/61) never emit events —
--     otherwise completing the both-shifts ALT chord would type the ALT
--     table's right-shift entry (0xDD).
--   * RESTORE sits at the C65 HELP position (column 8 row 3) and types HELP
--     (0x1F); the KBD_COL/KBD_ROWS raw window still reads column 8 as empty.
--
-- Debounce: the matrix is sampled at SCAN_HZ (1 kHz); a key's debounced state
-- only updates when two consecutive samples agree, so a press needs ~2 ms of
-- stable contact and contact bounce cannot double-trigger.  No auto-repeat —
-- firmware can implement its own using KBD_MOD_LIVE / KBD_ROWS if wanted.
--
-- Bus protocol: 1-cycle registered latency (identical to GPIO in picosoc_top).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity kbd_ctrl is
  generic (
    CLK_HZ  : natural := 100_000_000;
    SCAN_HZ : natural := 1000
  );
  port (
    clk       : in  std_logic;
    resetn    : in  std_logic;
    -- bus interface (picosoc_top memory bus)
    sel       : in  std_logic;                     -- this peripheral selected
    bus_valid : in  std_logic;                     -- cpu_mem_valid
    bus_addr  : in  std_logic_vector(4 downto 2);  -- cpu_mem_addr[4:2]
    bus_wdata : in  std_logic_vector(31 downto 0);
    bus_wstrb : in  std_logic_vector( 3 downto 0);
    bus_rdata : out std_logic_vector(31 downto 0);
    bus_ready : out std_logic;
    -- C64 keyboard on J12 (tri-state buffers live in the shell top)
    kb_porta_col_n_o  : out std_logic_vector(7 downto 0);
    kb_portb_row_n_i  : in  std_logic_vector(7 downto 0);
    kb_portb_charge_o : out std_logic;
    kb_restore_n_i    : in  std_logic
  );
end entity kbd_ctrl;

architecture rtl of kbd_ctrl is

  -- -------------------------------------------------------------------------
  -- MEGA65 key_num → ASCII tables (matrix_to_ascii.vhdl, mega65-core)
  -- -------------------------------------------------------------------------
  type key_tbl_t is array(0 to 71) of std_logic_vector(7 downto 0);

  constant C_TBL_NORMAL : key_tbl_t := (
    x"14", x"0D", x"1D", x"F7", x"F1", x"F3", x"F5", x"11",  -- col 0
    x"33", x"77", x"61", x"34", x"7A", x"73", x"65", x"00",  -- col 1
    x"35", x"72", x"64", x"36", x"63", x"66", x"74", x"78",  -- col 2
    x"37", x"79", x"67", x"38", x"62", x"68", x"75", x"76",  -- col 3
    x"39", x"69", x"6A", x"30", x"6D", x"6B", x"6F", x"6E",  -- col 4
    x"2B", x"70", x"6C", x"2D", x"2E", x"3A", x"40", x"2C",  -- col 5
    x"A3", x"2A", x"3B", x"13", x"00", x"3D", x"AF", x"2F",  -- col 6
    x"31", x"5F", x"00", x"32", x"20", x"00", x"71", x"03",  -- col 7
    x"00", x"09", x"00", x"1F", x"F9", x"FB", x"FD", x"1B"   -- col 8
  );

  constant C_TBL_SHIFT : key_tbl_t := (
    x"94", x"0D", x"9D", x"F8", x"F2", x"F4", x"F6", x"91",  -- col 0
    x"23", x"57", x"41", x"24", x"5A", x"53", x"45", x"00",  -- col 1
    x"25", x"52", x"44", x"26", x"43", x"46", x"54", x"58",  -- col 2
    x"27", x"59", x"47", x"28", x"42", x"48", x"55", x"56",  -- col 3
    x"29", x"49", x"4A", x"7B", x"4D", x"4B", x"4F", x"4E",  -- col 4
    x"00", x"50", x"4C", x"00", x"3E", x"5B", x"00", x"3C",  -- col 5
    x"E0", x"00", x"5D", x"93", x"00", x"5F", x"00", x"3F",  -- col 6
    x"21", x"60", x"00", x"22", x"20", x"00", x"51", x"A3",  -- col 7
    x"00", x"0F", x"00", x"1F", x"FA", x"FC", x"FE", x"1B"   -- col 8
  );

  constant C_TBL_CTRL : key_tbl_t := (
    x"94", x"0D", x"9D", x"F8", x"F2", x"F4", x"F6", x"91",  -- col 0
    x"1C", x"17", x"01", x"9F", x"1A", x"13", x"05", x"00",  -- col 1
    x"9C", x"12", x"04", x"1E", x"03", x"06", x"14", x"18",  -- col 2
    x"1F", x"19", x"07", x"9E", x"02", x"08", x"15", x"16",  -- col 3
    x"12", x"09", x"0A", x"00", x"0D", x"0B", x"0F", x"0E",  -- col 4
    x"2B", x"10", x"0C", x"2D", x"2E", x"3A", x"40", x"2C",  -- col 5
    x"00", x"EF", x"3B", x"93", x"00", x"3D", x"00", x"2F",  -- col 6
    x"90", x"60", x"00", x"05", x"20", x"00", x"11", x"A3",  -- col 7
    x"00", x"0F", x"00", x"1F", x"FA", x"FC", x"FE", x"1B"   -- col 8
  );

  constant C_TBL_CBM : key_tbl_t := (
    x"94", x"0D", x"ED", x"F8", x"F2", x"F4", x"F6", x"EE",  -- col 0
    x"96", x"D7", x"C1", x"97", x"DA", x"D3", x"C5", x"00",  -- col 1
    x"98", x"D2", x"C4", x"99", x"C3", x"C6", x"D4", x"D8",  -- col 2
    x"9A", x"D9", x"C7", x"9B", x"C2", x"C8", x"D5", x"D6",  -- col 3
    x"92", x"C9", x"CA", x"81", x"CD", x"CB", x"CF", x"CE",  -- col 4
    x"2B", x"D0", x"CC", x"2D", x"7C", x"7B", x"40", x"7E",  -- col 5
    x"00", x"2A", x"7D", x"93", x"00", x"5F", x"00", x"5C",  -- col 6
    x"81", x"60", x"00", x"95", x"20", x"00", x"D1", x"A3",  -- col 7
    x"00", x"EF", x"00", x"1F", x"FA", x"FC", x"FE", x"1B"   -- col 8
  );

  constant C_TBL_ALT : key_tbl_t := (
    x"7F", x"00", x"DF", x"DE", x"B9", x"B2", x"B3", x"00",  -- col 0
    x"A4", x"AE", x"E5", x"A2", x"F7", x"A7", x"E6", x"00",  -- col 1
    x"B0", x"AE", x"F0", x"A5", x"E7", x"00", x"FE", x"D7",  -- col 2
    x"B4", x"FF", x"E8", x"E2", x"FA", x"FD", x"FC", x"D3",  -- col 3
    x"DA", x"ED", x"E9", x"DB", x"B5", x"E1", x"F8", x"F1",  -- col 4
    x"B1", x"B6", x"F3", x"AC", x"BB", x"E4", x"A8", x"AB",  -- col 5
    x"A3", x"B7", x"E4", x"DC", x"DD", x"A6", x"AF", x"BF",  -- col 6
    x"A1", x"B8", x"00", x"AA", x"A0", x"00", x"A9", x"BA",  -- col 7
    x"00", x"C0", x"00", x"1F", x"BC", x"BD", x"BE", x"DB"   -- col 8
  );

  -- Table select mirrors matrix_to_ascii's priority; keys 72..79 are the
  -- scanner's synthesized cursor column, modifier positions are muted.
  function f_ascii (key : integer range 0 to 79;
                    ls, rs, ctrl, cbm, alt : std_logic)
    return std_logic_vector is
  begin
    if key = 15 or key = 52 or key = 58 or key = 61 then
      return x"00";                     -- modifier keys never type
    elsif key <= 71 then
      if    cbm = '1'              then return C_TBL_CBM(key);
      elsif alt = '1'              then return C_TBL_ALT(key);
      elsif ls = '1' or rs = '1'   then return C_TBL_SHIFT(key);
      elsif ctrl = '1'             then return C_TBL_CTRL(key);
      else                              return C_TBL_NORMAL(key);
      end if;
    elsif key = 73 then return x"91";   -- synthesized CRSR UP  (col 9 row 1)
    elsif key = 74 then return x"9D";   -- synthesized CRSR LEFT (col 9 row 2)
    else return x"00";
    end if;
  end function f_ascii;

  -- -------------------------------------------------------------------------
  -- Matrix state, all active low ('0' = pressed) like the scanner's RAM
  -- -------------------------------------------------------------------------
  type mat_t is array (0 to 9) of std_logic_vector(7 downto 0);
  signal raw_mat   : mat_t := (others => (others => '1'));  -- rolling capture
  signal samp_cur  : mat_t := (others => (others => '1'));  -- snapshot at tick
  signal samp_prev : mat_t := (others => (others => '1'));
  signal deb       : mat_t := (others => (others => '1'));  -- debounced state
  signal deb_prev  : mat_t := (others => (others => '1'));  -- for edge detect

  signal cap_idx    : integer range 0 to 9 := 0;
  signal scan_col   : std_logic_vector(7 downto 0);

  -- debounced modifier state (C65 matrix positions, see f_ascii's mutes)
  signal mod_ls, mod_rs, mod_ctrl, mod_cbm, mod_alt : std_logic;
  signal mods_live : std_logic_vector(4 downto 0);

  -- -------------------------------------------------------------------------
  -- Scan pass FSM: snapshot + debounce, then two cycles per key
  -- -------------------------------------------------------------------------
  constant TICK_CYCLES : natural := CLK_HZ / SCAN_HZ;
  signal tick_cnt : natural range 0 to TICK_CYCLES-1 := TICK_CYCLES-1;

  type st_t is (ST_WAIT, ST_SNAP, ST_DEB, ST_KEY_FETCH, ST_KEY_EMIT, ST_DONE);
  signal state    : st_t := ST_WAIT;
  signal key_num  : integer range 0 to 79 := 0;
  signal lk_key   : integer range 0 to 79 := 0;   -- key under lookup
  signal lk_press : std_logic := '0';             -- new-press edge detected

  -- -------------------------------------------------------------------------
  -- Typing event queue: {mods(4:0), ascii(7:0)}, drop-on-full
  -- -------------------------------------------------------------------------
  constant FIFO_DEPTH : natural := 16;
  type fifo_t is array (0 to FIFO_DEPTH-1) of std_logic_vector(12 downto 0);
  signal fifo   : fifo_t := (others => (others => '0'));
  signal rd_ptr : unsigned(3 downto 0) := (others => '0');
  signal wr_ptr : unsigned(3 downto 0) := (others => '0');
  signal count  : natural range 0 to FIFO_DEPTH := 0;
  signal head   : std_logic_vector(12 downto 0);

  -- -------------------------------------------------------------------------
  -- Bus registers
  -- -------------------------------------------------------------------------
  signal bus_ready_r : std_logic := '0';
  signal bus_rdata_r : std_logic_vector(31 downto 0) := (others => '0');
  signal col_sel     : unsigned(3 downto 0) := (others => '0');

begin

  bus_ready <= bus_ready_r;
  bus_rdata <= bus_rdata_r;

  -- -------------------------------------------------------------------------
  -- Scanner (proven M2M component; drives/charges J12, keeps its own matrix
  -- RAM which we read back one column per clock through matrix_col_idx)
  -- -------------------------------------------------------------------------
  i_scanner : entity work.c64kbd_to_matrix
    port map (
      ioclock         => clk,
      clock_frequency => CLK_HZ,
      porta_col_n_o   => kb_porta_col_n_o,
      portb_row_n_i   => kb_portb_row_n_i,
      portb_charge_o  => kb_portb_charge_o,
      restore_n_i     => kb_restore_n_i,
      matrix_col      => scan_col,
      matrix_col_idx  => cap_idx
    );

  -- Rolling capture of the scanner's matrix (matrix_col is a combinatorial
  -- read of column cap_idx, including the cursor-synthesis overrides)
  p_capture : process (clk)
  begin
    if rising_edge(clk) then
      raw_mat(cap_idx) <= scan_col;
      if cap_idx = 9 then
        cap_idx <= 0;
      else
        cap_idx <= cap_idx + 1;
      end if;
    end if;
  end process p_capture;

  -- Debounced modifiers: LEFT SHIFT = key 15, RIGHT SHIFT = 52, CTRL = 58,
  -- C= = 61 (key_num = column*8 + row)
  mod_ls   <= not deb(1)(7);
  mod_rs   <= not deb(6)(4);
  mod_ctrl <= not deb(7)(2);
  mod_cbm  <= not deb(7)(5);
  mod_alt  <= mod_ls and mod_rs;
  mods_live <= mod_alt & mod_cbm & mod_ctrl & mod_rs & mod_ls;

  head <= fifo(to_integer(rd_ptr));

  -- -------------------------------------------------------------------------
  -- Main process: bus access, scan-pass FSM and the event queue live in one
  -- process so the queue has a single driver (push and pop may coincide)
  -- -------------------------------------------------------------------------
  p_main : process (clk)
    variable v_push  : boolean;
    variable v_pop   : boolean;
    variable v_ascii : std_logic_vector(7 downto 0);
    variable v_cnt   : natural range 0 to FIFO_DEPTH;
    variable v_col   : integer range 0 to 9;
    variable v_row   : integer range 0 to 7;
    variable v_eq    : std_logic_vector(7 downto 0);
  begin
    if rising_edge(clk) then
      v_push  := false;
      v_pop   := false;
      v_ascii := (others => '0');

      bus_ready_r <= '0';

      if resetn = '0' then
        state    <= ST_WAIT;
        tick_cnt <= TICK_CYCLES-1;
        deb      <= (others => (others => '1'));
        deb_prev <= (others => (others => '1'));
        samp_prev <= (others => (others => '1'));
        rd_ptr   <= (others => '0');
        wr_ptr   <= (others => '0');
        count    <= 0;
        col_sel  <= (others => '0');
      else

        -- ------------------------------------------------------- bus access
        if sel = '1' and bus_valid = '1' and bus_ready_r = '0' then
          bus_ready_r <= '1';

          if bus_wstrb /= "0000" then
            case bus_addr is
              when "000"  => v_pop := true;              -- KBD_ASCII: pop
              when "011"  => col_sel <= unsigned(bus_wdata(3 downto 0));
              when others => null;                       -- rest is read-only
            end case;
          end if;

          case bus_addr is
            when "000" =>                                -- KBD_ASCII
              if count /= 0 then
                bus_rdata_r <= (31 downto 8 => '0') & head(7 downto 0);
              else
                bus_rdata_r <= (others => '0');
              end if;
            when "001" =>                                -- KBD_MOD
              if count /= 0 then
                bus_rdata_r <= (31 downto 5 => '0') & head(12 downto 8);
              else
                bus_rdata_r <= (others => '0');
              end if;
            when "010" =>                                -- KBD_MOD_LIVE
              bus_rdata_r <= (31 downto 5 => '0') & mods_live;
            when "011" =>                                -- KBD_COL readback
              bus_rdata_r <= (31 downto 4 => '0') & std_logic_vector(col_sel);
            when "100" =>                                -- KBD_ROWS
              if col_sel <= 7 then
                bus_rdata_r <= (31 downto 8 => '0')
                               & deb(to_integer(col_sel));
              else
                bus_rdata_r <= (31 downto 8 => '0')
                               & x"FF";                  -- no column 8 keys
              end if;
            when others =>
              bus_rdata_r <= (others => '0');
          end case;
        end if;

        -- --------------------------------------------------- scan pass FSM
        if tick_cnt = 0 then
          tick_cnt <= TICK_CYCLES-1;
        else
          tick_cnt <= tick_cnt - 1;
        end if;

        case state is
          when ST_WAIT =>
            if tick_cnt = 0 then
              state <= ST_SNAP;
            end if;

          when ST_SNAP =>
            samp_cur <= raw_mat;
            state    <= ST_DEB;

          when ST_DEB =>
            -- per bit: adopt the new sample only when two consecutive
            -- samples agree, otherwise hold the debounced state
            for c in 0 to 9 loop
              v_eq   := not (samp_cur(c) xor samp_prev(c));
              deb(c) <= (deb(c) and not v_eq) or (samp_cur(c) and v_eq);
            end loop;
            samp_prev <= samp_cur;
            key_num   <= 0;
            state     <= ST_KEY_FETCH;

          when ST_KEY_FETCH =>
            v_col := key_num / 8;
            v_row := key_num mod 8;
            if deb_prev(v_col)(v_row) = '1' and deb(v_col)(v_row) = '0' then
              lk_press <= '1';                            -- new press
            else
              lk_press <= '0';
            end if;
            lk_key <= key_num;
            state  <= ST_KEY_EMIT;

          when ST_KEY_EMIT =>
            if lk_press = '1' then
              v_ascii := f_ascii(lk_key, mod_ls, mod_rs, mod_ctrl,
                                 mod_cbm, mod_alt);
              if v_ascii /= x"00" then
                v_push := true;
              end if;
            end if;
            if key_num = 79 then
              state <= ST_DONE;
            else
              key_num <= key_num + 1;
              state   <= ST_KEY_FETCH;
            end if;

          when ST_DONE =>
            deb_prev <= deb;
            state    <= ST_WAIT;
        end case;

        -- ------------------------------------------------------ event queue
        v_cnt := count;
        if v_pop and v_cnt /= 0 then
          rd_ptr <= rd_ptr + 1;
          v_cnt  := v_cnt - 1;
        end if;
        if v_push and v_cnt /= FIFO_DEPTH then
          fifo(to_integer(wr_ptr)) <= mods_live & v_ascii;
          wr_ptr <= wr_ptr + 1;
          v_cnt  := v_cnt + 1;
        end if;
        count <= v_cnt;

      end if;
    end if;
  end process p_main;

end architecture rtl;
