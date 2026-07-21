# Arch: riscv64-elf-; other distros: riscv64-unknown-elf- or riscv32-unknown-elf-
# Drop _zicsr for GCC < 12 (it was part of the base ISA before the ISA split).
CROSS  ?= riscv64-elf-
CC      = $(CROSS)gcc
OBJCOPY = $(CROSS)objcopy
ARCH   ?= rv32ic_zicsr

# -MMD -MP: emit per-object .d makefiles so header edits trigger recompiles
CFLAGS  = -march=$(ARCH) -mabi=ilp32 -O1 -ffreestanding -nostdlib \
          -Wall -fno-stack-protector -ffunction-sections -fdata-sections \
          -MMD -MP
LDFLAGS = -march=$(ARCH) -mabi=ilp32 -T sections.lds -nostdlib -Wl,--gc-sections

BUILD  ?= ../build
OBJS    = start.o mhexes.o fat32.o progress.o flash.o main.o
DEPS    = $(OBJS:.o=.d)

.PHONY: all clean

# Default builds only firmware.bin (the UART-upload artifact). firmware_pkg.vhd
# (BRAM init baked into the bitstream) is requested explicitly by the top-level
# Makefile so that firmware edits don't invalidate the Vivado targets.
all: $(BUILD)/firmware.bin

$(BUILD)/firmware.elf: $(OBJS) sections.lds
	mkdir -p $(BUILD)
	$(CC) $(LDFLAGS) -o $@ $(OBJS) -lgcc

$(BUILD)/firmware.bin: $(BUILD)/firmware.elf
	$(OBJCOPY) -O binary $< $@

$(BUILD)/firmware_pkg.vhd: $(BUILD)/firmware.bin bin2vhdl.py
	python3 bin2vhdl.py $< $@

%.o: %.S
	$(CC) $(CFLAGS) -c -o $@ $<

%.o: %.c
	$(CC) $(CFLAGS) -c -o $@ $<

-include $(DEPS)

clean:
	rm -f $(OBJS) $(DEPS) $(BUILD)/firmware.elf $(BUILD)/firmware.bin $(BUILD)/firmware_pkg.vhd
