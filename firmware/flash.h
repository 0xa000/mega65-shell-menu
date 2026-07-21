/*
 * flash.h — QSPI flash slot operations with megaflash-style staged UI
 * (progress bar + border flash per stage; see progress.h for the theme).
 *
 * Wukong: 16 MB S25FL128L (L-series), A100T bitstream ~3.8 MB -> 4 MB slots.
 * MEGA65 R6: 64 MB S25FL512S (S-series), 8 MB slots (megaflash convention).
 * Geometry is derived at runtime from the detected chip: L-series -> 4 MB
 * slots, S-series -> 8 MB; slot count = flash size / slot size.
 * Slot 0 holds the DFX shell (factory image); the rest are core slots.
 * Slots hold raw .cor images (megaflash conventions): 512-byte header
 * (magic at 0x00, name at 0x10) followed by the bitstream — the config
 * engine skips everything before the sync word, so a slot boots as-is.
 */

#ifndef FLASH_H
#define FLASH_H

#include <stdint.h>

#include "fat32.h"

#define FLASH_MAX_SLOTS  8u

/* Set by flash_geometry_init(); safe defaults (Wukong) until then. */
extern unsigned flash_slot_mb;    /* 4 (L-series) or 8 (S-series) */
extern unsigned flash_num_slots;  /* flash size / slot size, capped at max */
extern uint32_t flash_slot_size;  /* flash_slot_mb << 20 */
/* On MEGA65 boards (S-series flash) slot 0 holds the FACTORY core and a
 * botched write means JTAG-only recovery on someone else's machine — the
 * menu refuses to touch it. On the Wukong (L-series) slot 0 is our own
 * shell bake and stays writable for cold-boot testing. */
extern unsigned flash_slot0_locked;

/* Derive slot geometry from the detected flash chip (waits out a still-
 * running init). Call once at startup, before listing slots. */
void flash_geometry_init(void);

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
