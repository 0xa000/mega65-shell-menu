#ifndef SCREEN_H
#define SCREEN_H

/*
 * 40×25 character screen RAM at 0x8002_0000, colour RAM at 0x8003_0000.
 *
 * Each screen cell is one byte (ASCII / chargen ROM index).
 * The chargen ROM is ASCII-compatible for printable characters (0x20..0x7E).
 *
 * Colour RAM mirrors the screen layout, one byte per cell:
 *   [3:0]  foreground colour (C64 palette index, see vdp.vhd)
 *   [7:4]  reserved for future attributes (stored, ignored by hardware)
 *
 * Layout: cells are stored left-to-right, top-to-bottom.
 * Cell address: SCRN_BASE[row * SCRN_COLS + col] (same index into COLOR_BASE).
 *
 * The hardware packs 4 cells per 32-bit word (byte lane 0 = leftmost).
 * Use byte stores (sb / char pointer writes) for individual cells.
 * Word stores (sw) write 4 consecutive cells at once.
 */

#define SCRN_COLS  40
#define SCRN_ROWS  25
#define SCRN_BASE  ((volatile unsigned char *)0x80020000u)
#define COLOR_BASE ((volatile unsigned char *)0x80030000u)

/*
 * Character-generator registers at 0x8006_0000 (see picosoc_top.vhd).
 *
 * VID_RASTER (read-only) is the current raster line, 0..749: it counts
 * straight through blanking, so 0..719 is the visible frame and >= 720
 * means vertical blanking.
 *
 * The colour registers hold C64 palette indices [7:0].  The per-cell
 * foreground colour comes from colour RAM (0x8006_000C, formerly VID_TEXT,
 * is reserved).
 */
#define VID_RASTER (*(volatile unsigned int *)0x80060000u)
#define VID_BG     (*(volatile unsigned int *)0x80060004u)
#define VID_BORDER (*(volatile unsigned int *)0x80060008u)

static inline void scrn_put(int row, int col, unsigned char ch)
{
    SCRN_BASE[row * SCRN_COLS + col] = ch;
}

static inline void scrn_clear(unsigned char fill)
{
    volatile unsigned char *p = SCRN_BASE;
    for (int i = 0; i < SCRN_ROWS * SCRN_COLS; i++)
        p[i] = fill;
}

static inline void scrn_puts(int row, int col, const char *s)
{
    while (*s && col < SCRN_COLS)
        scrn_put(row, col++, (unsigned char)*s++);
}

#endif /* SCREEN_H */
