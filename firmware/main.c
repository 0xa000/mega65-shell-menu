/*
 * LED blink test for the PicoRV32 RM running on sys_clk (100 MHz).
 *
 * Memory map:
 *   0x80000000  LED register  bit[0]=power_led (led0), bit[1]=drive_led (led1)
 *   0x80000004  GPIO input    bit[0]=kb_restore_n (active-low button)
 *
 * The shell inverts active-low for led0/led1, so writing 1 lights the LED.
 * drive_led (bit 1) is held on to prove the CPU is running; power_led
 * (bit 0) blinks at roughly 1 Hz.
 */

#define LED_REG (*(volatile unsigned int *)0x80000000u)
#define BTN_REG (*(volatile unsigned int *)0x80000004u)

/* At 100 MHz, PicoRV32 + 1-cycle BRAM: the compiled delay loop is 3 compressed
 * instructions × 2 cycles/fetch = 6 cycles per iteration.
 * delay(6000000) ≈ 36 M cycles = 0.36 s per toggle → ~1.4 Hz blink.
 * Adjust DELAY_TICKS if the observed rate differs. */
#define DELAY_TICKS 6000000u

#include <stddef.h>

#include "fat32.h"
#include "mhexes.h"
// #include "screen.h"

static void delay(unsigned n)
{
    while (n--)
        __asm__ volatile ("nop");
}

int main(void)
{
    mhx_clearscreen(0x20, MHX_A_WHITE | MHX_A_FLIP);

    VID_BG     = 6;
    VID_BORDER = 14;
    VID_TEXT   = 14;

    // fat32_print_partition_table();
    fat32_fs_t fs;
    if (fat32_mount(&fs, 0) == 0)
    {
        mhx_set_xy(0, 20);
        mhx_press_any_key(0, 0);
        mhx_clearscreen(0x20, MHX_A_WHITE | MHX_A_FLIP);

        fat32_dir_t dir;
        if (fat32_opendir(&fs, "/", &dir) == 0)
        {
            fat32_dir_entry_t entry;

            unsigned int i = 0;
            while (i < 25)
            {
                if (fat32_readdir(&dir, &entry) == 1)
                {
                    mhx_set_xy(0, i);
                    mhx_writef("%2u %3u %10u %s", i + 1, entry.attributes, entry.size, entry.name);
                }
                else
                {
                    break;
                }
                i++;
            }
        }
    }

    unsigned state = 0;
    for (;;) {
        /* bit 1 (drive_led) always on; bit 0 (power_led) toggles */
        LED_REG = (state & 1u) | 2u;
        delay(DELAY_TICKS);
        state++;
    }

    return 0;
}
