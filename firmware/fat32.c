#include <stddef.h>
#include <stdint.h>

#include "fat32.h"
#include "mhexes.h"
#include "sd.h"
#include "qspi.h"

// static uint8_t get_byte(unsigned offset)
// {
//     // Buffer is little-endian.
//     volatile unsigned * sector = SD_BUF;
//     return ((sector[offset >> 2]) >> (8 * (offset & 3))) & 0xff;
// }

// static uint32_t get_word(unsigned offset)
// {
//     uint32_t result = (uint32_t) get_byte(offset + 3);
//     result <<= 8;
//     result |= (uint32_t) get_byte(offset + 2);
//     result <<= 8;
//     result |= (uint32_t) get_byte(offset + 1);
//     result <<= 8;
//     result |= (uint32_t) get_byte(offset + 0);
//     return result;
// }

static inline uint32_t get_word(unsigned offset)
{
    return
        ((uint32_t) SD_BUF[offset + 3] << 24) +
        ((uint32_t) SD_BUF[offset + 2] << 16) +
        ((uint32_t) SD_BUF[offset + 1] << 8) +
        ((uint32_t) SD_BUF[offset + 0] << 0);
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

    // mhx_set_xy(0, 7);
    // mhx_writef("init tries: %u", tries);

    /* SD_CTRL: [31:24] r1  [23:16] state (S_READY=10, S_ERROR=15)
     * [15:8] raw poll byte  [4] miso  [3] resp  [2:0] sdhc/err/busy */
    // mhx_set_xy(0, 8);
    // mhx_writef("busy: %u error: %u sdhc: %u", sd_busy(), sd_err(), sd_sdhc());
    // unsigned ctrl = SD_CTRL;
    // mhx_writef(" -- ctrl=%08x st=%u r1=%02x raw=%02x resp=%u miso=%u",
    //          ctrl, (ctrl >> 16) & 0xff, (ctrl >> 24) & 0xff,
    //          (ctrl >> 8) & 0xff, (ctrl >> 3) & 1, (ctrl >> 4) & 1);

    sd_read(0);
    while (sd_busy());

    // mhx_set_xy(0, 9);
    // mhx_writef("busy: %u error: %u sdhc: %u", sd_busy(), sd_err(), sd_sdhc());
    // ctrl = SD_CTRL;
    // mhx_writef(" -- ctrl=%08x st=%u r1=%02x raw=%02x resp=%u miso=%u",
    //          ctrl, (ctrl >> 16) & 0xff, (ctrl >> 24) & 0xff,
    //          (ctrl >> 8) & 0xff, (ctrl >> 3) & 1, (ctrl >> 4) & 1);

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
    // volatile unsigned * sector = SD_BUF;
    // for (unsigned int i = 0; i < 32; ++i)
    // {
    //     mhx_set_xy(0, i + 10);
    //     mhx_writef("%08X %08X %08X %08X", sector[i * 4 + 0], sector[i * 4 + 1], sector[i * 4 + 2], sector[i * 4 + 3]);
    // }

    // mhx_set_xy(0, 8);
    // mhx_writef("busy: %u error: %u sdhc: %u", sd_busy(), sd_err(), sd_sdhc());

    mhx_set_xy(0, 0);
    mhx_writef("Partition table");
    mhx_set_xy(0, 1);
    mhx_writef("---------------");

    for (unsigned int i = 0; i < 4; ++i)
    {
        const uint8_t partition_type = SD_BUF[0x1be + i * 16 + 4];
        const uint32_t start_lba     = get_word(0x1be + i * 16 + 8);
        const uint32_t num_sectors   = get_word(0x1be + i * 16 + 12);

        mhx_set_xy(0, i + 3);
        if (partition_type == 0)
        {
            mhx_writef("%u empty", i + 1);
        }
        else
        {
            mhx_writef("%u %u %lu %lu", i + 1, partition_type, start_lba, num_sectors);
        }
    }
}

