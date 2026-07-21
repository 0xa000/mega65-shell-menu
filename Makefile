VIVADO      ?= /opt/Xilinx/Vivado/2023.2/bin/vivado
VIVADO_FLAGS = -mode batch -nojournal -notrace
CROSS       ?= riscv64-elf-
PORT        ?= /dev/serial/by-id/usb-Silicon_Labs_CP2102N_USB_to_UART_Bridge_Controller_46b18584c082eb119cb9988d9693f7bc-if00-port0
BAUD        ?= 2000000
JTAG_IDX   ?= 0   # Vivado hardware server target index

BUILD = build

# Board selection by target suffix: unsuffixed targets build for the MEGA65
# R6, `_wukong` targets for the QMTECH Wukong dev board.  Artifact names
# keep their historical board tags (R6 = config_picorv32_r6.*, Wukong =
# untagged config_picorv32.*) because downstream scripts — mega65-shell
# tools/tester/package.sh, the moonpatrol staging flow — reference them.

.PHONY: all firmware fw_pkg full rm_elab rm_synth impl cor prog_full upload clean \
        rm_synth_wukong impl_wukong full_wukong cor_wukong prog_full_wukong \
        verify_wukong send_wukong

all: impl

# Step 1: compile firmware → build/firmware.bin (the UART-upload artifact)
# All source/header dependencies are tracked inside firmware/Makefile (gcc -MMD),
# so always recurse and let it decide; it is a fast no-op when up to date.
firmware: $(BUILD)/firmware.bin

$(BUILD)/firmware.bin: FORCE
	$(MAKE) -C firmware CROSS=$(CROSS) BUILD=$(abspath $(BUILD))

# firmware_pkg.vhd (BRAM init baked into the bitstream) is deliberately NOT
# kept in sync with the firmware sources: during development the firmware is
# pushed over UART (`make upload`), and refreshing the pkg would invalidate
# every Vivado target.  It is built only if missing, or explicitly:
#   make fw_pkg  — regenerate firmware_pkg.vhd from the current firmware
#   make full    — fw_pkg + complete Vivado rebuild (bitstream with baked-in fw)
$(BUILD)/firmware_pkg.vhd:
	$(MAKE) -C firmware CROSS=$(CROSS) BUILD=$(abspath $(BUILD)) $(abspath $(BUILD))/firmware_pkg.vhd

fw_pkg:
	$(MAKE) -C firmware CROSS=$(CROSS) BUILD=$(abspath $(BUILD)) $(abspath $(BUILD))/firmware_pkg.vhd

full: fw_pkg
	$(MAKE) impl

full_wukong: fw_pkg
	$(MAKE) impl_wukong

FORCE:

# Step 2: quick RM elaboration check (no synthesis; elaborates the Wukong
# wrapper, but catches errors in the shared SoC sources for both boards)
rm_elab: $(BUILD)/firmware_pkg.vhd
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/rm_elab.log \
		-source scripts/build.tcl -tclargs rm_elab

# Step 3: out-of-context RM synthesis
# UART_BOOT=false bakes build/firmware_pkg.vhd in and drops the serial
# bootloader (release/.cor builds); run `make fw_pkg` first so the baked
# image is current. Note the variable is not tracked as a dependency —
# after switching it, force a rebuild (touch build/firmware_pkg.vhd).
UART_BOOT ?= true

# Both board wrappers read the full RM source set (build.tcl read_rm_sources)
RM_SOURCES = src/video_timing.vhd src/types_pkg.vhd src/sync_reg.vhd \
	src/hdmi_tx_encoder.vhd src/vga_to_hdmi.vhd \
	src/chargen_rom.vhd src/vdp.vhd src/screen_ram.vhd src/color_ram.vhd \
	src/sd_spi_ctrl.vhd src/c64kbd_to_matrix.vhd src/kb_matrix_ram.vhdl \
	src/mega65kbd_to_matrix.vhdl src/kbd_ctrl.vhd \
	src/qspi_flash_s25flxxxl.vhdl src/qspi_flash_s25flxxxs.vhdl \
	src/picosoc_top.vhd src/rm_top.vhd src/rm_top_r6.vhd \
	ext/picorv32/picorv32.v

