#ifndef FAT32
#define FAT32

#include <stdint.h>

typedef struct fat32_fs_s
{
    uint8_t partition;
    uint32_t start_sector;
    uint16_t bytes_per_sector;
    uint8_t  sectors_per_cluster;
    uint16_t num_reserved_sectors;
    uint8_t  num_fats;
    uint32_t fat_size;
    uint32_t root_cluster;
    // uint32_t current_cluster;
    // uint32_t sector_in_cluster;
    // uint16_t entry_in_sector;
    // uint8_t sector_buffer[512];
    // bool sector_loaded;
} fat32_fs_t;

typedef struct fat32_dir_s
{
    fat32_fs_t *fs;
    uint32_t current_cluster;
    uint32_t sector_in_cluster;
    uint16_t entry_in_sector;
    uint8_t sector_buffer[512];
    bool sector_loaded;
} fat32_dir_t;

typedef struct fat32_dir_entry_s
{
    char name[256];
    uint32_t size;
    uint32_t first_cluster;
    uint8_t attributes;
} fat32_dir_entry_t;

int fat32_auto_mount(fat32_fs_t * fs);

int fat32_mount(fat32_fs_t * fs, unsigned int patition);

int fat32_opendir(fat32_fs_t * fs, const char *path, fat32_dir_t * dir);

int fat32_readdir(fat32_dir_t * dir, fat32_dir_entry_t * entry);
// returns 1 if an entry was read
// returns 0 at end of directory
// returns <0 on error

void fat32_closedir(fat32_dir_t * dir);

typedef struct fat32_file_s
{
    fat32_fs_t *fs;
    uint32_t cluster;
    uint32_t sector_in_cluster;
    uint32_t remaining;
} fat32_file_t;

int fat32_open(fat32_fs_t * fs, uint32_t first_cluster, uint32_t size,
               fat32_file_t * file);

int fat32_read_sector(fat32_file_t * file, uint8_t * dst);
// reads the next 512-byte sector of the file into dst
// returns the number of file bytes in dst (512, or less for the final
// sector — the tail of dst is NOT cleared), 0 at end of file, <0 on error

void fat32_print_partition_table(void);

#endif // FAT32
