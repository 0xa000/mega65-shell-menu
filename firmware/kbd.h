/*
 * kbd.h — memory-mapped interface to the kbd_ctrl hardware block
 *         (real C64 keyboard on the Wukong's J12 header).
 *
 * Memory map:
 *   0x8000_0080  KBD_ASCII     read : ASCII of oldest event, 0 = queue empty
 *                              write: pop one event (any value)
 *   0x8000_0084  KBD_MOD       read : modifiers held at the head event
 *   0x8000_0088  KBD_MOD_LIVE  read : current (debounced) modifier state
 *   0x8000_008C  KBD_COL       r/w  : matrix column select, 0..8
 *   0x8000_0090  KBD_ROWS      read : rows of selected column, bit N = row N,
 *                                     active low: 0 = pressed, C64/CIA style
 *                                     (column 8 always reads 0xFF — no keys)
 *
 * Note the asymmetry: KBD_ROWS is active low, the modifier registers are
 * active high (bit set = modifier held).
 *
 * ASCII values follow the MEGA65 keyboard spec (matrix_to_ascii tables):
 * e.g. RETURN = 0x0D, cursor down/up/right/left = 0x11/0x91/0x1D/0x9D,
 * F1..F14 = 0xF1.., RUN/STOP = 0x03, RESTORE types HELP = 0x1F.
 */

#ifndef KBD_H
#define KBD_H

#define KBD_ASCII    (*(volatile unsigned int *)0x80000080u)
#define KBD_MOD      (*(volatile unsigned int *)0x80000084u)
#define KBD_MOD_LIVE (*(volatile unsigned int *)0x80000088u)
#define KBD_COL      (*(volatile unsigned int *)0x8000008Cu)
#define KBD_ROWS     (*(volatile unsigned int *)0x80000090u)

/* KBD_MOD / KBD_MOD_LIVE bits */
#define KBD_MOD_LSHIFT (1u << 0)
#define KBD_MOD_RSHIFT (1u << 1)
#define KBD_MOD_CTRL   (1u << 2)
#define KBD_MOD_CBM    (1u << 3)
#define KBD_MOD_ALT    (1u << 4)   /* synthesized: both shifts held */

/*
 * Fetch one typing event.  Returns the ASCII code (0 = no key waiting);
 * if mod is non-NULL it receives the modifier state at the time of the
 * key press.  KBD_MOD must be read before the pop — the two registers
 * are queues kept in lock-step.
 */
static inline int kbd_getkey(unsigned *mod)
{
    unsigned a = KBD_ASCII;
    if (!a)
        return 0;
    if (mod)
        *mod = KBD_MOD;
    KBD_ASCII = 1u;   /* pop */
    return (int)a;
}

/* Current (debounced) modifier state, independent of the queue. */
static inline unsigned kbd_mods(void) { return KBD_MOD_LIVE; }

/* Raw matrix window: current rows of column 0..8, 0 = key pressed. */
static inline unsigned kbd_rows(unsigned col)
{
    KBD_COL = col;
    return KBD_ROWS;
}

#endif /* KBD_H */
