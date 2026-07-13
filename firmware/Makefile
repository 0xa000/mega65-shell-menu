# Arch: riscv64-elf-; other distros: riscv64-unknown-elf- or riscv32-unknown-elf-
# Drop _zicsr for GCC < 12 (it was part of the base ISA before the ISA split).
CROSS  ?= riscv64-elf-
CC      = $(CROSS)gcc
OBJCOPY = $(CROSS)objcopy
ARCH   ?= rv32imc_zicsr

CFLAGS  = -march=$(ARCH) -mabi=ilp32 -O1 -ffreestanding -nostdlib \
          -Wall -fno-stack-protector -ffunction-sections -fdata-sections
LDFLAGS = -march=$(ARCH) -mabi=ilp32 -T sections.lds -nostdlib -Wl,--gc-sections

BUILD  ?= ../build
OBJS    = start.o main.o

.PHONY: all clean

all: $(BUILD)/firmware_pkg.vhd

$(BUILD)/firmware.elf: $(OBJS)
	mkdir -p $(BUILD)
	$(CC) $(LDFLAGS) -o $@ $^

$(BUILD)/firmware.bin: $(BUILD)/firmware.elf
	$(OBJCOPY) -O binary $< $@

$(BUILD)/firmware_pkg.vhd: $(BUILD)/firmware.bin bin2vhdl.py
	python3 bin2vhdl.py $< $@

%.o: %.S
	$(CC) $(CFLAGS) -c -o $@ $<

%.o: %.c
	$(CC) $(CFLAGS) -c -o $@ $<

clean:
	rm -f $(OBJS) $(BUILD)/firmware.elf $(BUILD)/firmware.bin $(BUILD)/firmware_pkg.vhd
