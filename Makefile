VIVADO      ?= /opt/Xilinx/Vivado/2023.2/bin/vivado
VIVADO_FLAGS = -mode batch -nojournal -notrace
CROSS       ?= riscv64-elf-
PORT        ?= /dev/serial/by-id/usb-Silicon_Labs_CP2102N_USB_to_UART_Bridge_Controller_46b18584c082eb119cb9988d9693f7bc-if00-port0
BAUD        ?= 2000000
JTAG_IDX   ?= 0   # Vivado hardware server target index

BUILD = build

.PHONY: all firmware rm_elab rm_synth impl verify prog_full send upload clean

all: impl

# Step 1: compile firmware → build/firmware_pkg.vhd
firmware: $(BUILD)/firmware_pkg.vhd

$(BUILD)/firmware_pkg.vhd: firmware/start.S firmware/main.c firmware/sections.lds firmware/bin2vhdl.py
	$(MAKE) -C firmware CROSS=$(CROSS) BUILD=$(abspath $(BUILD))

# Step 2: quick RM elaboration check (no synthesis)
#   Requires firmware_pkg.vhd so the firmware_pkg use-clause resolves.
rm_elab: $(BUILD)/firmware_pkg.vhd
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/rm_elab.log \
		-source scripts/build.tcl -tclargs rm_elab

# Step 3: out-of-context RM synthesis
$(BUILD)/rm_picorv32_synth.dcp: $(BUILD)/firmware_pkg.vhd \
		src/video_timing.vhd src/tmds_encoder.vhd src/pixel_gen.vhd \
		src/chargen_rom.vhd src/char_gen.vhd src/screen_ram.vhd \
		src/picosoc_top.vhd src/rm_top.vhd \
		ext/picorv32/picorv32.v scripts/build.tcl
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/rm_synth.log \
		-source scripts/build.tcl -tclargs rm_synth

rm_synth: $(BUILD)/rm_picorv32_synth.dcp

# Step 4: implement against the locked M2M Wukong static
$(BUILD)/config_picorv32.bit: $(BUILD)/rm_picorv32_synth.dcp scripts/build.tcl
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/impl.log \
		-source scripts/build.tcl -tclargs impl

impl: $(BUILD)/config_picorv32.bit

# Optional: pr_verify against the democore reference
verify: $(BUILD)/config_picorv32_routed.dcp
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/verify.log \
		-source scripts/build.tcl -tclargs verify

# Program the full DFX bitstream via JTAG (shell + RM baked together).
# Normal dev workflow: make impl → make prog_full → make upload (repeat upload)
prog_full: $(BUILD)/config_picorv32.bit
	$(VIVADO) $(VIVADO_FLAGS) -log $(BUILD)/prog_full.log \
		-source scripts/prog.tcl -tclargs $(BUILD)/config_picorv32.bit $(JTAG_IDX)

# Hot-swap the RM only over UART ICAP (board must already be running the shell)
send: $(BUILD)/config_picorv32.bit
	python3 ../m65-shell-poc/scripts/send_partial.py \
		--port $(PORT) --baud $(BAUD) \
		$(BUILD)/config_picorv32_pblock_RM_partial.bin

# Upload firmware to the running SoC via the UART bootloader
upload: $(BUILD)/firmware.bin
	python3 scripts/upload.py --port $(PORT) --baud $(BAUD) $(BUILD)/firmware.bin

clean:
	rm -rf $(BUILD) .Xil
	$(MAKE) -C firmware clean BUILD=$(abspath $(BUILD))
