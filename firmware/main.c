#include <stddef.h>

#include "fat32.h"
#include "mhexes.h"
#include "qspi.h"
#include "shell_desc.h"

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

// /* At 100 MHz, PicoRV32 + 1-cycle BRAM: the compiled delay loop is 3 compressed
//  * instructions × 2 cycles/fetch = 6 cycles per iteration.
//  * delay(6000000) ≈ 36 M cycles = 0.36 s per toggle → ~1.4 Hz blink.
//  * Adjust DELAY_TICKS if the observed rate differs. */
// #define DELAY_TICKS 6000000u

#define MAX_NUM_FILES 10

// static void delay(unsigned n)
// {
//     while (n--)
//         __asm__ volatile ("nop");
// }

int main(void)
{
    VID_BG     = 0;
    VID_BORDER = 6;

    mhx_clearscreen(0x20, MHX_A_WHITE | MHX_A_FLIP);

    unsigned int num_files = 0;
    fat32_dir_entry_t files[MAX_NUM_FILES];

    fat32_fs_t fs;
    if (fat32_auto_mount(&fs) == 0)
    {
        fat32_dir_t dir;
        if (fat32_opendir(&fs, "/", &dir) == 0)
        {
            unsigned int i = 0;
            while (i < MAX_NUM_FILES)
            {
                if (fat32_readdir(&dir, &files[i]) != 1)
                    break;
                if (files[i].name[9] != 'B' || files[i].name[10] != 'I' || files[i].name[11] != 'N')
                    continue;
                files[i].name[8] = '\0';
                i++;
            }
            num_files = i;
        }

        fat32_closedir(&dir);
    }

    mhx_clearscreen(0x20, MHX_A_WHITE | MHX_A_FLIP);

    mhx_set_xy(0, 0);
    mhx_write("MEGA65 core loader (experimental)", MHX_A_WHITE);

    /* QSPI bring-up diagnostic: the controller auto-inits at RM reset; show
     * the outcome plus the raw JEDEC ID (valid even if the chip was rejected).
     * Bounded wait in case a future action leaves the FSM polling forever. */
    {
        unsigned int timeout = 1000000;
        while (qspi_busy() && --timeout) {}
        const unsigned int id = QSPI_ID;
        mhx_set_xy(0, 23);
        mhx_writef("qspi e%u u%u i%u id %02x %02x %02x %uMB",
                   qspi_err(), qspi_uninit_err(), qspi_internal_err(),
                   id & 0xff, (id >> 8) & 0xff, (id >> 16) & 0xff, id >> 24);
    }


    for (unsigned i = 0; i < num_files; ++i)
    {
        mhx_set_xy(0, 2 + i);
        mhx_write(files[i].name, (i == 0) ? (MHX_A_WHITE | MHX_A_INVERT) : MHX_A_WHITE);
    }

    unsigned int selected = 0;
    for (;;)
    {
        unsigned int new_selected = selected;

        mhx_getkeycode(0);

        switch (mhx_lastkey.code.key)
        {
        case 0x0d: // ENTER
        {
            const int rc = shell_desc_load_file(fs.partition + 1,
                                                files[selected].first_cluster,
                                                files[selected].size);
            /* Only reached if the load failed BEFORE bitstream data hit
             * the ICAP (no card, bad file, ...): this core is still
             * alive. On success we are reconfigured away mid-call. */
            mhx_set_xy(0, 24);
            mhx_writef("load failed: code %02x", rc);
            break;
        }
        case 0x1d: // CRSR-RIGHT
        case 0x11: // CRSR-DOWN
          new_selected++;
          if (new_selected >= num_files)
            new_selected = 0;
          break;
        case 0x9d: // CRSR-LEFT
        case 0x91: // CRSR-UP
          if (new_selected == 0)
            new_selected = num_files - 1;
          else
            new_selected--;
          break;
        default:
          break;
        }

        if (new_selected != selected)
        {
            mhx_set_xy(0, 2 + selected);
            mhx_write(files[selected].name, MHX_A_WHITE);
            mhx_set_xy(0, 2 + new_selected);
            mhx_write(files[new_selected].name, MHX_A_WHITE | MHX_A_INVERT);
            selected = new_selected;
        }
    }

    // unsigned state = 0;
    // for (;;) {
    //     /* bit 1 (drive_led) always on; bit 0 (power_led) toggles */
    //     LED_REG = (state & 1u) | 2u;
    //     delay(DELAY_TICKS);
    //     state++;
    // }

    return 0;
}