int fat32_auto_mount(fat32_fs_t * fs)
{
    while (sd_busy());
    unsigned tries = 0;
    while (sd_err() && tries < 3) {
        sd_reinit();
        while (sd_busy());
        ++tries;
    }

    sd_read(0);
    while (sd_busy());
    if (sd_err())
        return -1;

    for (unsigned int i = 0; i < 4; ++i)
    {
        const uint8_t partition_type = SD_BUF[0x1be + i * 16 + 4];
        if (partition_type == 0x0b || partition_type == 0x0c)
            return fat32_mount(fs, i);
    }

    return -1;
}

int fat32_mount(fat32_fs_t * fs, unsigned int partition)
{
    if (fs == NULL)
        return -1;

    if (partition > 3)
        return -1;

    while (sd_busy());
    unsigned tries = 0;
    while (sd_err() && tries < 3) {
        sd_reinit();
        while (sd_busy());
        ++tries;
    }

    sd_read(0);
    while (sd_busy());
    if (sd_err())
        return -1;

    const uint8_t partition_type = SD_BUF[0x1be + partition * 16 + 4];
    const uint32_t start_lba     = get_word(0x1be + partition * 16 + 8);
    //const uint32_t num_sectors   = get_word(0x1be + partition * 16 + 12);

    if (partition_type != 0x0b && partition_type != 0x0c)
        return -1;

    // Read volume boot record.
    sd_read(start_lba);
    while (sd_busy());
    if (sd_err())
        return -1;

    fs->partition = partition;
    fs->start_sector = start_lba;
    fs->bytes_per_sector = (((uint16_t) SD_BUF[0x00C]) << 8) + SD_BUF[0x00B];
    fs->sectors_per_cluster = SD_BUF[0x00D];
    fs->num_reserved_sectors = (((uint16_t) SD_BUF[0x00F]) << 8) + SD_BUF[0x00E];
    fs->num_fats = SD_BUF[0x010];
    fs->fat_size = get_word(0x024);
    fs->root_cluster = get_word(0x02C);

    mhx_set_xy(0, 0);
    mhx_writef("Volume boot record");
    mhx_set_xy(0, 1);
    mhx_writef("------------------");
    mhx_set_xy(0, 2);
    mhx_writef("bytes per sector = %u", fs->bytes_per_sector);
    mhx_set_xy(0, 3);
    mhx_writef("sectors_per_cluster = %u", fs->sectors_per_cluster);
    mhx_set_xy(0, 4);
    mhx_writef("num_reserved_sectors = %u", fs->num_reserved_sectors);
    mhx_set_xy(0, 5);
    mhx_writef("num_fats = %u", fs->num_fats);
    mhx_set_xy(0, 6);
    mhx_writef("fat_size = %lu", fs->fat_size);
    mhx_set_xy(0, 7);
    mhx_writef("root_cluster = %lu", fs->root_cluster);
    mhx_set_xy(0, 8);
    mhx_writef("start sector = %lu", fs->start_sector);

    return 0;
}

int fat32_opendir(fat32_fs_t * fs, const char *path, fat32_dir_t * dir)
{
    (void) path;

    if (fs == NULL || dir == NULL)
        return -1;

    dir->fs = fs;
    dir->current_cluster = fs->root_cluster;
    dir->sector_in_cluster = 0;
    dir->entry_in_sector = 0;
    dir->sector_loaded = false;

    return 0;
}

