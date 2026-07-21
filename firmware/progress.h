/*
 * progress.h — megaflash-style block progress bar (look & feel port).
 *
 * A titled 38-wide window showing one char per 64 KB of slot space
 * (32 chars + '.' separators per 2 MB line), with quarter-block chars
 * for sub-64KB progress. Stage colours match megaflash and are used
 * for both the bar and the border flash:
 *
 *   erase = light red, program = cyan, verify = yellow,
 *   done = white, error = red
 */

#ifndef PROGRESS_H
#define PROGRESS_H

#include <stdint.h>

#include "mhexes.h"

#define PRG_C_ERROR  MHX_A_RED
#define PRG_C_ERASE  MHX_A_LRED
#define PRG_C_VERIFY MHX_A_YELLOW
#define PRG_C_WRITE  MHX_A_CYAN
#define PRG_C_DONE   MHX_A_WHITE

#define PRG_DIR_UP   0x00
#define PRG_DIR_DOWN 0xff

/* Draw the progress window at line yp: maxmb MB of flash, all positions
 * filled with screencode `code`. */
void prg_init(uint8_t maxmb, uint8_t yp, uint8_t code, char *title, uint8_t attr);

/* Start a new pass over the existing bar (does not clear it): new title,
 * direction, filled-block screencode and colour. */
void prg_start(uint8_t direction, uint8_t full_code, uint8_t attr,
               char *title, uint8_t title_attr);

/* Advance the bar to `addr` (slot-relative byte offset). */
void prg_update(uint32_t addr);

/* Force `num` 64 KB blocks from block `start` to a screencode/colour. */
void prg_set_area(uint16_t start, uint16_t num, uint8_t code, uint8_t attr);

#endif /* PROGRESS_H */
