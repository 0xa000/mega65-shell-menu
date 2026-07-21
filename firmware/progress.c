#include "progress.h"

/*
 * Layout per line (38 cols inside a mhx_draw_rect frame):
 *   "0M " + 8 chars '.' 8 chars '.' 8 chars '.' 8 chars
 * One char = 64 KB, one line = 2 MB. Sub-64KB progress uses the
 * megaflash quarter-block screencodes; the last entry of the up-set
 * (resp. first of the down-set) is the configurable filled-block code.
 */

static uint8_t  prg_top = 0xff;   /* 0xff = no window drawn */
static uint8_t  prg_lines;
static uint16_t prg_mask;         /* highest valid 64 KB block index */
static uint16_t prg_last;         /* last drawn position in 16 KB units */
static uint8_t  prg_attr;
static uint8_t  prg_dir;

static uint8_t prg_code_up[4] = { 0x7e, 0x61, 0x6c | 0x80, 0xa0 };
static uint8_t prg_code_dn[4] = { 0xa0, 0x7b | 0x80, 0x61 | 0x80, 0x7c };
static uint8_t *prg_code_cur = prg_code_up;

static void prg_set_block(uint16_t pos, uint8_t code, uint8_t attr)
{
    if (prg_top == 0xff || pos > prg_mask)
        return;
    mhx_set_xy(4 + (pos & 31) + ((pos & 31) >> 3), prg_top + (pos >> 5));
    mhx_putch_offset(0, code, attr);
}

void prg_init(uint8_t maxmb, uint8_t yp, uint8_t code, char *title, uint8_t attr)
{
    if (maxmb > 8)
        maxmb = 8;

    prg_mask  = ((uint16_t)maxmb << 4) - 1;
    prg_lines = (maxmb >> 1) + (maxmb & 1);

    mhx_draw_rect(0, yp, 38, prg_lines, title, attr, 1);
    for (uint8_t i = 0; i < prg_lines; i++) {
        mhx_set_xy(1, yp + i + 1);
        mhx_writef("%XM ", i << 1);
        const uint8_t n = (i == prg_lines - 1 && (maxmb & 1)) ? 16 : 32;
        for (uint8_t j = 0; j < n; j++) {
            if (j && !(j & 0b111))
                mhx_putch_offset(0, '.', attr);
            mhx_putch_offset(0, code, attr);
        }
    }
    prg_top = yp + 1;
}

void prg_start(uint8_t direction, uint8_t full_code, uint8_t attr,
               char *title, uint8_t title_attr)
{
    if (prg_top == 0xff)
        return;

    mhx_draw_rect(0, prg_top - 1, 38, prg_lines, title, title_attr, 0);

    prg_dir = direction;
    prg_code_cur = (direction == PRG_DIR_UP) ? prg_code_up : prg_code_dn;
    prg_code_up[3] = prg_code_dn[0] = full_code;
    prg_attr = attr & 0x7f;   /* invert lives in the screencode, not here */
    prg_last = 0xffff;
}

void prg_update(uint32_t addr)
{
    addr = (addr >> 14) & 0x1ff;   /* 16 KB units */
    if (prg_last != (uint16_t)addr) {
        prg_last = (uint16_t)addr;
        prg_set_block(prg_last >> 2, prg_code_cur[prg_last & 0x3], prg_attr);
    }
}

void prg_set_area(uint16_t start, uint16_t num, uint8_t code, uint8_t attr)
{
    while (num && start <= prg_mask) {
        prg_set_block(start++, code, attr);
        num--;
    }
}
