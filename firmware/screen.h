#ifndef SCREEN_H
#define SCREEN_H

/*
 * 80×25 character screen RAM at 0x8002_0000.
 *
 * Each cell is one byte (ASCII / chargen ROM index).
 * The chargen ROM is ASCII-compatible for printable characters (0x20..0x7E).
 *
 * Layout: cells are stored left-to-right, top-to-bottom.
 * Cell address: SCRN_BASE[row * SCRN_COLS + col]
 *
 * The hardware packs 4 cells per 32-bit word (byte lane 0 = leftmost).
 * Use byte stores (sb / char pointer writes) for individual cells.
 * Word stores (sw) write 4 consecutive cells at once.
 */

#define SCRN_COLS  80
#define SCRN_ROWS  50
#define SCRN_BASE  ((volatile unsigned char *)0x80020000u)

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
