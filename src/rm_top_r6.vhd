----------------------------------------------------------------------------------
-- PicoRV32 reconfigurable module — DFX child of the MEGA65 R6 thin shell.
--
-- Port signature matches shell_top_r6.vhd's component rm_top_r6 exactly
-- (mega65-shell boundary v5). Same SoC/video as the Wukong rm_top; the
-- board-specific differences live entirely here:
--   * keyboard: mega65kbd_to_matrix (smart keyboard on kb_io0/1/2) instead
--     of the C64 matrix scanner — same matrix_col interface into the SoC;
--     the RESTORE line from the keyboard serves as the SoC button input
--   * SD: the SoC's SPI master drives the EXTERNAL micro-SD slot (sd_*),
--     the same slot the shell's FAT32 walker owns during a load; the
--     internal slot (sd2_*) is deselected
--   * everything R6-only (VGA/VDAC, IEC, cartridge, I2C, audio) is tied
--     to the same safe values the shell parks them at while dark
--
-- The CPU runs on sys_clk_i (100 MHz); video runs on hdmi_clk_i (74.25 MHz).
-- G_UART_BOOT (default true): CPU held in reset until firmware uploaded via
-- 'make upload'. Firmware is unchanged from the Wukong build (the keyboard
-- register interface is matrix-compatible).
----------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity rm_top_r6 is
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
   core_clk0_i             : in    std_logic;
   core_clk0_rst_i         : in    std_logic;
   core_clk1_i             : in    std_logic;
   core_clk1_rst_i         : in    std_logic;
   core_clk2_i             : in    std_logic;
   core_clk2_rst_i         : in    std_logic;
   qspi_clk_o              : out   std_logic;
   qspi_csn_o              : out   std_logic;
   qspi_d_i                : in    std_logic_vector(3 downto 0);
   qspi_d_o                : out   std_logic_vector(3 downto 0);
   qspi_d_oe_o             : out   std_logic_vector(3 downto 0);
   mem_clk_i               : in    std_logic;
   mem_rst_i               : in    std_logic;
   audio_clk_i             : in    std_logic;
   audio_rst_i             : in    std_logic;
   hdmi_clk_i              : in    std_logic;
   hdmi_rst_i              : in    std_logic;
   uart_rx_i               : in    std_logic;
   uart_tx_o               : out   std_logic;
   kb_io0_o                : out   std_logic;
   kb_io1_o                : out   std_logic;
   kb_io2_i                : in    std_logic;
   sd_reset_o              : out   std_logic;
   sd_clk_o                : out   std_logic;
   sd_mosi_o               : out   std_logic;
   sd_miso_i               : in    std_logic;
   sd_cd_i                 : in    std_logic;
   sd_d1_i                 : in    std_logic;
   sd_d2_i                 : in    std_logic;
   sd2_reset_o             : out   std_logic;
   sd2_clk_o               : out   std_logic;
   sd2_mosi_o              : out   std_logic;
   sd2_miso_i              : in    std_logic;
   sd2_cd_i                : in    std_logic;
   sd2_wp_i                : in    std_logic;
   sd2_d1_i                : in    std_logic;
   sd2_d2_i                : in    std_logic;
   joy_1_up_n_i            : in    std_logic;
   joy_1_down_n_i          : in    std_logic;
   joy_1_left_n_i          : in    std_logic;
   joy_1_right_n_i         : in    std_logic;
   joy_1_fire_n_i          : in    std_logic;
   joy_1_up_n_o            : out   std_logic;
   joy_1_down_n_o          : out   std_logic;
   joy_1_left_n_o          : out   std_logic;
   joy_1_right_n_o         : out   std_logic;
   joy_1_fire_n_o          : out   std_logic;
   joy_2_up_n_i            : in    std_logic;
   joy_2_down_n_i          : in    std_logic;
   joy_2_left_n_i          : in    std_logic;
   joy_2_right_n_i         : in    std_logic;
   joy_2_fire_n_i          : in    std_logic;
   joy_2_up_n_o            : out   std_logic;
   joy_2_down_n_o          : out   std_logic;
   joy_2_left_n_o          : out   std_logic;
   joy_2_right_n_o         : out   std_logic;
   joy_2_fire_n_o          : out   std_logic;
   paddle_i                : in    std_logic_vector(3 downto 0);
   paddle_drain_o          : out   std_logic;
   vga_red_o               : out   std_logic_vector(7 downto 0);
   vga_green_o             : out   std_logic_vector(7 downto 0);
   vga_blue_o              : out   std_logic_vector(7 downto 0);
   vga_hs_o                : out   std_logic;
   vga_vs_o                : out   std_logic;
   vdac_clk_o              : out   std_logic;
   vdac_sync_n_o           : out   std_logic;
   vdac_blank_n_o          : out   std_logic;
   audio_left_o            : out   signed(15 downto 0);
   audio_right_o           : out   signed(15 downto 0);
   hdmi_hpd_i              : in    std_logic;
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
   fpga_scl_in_i           : in    std_logic;
   fpga_scl_out_o          : out   std_logic;
   fpga_sda_in_i           : in    std_logic;
   fpga_sda_out_o          : out   std_logic;
   grove_scl_in_i          : in    std_logic;
   grove_scl_out_o         : out   std_logic;
   grove_sda_in_i          : in    std_logic;
   grove_sda_out_o         : out   std_logic;
   i2c_scl_in_i            : in    std_logic;
   i2c_scl_out_o           : out   std_logic;
   i2c_sda_in_i            : in    std_logic;
   i2c_sda_out_o           : out   std_logic;
   hdmi_scl_in_i           : in    std_logic;
   hdmi_scl_out_o          : out   std_logic;
   hdmi_sda_in_i           : in    std_logic;
   hdmi_sda_out_o          : out   std_logic;
   vga_scl_in_i            : in    std_logic;
   vga_scl_out_o           : out   std_logic;
   vga_sda_in_i            : in    std_logic;
   vga_sda_out_o           : out   std_logic;
   audio_scl_in_i          : in    std_logic;
   audio_scl_out_o         : out   std_logic;
   audio_sda_in_i          : in    std_logic;
   audio_sda_out_o         : out   std_logic;
   iec_reset_n_o           : out   std_logic;
   iec_atn_n_o             : out   std_logic;
   iec_clk_en_o            : out   std_logic;
   iec_clk_n_i             : in    std_logic;
   iec_clk_n_o             : out   std_logic;
   iec_data_en_o           : out   std_logic;
   iec_data_n_i            : in    std_logic;
   iec_data_n_o            : out   std_logic;
   iec_srq_en_o            : out   std_logic;
   iec_srq_n_i             : in    std_logic;
   iec_srq_n_o             : out   std_logic;
   cart_en_o               : out   std_logic;
   cart_phi2_o             : out   std_logic;
   cart_dotclock_o         : out   std_logic;
   cart_dma_i              : in    std_logic;
   cart_reset_oe_o         : out   std_logic;
   cart_reset_i            : in    std_logic;
   cart_reset_o            : out   std_logic;
   cart_game_oe_o          : out   std_logic;
   cart_game_i             : in    std_logic;
   cart_game_o             : out   std_logic;
   cart_exrom_oe_o         : out   std_logic;
   cart_exrom_i            : in    std_logic;
   cart_exrom_o            : out   std_logic;
   cart_nmi_oe_o           : out   std_logic;
   cart_nmi_i              : in    std_logic;
   cart_nmi_o              : out   std_logic;
   cart_irq_oe_o           : out   std_logic;
   cart_irq_i              : in    std_logic;
   cart_irq_o              : out   std_logic;
   cart_roml_oe_o          : out   std_logic;
   cart_roml_i             : in    std_logic;
   cart_roml_o             : out   std_logic;
   cart_romh_oe_o          : out   std_logic;
   cart_romh_i             : in    std_logic;
   cart_romh_o             : out   std_logic;
   cart_ctrl_oe_o          : out   std_logic;
   cart_ba_i               : in    std_logic;
   cart_rw_i               : in    std_logic;
   cart_io1_i              : in    std_logic;
   cart_io2_i              : in    std_logic;
   cart_ba_o               : out   std_logic;
   cart_rw_o               : out   std_logic;
   cart_io1_o              : out   std_logic;
   cart_io2_o              : out   std_logic;
   cart_data_oe_o          : out   std_logic;
   cart_d_i                : in    unsigned(7 downto 0);
   cart_d_o                : out   unsigned(7 downto 0);
   cart_addr_oe_o          : out   std_logic;
   cart_a_i                : in    unsigned(15 downto 0);
   cart_a_o                : out   unsigned(15 downto 0);
   power_led_o             : out   std_logic;
   drive_led_o             : out   std_logic;
   rm_alive_o              : out   std_logic;
   rsv_i                   : in    std_logic_vector(15 downto 0);
   rsv_o                   : out   std_logic_vector(15 downto 0)
);
end entity rm_top_r6;