// returns 1 if an entry was read
// returns 0 at end of directory
// returns <0 on error
int fat32_readdir(fat32_dir_t * dir, fat32_dir_entry_t * entry)
{
    if (dir == NULL || dir->fs == NULL || entry == NULL)
        return -1;

    if (dir->entry_in_sector >= 512 / 32)
    {
        // Next sector.
        dir->entry_in_sector = 0;
        dir->sector_in_cluster++;

        if (dir->sector_in_cluster >= dir->fs->sectors_per_cluster)
        {
            // Next cluster. Needs FAT traversal, for now return end of directory.
            return 0;
        }

        dir->sector_loaded = false;
    }

    if (!dir->sector_loaded)
    {
        const uint32_t first_data_sector = dir->fs->start_sector + dir->fs->num_reserved_sectors + dir->fs->num_fats * dir->fs->fat_size;
        const uint32_t sector = first_data_sector + (dir->current_cluster - 2) * dir->fs->sectors_per_cluster + dir->sector_in_cluster;

        // Read sector.
        sd_read(sector);
        while (sd_busy());
        if (sd_err())
            return -1;

        for (unsigned int i = 0; i < 512; ++i)
            dir->sector_buffer[i] = SD_BUF[i];
        dir->sector_loaded = true;
    }

    const uint8_t * dir_entry = &dir->sector_buffer[dir->entry_in_sector * 32];

    if (dir_entry[0] == 0)
    {
        return 0;
    }

    dir->entry_in_sector++;

    if (dir_entry[0] == 0xe5 || dir_entry[11] == 0x0f || ((dir_entry[11] & 49) == 0))
    {
        return fat32_readdir(dir, entry);
    }

    for (unsigned j = 0; j < 8; ++j)
    {
        entry->name[j] = dir_entry[j];
    }
    if (entry->name[0] == 0x05)
    {
        entry->name[0] = 0xe5;
    }
    entry->name[8] = '.';
    for (unsigned j = 0; j < 3; ++j)
    {
        entry->name[9 + j] = dir_entry[8 + j];
    }
    entry->name[12] = '\0';

    entry->size =
        ((uint32_t) dir_entry[0x1c + 3] << 24) +
        ((uint32_t) dir_entry[0x1c + 2] << 16) +
        ((uint32_t) dir_entry[0x1c + 1] << 8) +
        ((uint32_t) dir_entry[0x1c + 0] << 0);
    entry->first_cluster = (((((uint32_t) dir_entry[0x15]) << 8) + dir_entry[0x14]) << 16) + (((uint32_t) dir_entry[0x1b]) << 8) + dir_entry[0x1a];
    entry->attributes = dir_entry[11];

    return 1;
}

void fat32_closedir(fat32_dir_t * dir)
{
}

// Look up the successor of a cluster in the FAT (one SD read per call —
// fine for sequential streaming, one lookup per 32 sectors at spc=64).
// Returns the raw 28-bit entry; >= 0x0ffffff8 marks end of chain.
static uint32_t fat32_next_cluster(fat32_fs_t * fs, uint32_t cluster)
{
    const uint32_t fat_sector = fs->start_sector + fs->num_reserved_sectors
                              + (cluster >> 7);
    sd_read(fat_sector);
    while (sd_busy());
    if (sd_err())
        return 0;   // 0 is never a valid data cluster: caller treats as error

    return get_word((cluster & 127) * 4) & 0x0fffffff;
}

int fat32_open(fat32_fs_t * fs, uint32_t first_cluster, uint32_t size,
               fat32_file_t * file)
{
    if (fs == NULL || file == NULL || first_cluster < 2)
        return -1;

    file->fs                = fs;
    file->cluster           = first_cluster;
    file->sector_in_cluster = 0;
    file->remaining         = size;

    return 0;
}

int fat32_read_sector(fat32_file_t * file, uint8_t * dst)
{
    if (file == NULL || file->fs == NULL || dst == NULL)
        return -1;

    if (file->remaining == 0)
        return 0;

    fat32_fs_t *fs = file->fs;

    if (file->sector_in_cluster >= fs->sectors_per_cluster)
    {
        const uint32_t next = fat32_next_cluster(fs, file->cluster);
        if (next < 2 || next >= 0x0ffffff8)
            return -2;
        file->cluster           = next;
        file->sector_in_cluster = 0;
    }

    const uint32_t first_data_sector = fs->start_sector
                                     + fs->num_reserved_sectors
                                     + fs->num_fats * fs->fat_size;
    const uint32_t sector = first_data_sector
                          + (file->cluster - 2) * fs->sectors_per_cluster
                          + file->sector_in_cluster;

    sd_read(sector);
    while (sd_busy());
    if (sd_err())
        return -3;

    const unsigned n = file->remaining < 512 ? file->remaining : 512;
    for (unsigned i = 0; i < n; ++i)
        dst[i] = SD_BUF[i];

    file->sector_in_cluster++;
    file->remaining -= n;

    return (int)n;
}
