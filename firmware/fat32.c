#include <stdint.h>

#include "fat32.h"
#include "mhexes.h"
#include "sd.h"
#include "qspi.h"

static uint8_t get_byte(unsigned offset)
{
    // Buffer is little-endian.
    volatile unsigned * sector = SD_BUF;
    return ((sector[offset >> 2]) >> (8 * (offset & 3))) & 0xff;
}

static uint32_t get_word(unsigned offset)
{
    uint32_t result = (uint32_t) get_byte(offset + 3);
    result <<= 8;
    result |= (uint32_t) get_byte(offset + 2);
    result <<= 8;
    result |= (uint32_t) get_byte(offset + 1);
    result <<= 8;
    result |= (uint32_t) get_byte(offset + 0);
    return result;
}

void fat32_print_partition_table(void)
{
    // The controller auto-inits once at reset release; a few firmware-level
    // reinit rounds cover a card inserted late or still settling.  A healthy
    // card comes up with tries=0 (QNICE-style robustness lives in the RTL:
    // NCS lead-in + 64-byte R1 poll — see sd_spi_ctrl.vhd).
    while (sd_busy());
    unsigned tries = 0;
    while (sd_err() && tries < 3) {
        sd_reinit();
        while (sd_busy());
        ++tries;
    }

    mhx_set_xy(0, 7);
    mhx_writef("init tries: %u", tries);

    /* SD_CTRL: [31:24] r1  [23:16] state (S_READY=10, S_ERROR=15)
     * [15:8] raw poll byte  [4] miso  [3] resp  [2:0] sdhc/err/busy */
    mhx_set_xy(0, 8);
    mhx_writef("busy: %u error: %u sdhc: %u", sd_busy(), sd_err(), sd_sdhc());
    unsigned ctrl = SD_CTRL;
    mhx_writef(" -- ctrl=%08x st=%u r1=%02x raw=%02x resp=%u miso=%u",
             ctrl, (ctrl >> 16) & 0xff, (ctrl >> 24) & 0xff,
             (ctrl >> 8) & 0xff, (ctrl >> 3) & 1, (ctrl >> 4) & 1);

    sd_read(0);
    while (sd_busy());

    mhx_set_xy(0, 9);
    mhx_writef("busy: %u error: %u sdhc: %u", sd_busy(), sd_err(), sd_sdhc());
    ctrl = SD_CTRL;
    mhx_writef(" -- ctrl=%08x st=%u r1=%02x raw=%02x resp=%u miso=%u",
             ctrl, (ctrl >> 16) & 0xff, (ctrl >> 24) & 0xff,
             (ctrl >> 8) & 0xff, (ctrl >> 3) & 1, (ctrl >> 4) & 1);

    // qspi_init();

    // mhx_set_xy(0, 8);
    // mhx_writef("busy: %u error: %u uninit: %u internal: %u",
    //            qspi_busy(), qspi_err(), qspi_uninit_err(), qspi_internal_err());

    // qspi_read(0);
    // while (qspi_busy());

    // mhx_set_xy(0, 9);
    // mhx_writef("busy: %u error: %u uninit: %u internal: %u",
    //            qspi_busy(), qspi_err(), qspi_uninit_err(), qspi_internal_err());

    // QSPI read lands in QSPI_BUF (0x8004_0200), NOT SD_BUF (0x8000_0200).
    // Reading SD_BUF here showed the (empty) SD buffer, not the flash data.
    // volatile unsigned * sector = QSPI_BUF;
    volatile unsigned * sector = SD_BUF;
    for (unsigned int i = 0; i < 32; ++i)
    {
        mhx_set_xy(0, i + 10);
        mhx_writef("%08X %08X %08X %08X", sector[i * 4 + 0], sector[i * 4 + 1], sector[i * 4 + 2], sector[i * 4 + 3]);
    }

    // mhx_set_xy(0, 8);
    // mhx_writef("busy: %u error: %u sdhc: %u", sd_busy(), sd_err(), sd_sdhc());

    mhx_set_xy(0, 0);
    mhx_writef("Partition table");
    mhx_set_xy(0, 1);
    mhx_writef("---------------");

    for (unsigned int i = 0; i < 4; ++i)
    {
        const uint8_t boot_flag      = get_byte(0x1be + i * 16 + 0);
        const uint8_t start_cluster  = get_byte(0x1be + i * 16 + 1);
        const uint8_t start_head     = get_byte(0x1be + i * 16 + 2);
        const uint8_t start_sector   = get_byte(0x1be + i * 16 + 3);
        const uint8_t partition_type = get_byte(0x1be + i * 16 + 4);
        const uint8_t end_cluster    = get_byte(0x1be + i * 16 + 5);
        const uint8_t end_head       = get_byte(0x1be + i * 16 + 6);
        const uint8_t end_sector     = get_byte(0x1be + i * 16 + 7);
        const uint32_t start_lba     = get_word(0x1be + i * 16 + 8);
        const uint32_t num_sectors   = get_word(0x1be + i * 16 + 12);

        mhx_set_xy(0, i + 3);
        if (partition_type == 0)
        {
            mhx_writef("%u empty", i + 1, boot_flag, start_cluster, start_head, start_sector, partition_type, end_cluster, end_head, end_sector, start_lba, num_sectors);
        }
        else
        {
            mhx_writef("%u %02x %u %u %u", i + 1, boot_flag, partition_type, start_lba, num_sectors);
            // mhx_writef("%u %02x %03u:%03u:%03u %03u %03u:%03u:%03u %u %u", i + 1, boot_flag, start_cluster, start_head, start_sector, partition_type, end_cluster, end_head, end_sector, start_lba, num_sectors);
        }
    }
}