architecture synthesis of rm_top_r6 is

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
   signal kbd_restore_n    : std_logic;

begin

   -- MEGA65 smart keyboard (serial protocol on kb_io0/1/2); presents the
   -- same matrix interface as the Wukong's C64 scanner. LED colors are BGR:
   -- power = green steady, drive = red steady (mirrors the SoC LED register).
   i_scanner : entity work.mega65kbd_to_matrix
      port map (
         ioclock           => sys_clk_i,
         clock_frequency   => 100_000_000,
         powerled_steady   => soc_leds(0),
         powerled_col      => x"00FF00",
         driveled_steady   => soc_leds(1),
         driveled_blinking => '0',
         driveled_col      => x"0000FF",
         matrix_col        => matrix_col,
         matrix_col_idx    => matrix_col_idx,
         restore           => kbd_restore_n,
         capslock_out      => open,
         kio8              => kb_io0_o,
         kio9              => kb_io1_o,
         kio10             => kb_io2_i
      );

   i_soc : entity work.picosoc_top
   generic map (
      UART_BOOT    => G_UART_BOOT,
      QSPI_FLASH_S => true   -- R6 carries S25FL512S (S-series, 64 MB)
   )
   port map (
      clk          => sys_clk_i,
      resetn       => reset_shell_n_i,
      uart_rx_i    => uart_rx_i,
      button       => kbd_restore_n,
      leds         => soc_leds,
      matrix_col_i     => matrix_col,
      matrix_col_idx_o => matrix_col_idx,
      -- external micro-SD slot: same card the shell's walker loads from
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

   ---------------------------------------------------------------------------
   -- Safe tie-offs for everything not driven by the SoC (values mirror the
   -- shell's dark-park state so nothing changes when the menu couples)
   ---------------------------------------------------------------------------

   uart_tx_o        <= '1';

   -- internal SD slot: deselected (the menu only uses the external slot)
   sd2_reset_o      <= '1';
   sd2_clk_o        <= '0';
   sd2_mosi_o       <= '1';

   -- joysticks: '1' = leave pin floating; no paddle drain
   joy_1_up_n_o     <= '1';
   joy_1_down_n_o   <= '1';
   joy_1_left_n_o   <= '1';
   joy_1_right_n_o  <= '1';
   joy_1_fire_n_o   <= '1';
   joy_2_up_n_o     <= '1';
   joy_2_down_n_o   <= '1';
   joy_2_left_n_o   <= '1';
   joy_2_right_n_o  <= '1';
   joy_2_fire_n_o   <= '1';
   paddle_drain_o   <= '0';

   -- VGA/VDAC: black, DAC blanked (the menu is HDMI-only)
   vga_red_o        <= (others => '0');
   vga_green_o      <= (others => '0');
   vga_blue_o       <= (others => '0');
   vga_hs_o         <= '1';
   vga_vs_o         <= '1';
   vdac_clk_o       <= '0';
   vdac_sync_n_o    <= '0';
   vdac_blank_n_o   <= '0';

   -- audio: silence
   audio_left_o     <= (others => '0');
   audio_right_o    <= (others => '0');

   -- Avalon memory master: unused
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
   qspi_d_oe_o      <= (others => soc_qspi_oe);

   -- I2C buses: released
   fpga_scl_out_o   <= '1';
   fpga_sda_out_o   <= '1';
   grove_scl_out_o  <= '1';
   grove_sda_out_o  <= '1';
   i2c_scl_out_o    <= '1';
   i2c_sda_out_o    <= '1';
   hdmi_scl_out_o   <= '1';
   hdmi_sda_out_o   <= '1';
   vga_scl_out_o    <= '1';
   vga_sda_out_o    <= '1';
   audio_scl_out_o  <= '1';
   audio_sda_out_o  <= '1';

   -- IEC: disabled/released
   iec_reset_n_o    <= '1';
   iec_atn_n_o      <= '1';
   iec_clk_en_o     <= '0';
   iec_clk_n_o      <= '1';
   iec_data_en_o    <= '0';
   iec_data_n_o     <= '1';
   iec_srq_en_o     <= '0';
   iec_srq_n_o      <= '1';

   -- Cartridge port: enabled with every driver tri-stated (the R5/R6 boards
   -- need cart_en='1' for joystick port 2 to work — same as the shell's park)
   cart_en_o        <= '1';
   cart_phi2_o      <= '0';
   cart_dotclock_o  <= '0';
   cart_reset_oe_o  <= '0';
   cart_reset_o     <= '1';
   cart_game_oe_o   <= '0';
   cart_game_o      <= '1';
   cart_exrom_oe_o  <= '0';
   cart_exrom_o     <= '1';
   cart_nmi_oe_o    <= '0';
   cart_nmi_o       <= '1';
   cart_irq_oe_o    <= '0';
   cart_irq_o       <= '1';
   cart_roml_oe_o   <= '0';
   cart_roml_o      <= '1';
   cart_romh_oe_o   <= '0';
   cart_romh_o      <= '1';
   cart_ctrl_oe_o   <= '0';
   cart_ba_o        <= '1';
   cart_rw_o        <= '1';
   cart_io1_o       <= '1';
   cart_io2_o       <= '1';
   cart_data_oe_o   <= '0';
   cart_d_o         <= (others => '0');
   cart_addr_oe_o   <= '0';
   cart_a_o         <= (others => '0');

end architecture synthesis;
