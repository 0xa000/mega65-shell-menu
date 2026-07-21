/*
 * flash.h — QSPI flash slot operations with megaflash-style staged UI
 * (progress bar + border flash per stage; see progress.h for the theme).
 *
 * Wukong: 16 MB S25FL128L, A100T bitstream ~3.8 MB -> 4 MB slots.
 * Slot 0 holds the DFX shell (factory image); 1..3 are core slots.
 * Slots hold raw .cor images (megaflash conventions): 512-byte header
 * (magic at 0x00, name at 0x10) followed by the bitstream — the config
 * engine skips everything before the sync word, so a slot boots as-is.
 */

#ifndef FLASH_H
#define FLASH_H

#include <stdint.h>

#include "fat32.h"

#define FLASH_SLOT_SIZE  0x400000u
#define FLASH_SLOT_MB    4u
#define FLASH_NUM_SLOTS  4u

/* .cor header offsets (megaflash conventions, mf_selectcore.h) */
#define COREHDR_MAGIC 0x00u
#define COREHDR_NAME  0x10u

extern const char cor_magic[16];

/* Erase a whole slot (erase-only progress bar, top-down like megaflash).
 * Slot 0 (the boot image) is allowed — callers must confirm with the
 * user first. Returns 0 on success, <0 on error. */
int flash_erase_slot(unsigned slot);

/* Flash a .cor file from SD into a slot: erase, program, verify, each as
 * its own progress stage. Slot 0 (the boot image) is allowed — callers
 * must confirm with the user first. Returns 0 on success, <0 on error:
 *   -10 bad size  -11 not a .cor  -1x erase  -2x program  -3x verify */
int flash_write_cor(fat32_fs_t *fs, uint32_t first_cluster, uint32_t size,
                    unsigned slot);

#endif /* FLASH_H */