$(BUILD)/rm_picorv32_r6_synth.dcp: $(BUILD)/firmware_pkg.vhd $(RM_SOURCES) \
		scripts/build.tcl
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/rm_synth_r6.log \
		-source scripts/build.tcl -tclargs rm_synth_r6 UART_BOOT=$(UART_BOOT)

rm_synth: $(BUILD)/rm_picorv32_r6_synth.dcp

$(BUILD)/rm_picorv32_synth.dcp: $(BUILD)/firmware_pkg.vhd $(RM_SOURCES) \
		scripts/build.tcl
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/rm_synth.log \
		-source scripts/build.tcl -tclargs rm_synth UART_BOOT=$(UART_BOOT)

rm_synth_wukong: $(BUILD)/rm_picorv32_synth.dcp

# Step 4: implement against the board's locked mega65-shell static
$(BUILD)/config_picorv32_r6.bit: $(BUILD)/rm_picorv32_r6_synth.dcp scripts/build.tcl
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/impl_r6.log \
		-source scripts/build.tcl -tclargs impl_r6

impl: $(BUILD)/config_picorv32_r6.bit

$(BUILD)/config_picorv32.bit: $(BUILD)/rm_picorv32_synth.dcp scripts/build.tcl
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/impl.log \
		-source scripts/build.tcl -tclargs impl

impl_wukong: $(BUILD)/config_picorv32.bit

# Optional: pr_verify against the democore reference (Wukong only for now)
verify_wukong: $(BUILD)/config_picorv32_routed.dcp
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/verify.log \
		-source scripts/build.tcl -tclargs verify

# Wrap the full config stream in a MEGA65 .cor header for the flash-slot
# menu. Meant for baked builds: make cor  (= fw_pkg + full UART_BOOT=false
# rebuild + wrap). The .bin (raw config words) is the payload — the config
# engine skips everything before the sync word, so the header just rides
# in front.  Model id 6 = MEGA65 R6 boards.
COR_NAME    ?= MEGA65 DFX MENU
COR_VERSION ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo dev)
cor:
	$(MAKE) fw_pkg
	touch $(BUILD)/firmware_pkg.vhd
	$(MAKE) impl UART_BOOT=false
	python3 scripts/mk_cor.py --name "$(COR_NAME)" --version "$(COR_VERSION)" \
		--model-id 6 $(BUILD)/config_picorv32_r6.bin $(BUILD)/menu_r6.cor
	@echo "== $(BUILD)/menu_r6.cor =="

cor_wukong:
	$(MAKE) fw_pkg
	touch $(BUILD)/firmware_pkg.vhd
	$(MAKE) impl_wukong UART_BOOT=false
	python3 scripts/mk_cor.py --name "$(COR_NAME)" --version "$(COR_VERSION)" \
		$(BUILD)/config_picorv32.bin $(BUILD)/menu.cor
	@echo "== $(BUILD)/menu.cor =="

# Program the full DFX bitstream via JTAG (shell + RM baked together).
# Normal dev workflow: make impl_wukong → make prog_full_wukong → make upload
# (repeat upload).  Firmware edits only need `make upload`; use `make full`
# to bake them into the bitstream (e.g. before reflashing or handing out a
# build).
prog_full: $(BUILD)/config_picorv32_r6.bit
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/prog_full_r6.log \
		-source scripts/prog.tcl -tclargs $(BUILD)/config_picorv32_r6.bit $(JTAG_IDX)

prog_full_wukong: $(BUILD)/config_picorv32.bit
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/prog_full.log \
		-source scripts/prog.tcl -tclargs $(BUILD)/config_picorv32.bit $(JTAG_IDX)

# Hot-swap the RM only over UART ICAP (board must already be running the
# shell; Wukong dev flow — the R6 tester path uses SD/flash instead)
send_wukong: $(BUILD)/config_picorv32.bit
	python3 ../m65-shell-poc/scripts/send_partial.py \
		--port $(PORT) --baud $(BAUD) \
		$(BUILD)/config_picorv32_pblock_RM_partial.bin

# Upload firmware to the running SoC via the UART bootloader (board-agnostic;
# needs a UART_BOOT=true build and a serial connection — set PORT to match)
upload: $(BUILD)/firmware.bin
	python3 scripts/upload.py --port $(PORT) --baud $(BAUD) $(BUILD)/firmware.bin

clean:
	rm -rf $(BUILD) .Xil
	$(MAKE) -C firmware clean BUILD=$(abspath $(BUILD))
