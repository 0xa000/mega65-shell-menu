/*
 * shell_desc.h — request a core switch from the static shell.
 *
 * The shell owns an SD sector engine + FAT32 chain walker (hw-verified in
 * m65-shell-poc stages A2/B); this interface hands it a load descriptor:
 * the shell then re-initialises the card, self-mounts, follows the file's
 * cluster chain and streams it into the ICAP — replacing THIS core.
 *
 * Memory map (GPIO bank):
 *   0x8000_0010  DESC_CTRL      write any = GO
 *                               read: [0] busy, [1] err, [15:8] diag code
 *   0x8000_0014  DESC_MODE_PART [7:4] mode 0=raw LBA / 1=FAT32 chain
 *                               [3:0] partition 0=auto / 1..4=MBR slot
 *   0x8000_0018  DESC_START     raw LBA or start cluster
 *   0x8000_001C  DESC_LEN       byte count
 *
 * Sequencing contract:
 *   - After GO, DO NOT touch the SD controller (the shell muxes the SD
 *     pins to its own engine for the duration of the load).
 *   - Card init + mount run BEFORE any bitstream byte reaches the ICAP:
 *     "ordinary" failures (no card, not FAT32, bad cluster) come back as
 *     err + diag code while this core is still running — display and
 *     retry. Only once data actually streams is this core replaced;
 *     success is therefore never observed from here.
 *
 * Diag codes: >= 0x80 walker-level (0x80 MBR sig, 0x81 no partition,
 * 0x82 VBR invalid, 0x83 premature end-of-chain, 0x84 bad cluster,
 * 0x8F bad descriptor), below 0x80 = SD engine FSM state at failure
 * (see sd_sector.vhdl in the shell).
 *
 * Typical use with fat32.c:
 *   fat32_fs_t fs;  fat32_dir_entry_t e;
 *   fat32_auto_mount(&fs);          // or fat32_mount(&fs, slot-1)
 *   ... browse with fat32_readdir(), user picks e ...
 *   int rc = shell_desc_load_file(fs.partition + 1, e.first_cluster, e.size);
 *   // rc only returns on pre-stream failure; rc = diag code
 */

#ifndef SHELL_DESC_H
#define SHELL_DESC_H

#include <stdint.h>

#define DESC_CTRL      (*(volatile uint32_t *)0x80000010u)
#define DESC_MODE_PART (*(volatile uint32_t *)0x80000014u)
#define DESC_START     (*(volatile uint32_t *)0x80000018u)
#define DESC_LEN       (*(volatile uint32_t *)0x8000001Cu)

#define DESC_BUSY      (1u << 0)
#define DESC_ERR       (1u << 1)
#define DESC_DIAG(c)   (((c) >> 8) & 0xffu)

#define DESC_MODE_RAW   0x00u
#define DESC_MODE_CHAIN 0x10u
#define DESC_MODE_FLASH 0x20u   /* IPROG warm-boot from QSPI flash */

static inline int shell_desc_busy(void) { return (DESC_CTRL & DESC_BUSY) != 0; }

/* Fire a load descriptor. Returns only on pre-stream failure (diag code
 * > 0), or 0 if the load is streaming (in which case this core is about
 * to be replaced and the return value is academic). */
static inline int shell_desc_load(uint32_t mode_part, uint32_t start,
                                  uint32_t len)
{
    DESC_MODE_PART = mode_part;
    DESC_START     = start;
    DESC_LEN       = len;
    DESC_CTRL      = 1u;                 /* GO */

    /* Serializer + card init + mount take a while (~100 ms+); poll until
     * the busy window closes. If the stream started we never get past
     * this loop alive; if it ended with the RM intact, it failed.
     * Two consecutive idle reads: the serializer-done -> walker-busy
     * handover gap is a few cycles, shorter than one MMIO read, so a
     * single idle sample could land inside it — two in a row cannot. */
    for (;;) {
        if (!shell_desc_busy() && !shell_desc_busy())
            break;
    }

    uint32_t ctrl = DESC_CTRL;
    if (ctrl & DESC_ERR)
        return (int)DESC_DIAG(ctrl);
    return 0;
}

/* FAT32-chain load of a file found via fat32_readdir(): partition_slot is
 * 1-based (fs.partition + 1), or 0 for shell-side auto-select. */
static inline int shell_desc_load_file(unsigned partition_slot,
                                       uint32_t first_cluster, uint32_t size)
{
    return shell_desc_load(DESC_MODE_CHAIN | (partition_slot & 0x0fu),
                           first_cluster, size);
}

/* Boot the FULL bitstream at a QSPI flash byte address (slot base) via
 * IPROG warm-boot: the shell plays WBSTAR/IPROG into the ICAP and the
 * config engine reloads the whole FPGA from flash. On success this never
 * returns — the fabric (this core included) is replaced. A return means
 * the shell refused the descriptor (diag code, e.g. 0x8F). */
static inline int shell_desc_boot_flash(uint32_t flash_addr)
{
    return shell_desc_load(DESC_MODE_FLASH, flash_addr, 0);
}

#endif /* SHELL_DESC_H */
