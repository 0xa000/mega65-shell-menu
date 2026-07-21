----------------------------------------------------------------------------------
-- PicoRV32 reconfigurable module — DFX child of the M2M Wukong thin shell.
--
-- Port signature matches shell_top.vhd's component rm_top exactly (BOUNDARY-V2).
-- Active outputs: power_led_o, drive_led_o (from SoC GPIO), tmds_o (720p video).
-- The CPU runs on sys_clk_i (100 MHz); video runs on hdmi_clk_i (74.25 MHz).
--
-- Memory map (inside picosoc_top):
--   0x0000_0000 – 0x0000_FFFF  64 KB BRAM (instructions + data)
--   0x8000_0000                LED register (bit 0 = power_led, bit 1 = drive_led)
--   0x8000_0004                GPIO input   (bit 0 = kb_restore_n_i, active low)
--   0x8000_0010..0x8000_001C   shell load descriptor (core switch via the
--                              shell's FAT32 walker; see shell_desc.h)
--   0x8000_0080..0x8000_0090   C64 keyboard on J12 (kbd_ctrl.vhd)
--
-- UART_BOOT => true: CPU held in reset until firmware uploaded via 'make upload'.
-- Video: vdp owns the whole pipeline (timing → char generator → TMDS codes).
----------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;

entity rm_top is
generic (
   -- true: CPU held in reset until firmware is uploaded over UART (bench
   -- dev loop). false: CPU boots from the baked-in firmware_pkg image —
   -- required for tester/release builds, where the menu partial must come
   -- alive without a host attached.
   G_UART_BOOT : boolean := true
);
port (
   sys_clk_i               : in    std_logic;
   sys_pps_i               : in    std_logic;
   reset_shell_n_i         : in    std_logic;
   reset_core_n_i          : in    std_logic;
   loader_clk_i            : in    std_logic;
   loader_rst_i            : in    std_logic;
   core_clk1_i             : in    std_logic;
   core_clk1_rst_i         : in    std_logic;
   mem_clk_i               : in    std_logic;
   mem_rst_i               : in    std_logic;
   audio_clk_i             : in    std_logic;
   audio_rst_i             : in    std_logic;
   hdmi_clk_i              : in    std_logic;
   hdmi_rst_i              : in    std_logic;
   uart_rx_i               : in    std_logic;
   uart_tx_o               : out   std_logic;
   kb_porta_col_n_o        : out   std_logic_vector(7 downto 0);
   kb_portb_row_n_i        : in    std_logic_vector(7 downto 0);
   kb_portb_charge_o       : out   std_logic;
   kb_restore_n_i          : in    std_logic;
   sd_reset_o              : out   std_logic;
   sd_clk_o                : out   std_logic;
   sd_mosi_o               : out   std_logic;
   sd_miso_i               : in    std_logic;
   joy_1_up_n_i            : in    std_logic;
   joy_1_down_n_i          : in    std_logic;
   joy_1_left_n_i          : in    std_logic;
   joy_1_right_n_i         : in    std_logic;
   joy_1_fire_n_i          : in    std_logic;
   joy_2_up_n_i            : in    std_logic;
   joy_2_down_n_i          : in    std_logic;
   joy_2_left_n_i          : in    std_logic;
   joy_2_right_n_i         : in    std_logic;
   joy_2_fire_n_i          : in    std_logic;
   mem_write_o             : out   std_logic;
   mem_read_o              : out   std_logic;
   mem_address_o           : out   std_logic_vector(31 downto 0);
   mem_writedata_o         : out   std_logic_vector(15 downto 0);
   mem_byteenable_o        : out   std_logic_vector(1 downto 0);
   mem_burstcount_o        : out   std_logic_vector(7 downto 0);
   mem_readdata_i          : in    std_logic_vector(15 downto 0);
   mem_readdatavalid_i     : in    std_logic;
   mem_waitrequest_i       : in    std_logic;
   tmds_o                  : out   std_logic_vector(29 downto 0);
   vclk_sel_o              : out   std_logic_vector(2 downto 0);
   drp_target_o            : out   std_logic_vector(2 downto 0);
   drp_addr_o              : out   std_logic_vector(6 downto 0);
   drp_data_o              : out   std_logic_vector(15 downto 0);
   drp_mask_o              : out   std_logic_vector(15 downto 0);
   drp_req_o               : out   std_logic;
   drp_ack_i               : in    std_logic;
   clkctl_o                : out   std_logic_vector(7 downto 0);
   clkstat_i               : in    std_logic_vector(3 downto 0);
   core_clk0_i             : in    std_logic;
   core_clk0_rst_i         : in    std_logic;
   core_clk2_i             : in    std_logic;
   core_clk2_rst_i         : in    std_logic;
   qspi_clk_o              : out   std_logic;
   qspi_csn_o              : out   std_logic;
   qspi_d_i                : in    std_logic_vector(3 downto 0);
   qspi_d_o                : out   std_logic_vector(3 downto 0);
   qspi_d_oe_o             : out   std_logic_vector(3 downto 0);
   power_led_o             : out   std_logic;
   drive_led_o             : out   std_logic;
   rm_alive_o              : out   std_logic;
   rsv_i                   : in    std_logic_vector(15 downto 0);
   rsv_o                   : out   std_logic_vector(15 downto 0)
);
end entity rm_top;

architecture synthesis of rm_top is


   signal soc_leds  : std_logic_vector(1 downto 0);
   signal soc_qspi_oe : std_logic;
   -- SoC → screen_ram/color_ram Port A (sys_clk domain; addr/wdata shared)
   signal scrn_we    : std_logic_vector(3 downto 0);
   signal clr_we     : std_logic_vector(3 downto 0);
   signal scrn_addr  : std_logic_vector(7 downto 0);
   signal scrn_wdata : std_logic_vector(31 downto 0);
   -- screen_ram/color_ram Port A → picosoc_top read data (sys_clk domain)
   signal scrn_rdata_a : std_logic_vector(31 downto 0);
   signal clr_rdata_a  : std_logic_vector(31 downto 0);
   -- screen_ram/color_ram Port B → vdp (hdmi_clk domain)
   signal scrn_rdata_b : std_logic_vector(31 downto 0);
   signal clr_rdata_b  : std_logic_vector(31 downto 0);
   -- vdp → screen_ram/color_ram Port B address (shared)
   signal scrn_vaddr : std_logic_vector(7 downto 0);
   -- video registers: SoC ↔ vdp (each side does its own CDC)
   signal cg_raster        : std_logic_vector(9 downto 0);
   signal vid_bg_color     : std_logic_vector(7 downto 0);
   signal vid_border_color : std_logic_vector(7 downto 0);
   -- keyboard scanner <-> SoC matrix interface
   signal matrix_col       : std_logic_vector(7 downto 0);
   signal matrix_col_idx   : integer range 0 to 9;

begin

   -- C64 keyboard scanner on J12 (board-specific; the SoC consumes the
   -- generic M2M matrix interface)
   i_scanner : entity work.c64kbd_to_matrix
      port map (
         ioclock         => sys_clk_i,
         clock_frequency => 100_000_000,
         porta_col_n_o   => kb_porta_col_n_o,
         portb_row_n_i   => kb_portb_row_n_i,
         portb_charge_o  => kb_portb_charge_o,
         restore_n_i     => kb_restore_n_i,
         matrix_col      => matrix_col,
         matrix_col_idx  => matrix_col_idx
      );

   i_soc : entity work.picosoc_top
   generic map (
      UART_BOOT => G_UART_BOOT
   )
   port map (
      clk          => sys_clk_i,
      resetn       => reset_shell_n_i,
      uart_rx_i    => uart_rx_i,
      button       => kb_restore_n_i,
      leds         => soc_leds,
      matrix_col_i     => matrix_col,
      matrix_col_idx_o => matrix_col_idx,
      sd_cs_n_o    => sd_reset_o,
      sd_clk_o     => sd_clk_o,
      sd_mosi_o    => sd_mosi_o,
      sd_miso_i    => sd_miso_i,
      scrn_we_o    => scrn_we,
      scrn_addr_o  => scrn_addr,
      scrn_wdata_o => scrn_wdata,
      scrn_rdata_i => scrn_rdata_a,
      clr_we_o     => clr_we,
      clr_rdata_i  => clr_rdata_a,
      qspi_db_o    => qspi_d_o,
      qspi_db_i    => qspi_d_i,
      qspi_db_oe_o => soc_qspi_oe,
      qspi_csn_o   => qspi_csn_o,
      qspi_clk_o   => qspi_clk_o,
      raster_i       => cg_raster,
      bg_color_o     => vid_bg_color,
      border_color_o => vid_border_color,
      -- shell load-descriptor proxy (boundary reserved pins)
      rsv_i          => rsv_i,
      rsv_o          => rsv_o
   );

   i_screen_ram : entity work.screen_ram
   port map (
      clk_a   => sys_clk_i,
      we_a    => scrn_we,
      addr_a  => scrn_addr,
      wdata_a => scrn_wdata,
      rdata_a => scrn_rdata_a,
      clk_b   => hdmi_clk_i,
      addr_b  => scrn_vaddr,
      rdata_b => scrn_rdata_b
   );

   i_color_ram : entity work.color_ram
   port map (
      clk_a   => sys_clk_i,
      we_a    => clr_we,
      addr_a  => scrn_addr,
      wdata_a => scrn_wdata,
      rdata_a => clr_rdata_a,
      clk_b   => hdmi_clk_i,
      addr_b  => scrn_vaddr,
      rdata_b => clr_rdata_b
   );

   power_led_o <= soc_leds(0);
   drive_led_o <= soc_leds(1);

   i_vdp : entity work.vdp
   port map (
      clk_i        => hdmi_clk_i,
      rst_i        => hdmi_rst_i,
      scrn_addr_o  => scrn_vaddr,
      scrn_rdata_i => scrn_rdata_b,
      clr_rdata_i  => clr_rdata_b,
      raster_o       => cg_raster,
      bg_color_i     => vid_bg_color,
      border_color_i => vid_border_color,
      tmds_o       => tmds_o
   );

   -- Safe tie-offs for everything not driven by the SoC
   uart_tx_o        <= '1';
   -- kb_* / sd_* driven by i_soc above
   mem_write_o      <= '0';
   mem_read_o       <= '0';
   mem_address_o    <= (others => '0');
   mem_writedata_o  <= (others => '0');
   mem_byteenable_o <= (others => '0');
   mem_burstcount_o <= (others => '0');
   -- "010" = 74.25 MHz 720p preset; held constant so the shell's
   -- stability filter accepts it immediately after reset
   vclk_sel_o       <= "010";
   drp_target_o     <= (others => '0');
   drp_addr_o       <= (others => '0');
   drp_data_o       <= (others => '0');
   drp_mask_o       <= (others => '0');
   drp_req_o        <= '0';
   -- clkctl="00000000": shell leaves core MMCMs at their 54 MHz parking default
   clkctl_o         <= (others => '0');
   rm_alive_o       <= '1';
   -- distribute single output enable to all data bits.
   qspi_d_oe_o      <= (others => soc_qspi_oe);


end architecture synthesis;
