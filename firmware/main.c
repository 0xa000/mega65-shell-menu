#include <stddef.h>
#include <stdint.h>

#include "fat32.h"
#include "flash.h"
#include "mhexes.h"
#include "qspi.h"
#include "shell_desc.h"

/*
 * Boot menu: lists loadable cores from two sources —
 *
 *   QSPI flash  full .cor images in 4 MB slots (slot 0 = shell), booted
 *               via IPROG warm-boot (pending the shell doorbell)
 *   SD card     *.BIN partials streamed through the shell's descriptor
 *               loader into the ICAP (replaces this RM), and *.COR files
 *               that can be flashed into a slot (ENTER on the file)
 *
 * 'E' on a flash slot erases it. Flash operations show the megaflash-style
 * staged progress bar (erase/program/verify) with border flashing.
 *
 * Memory map (GPIO bank):
 *   0x80000000  LED register  bit[0]=power_led (led0), bit[1]=drive_led (led1)
 *   0x80000004  GPIO input    bit[0]=kb_restore_n (active-low button)
 *
 * The shell inverts active-low for led0/led1, so writing 1 lights the LED.
 */

#define LED_REG (*(volatile unsigned int *)0x80000000u)
#define BTN_REG (*(volatile unsigned int *)0x80000004u)

#define MAX_NUM_FILES 10
#define MAX_ENTRIES   (MAX_NUM_FILES + FLASH_MAX_SLOTS)

#define ROW_DIAG 23
#define ROW_MSG  24

typedef struct {
    char     label[40];
    uint8_t  is_flash;      /* 1 = flash slot, 0 = SD file */
    uint8_t  bootable;      /* flash: slot holds a .cor / SD: .BIN partial */
    uint8_t  is_cor;        /* SD: .COR file, flashable into a slot */
    uint8_t  slot;
    uint32_t first_cluster; /* SD only */
    uint32_t size;          /* SD only */
} entry_t;

static char *append(char *p, const char *s)
{
    while (*s)
        *p++ = *s++;
    return p;
}

/* Read the 512-byte header at the slot base and label the entry with the
 * core name, "(empty)" (erased flash) or "(no core header)". */
static void scan_flash_slot(entry_t *e, unsigned slot)
{
    e->is_flash = 1;
    e->bootable = 0;
    e->is_cor   = 0;
    e->slot     = (uint8_t)slot;

    char *p = e->label;

    /* An action strobed while the controller is busy is silently dropped —
     * in a baked-firmware build the CPU can get here while the reset-time
     * auto-init is still running, so wait it out before strobing the read. */
    unsigned timeout = 1000000;
    while (qspi_busy() && --timeout) {}

    qspi_read(slot * flash_slot_size);
    while (qspi_busy() && --timeout) {}

    volatile unsigned char *h = (volatile unsigned char *)QSPI_BUF;

    if (!timeout || qspi_err() || qspi_uninit_err()) {
        p = append(p, "(read error)");
    } else {
        int is_cor = 1;
        for (unsigned i = 0; i < sizeof cor_magic; ++i)
            if (h[COREHDR_MAGIC + i] != (unsigned char)cor_magic[i]) {
                is_cor = 0;
                break;
            }

        if (is_cor) {
            unsigned n = 32;
            while (n && (h[COREHDR_NAME + n - 1] == ' ' ||
                         h[COREHDR_NAME + n - 1] == '\0'))
                n--;
            for (unsigned i = 0; i < n; ++i) {
                unsigned char c = h[COREHDR_NAME + i];
                *p++ = (c >= 0x20 && c < 0x7f) ? (char)c : ' ';
            }
            e->bootable = 1;
        } else if (h[0] == 0xff) {
            p = append(p, "(empty)");
        } else {
            p = append(p, "(no core header)");
        }
    }
    *p = '\0';
}

/* Flash slots at rows 2.., SD entries below them after one blank row. */
static unsigned entry_row(unsigned idx, unsigned num_flash)
{
    return (idx < num_flash) ? 2 + idx : 3 + idx;
}

/* Source icons in the chargen ROM (custom glyphs at otherwise-unused
 * screencodes 0x1E/0x1F, see src/chargen_rom.vhd):
 *   SCR_CHIP   an IC/chip with pins  -> QSPI flash cores
 *   SCR_SDCARD a memory card         -> SD-card partials/cores           */
#define SCR_CHIP   0x1E
#define SCR_SDCARD 0x1F

static void draw_entry(entry_t *entries, unsigned idx, unsigned num_flash,
                       int selected)
{
    entry_t *e = &entries[idx];

    mhx_set_xy(0, entry_row(idx, num_flash));
    /* Persistent source icon in col 0 (keeps its colour when selected). */
    if (e->is_flash)
        mhx_putch(SCR_CHIP, MHX_A_LGREEN);
    else
        mhx_putch(SCR_SDCARD, MHX_A_LBLUE);

    /* Label from col 2, leaving col 1 as the gap. */
    mhx_write_xy(2, entry_row(idx, num_flash), e->label,
                 selected ? (MHX_A_WHITE | MHX_A_INVERT) : MHX_A_WHITE);
}

static void message(char *text)
{
    mhx_set_xy(0, ROW_MSG);
    mhx_write(text, MHX_A_WHITE);
}

/* Solid colour block: inverse space (all-bits-set glyph in the chargen ROM). */
#define SCR_BLOCK 0xA0

/* Title bar: the MEGA65 rainbow (dark red, orange, yellow, dark green,
 * light blue, purple) as six colour blocks, then the loader title. The
 * blocks (cols 0-5) plus the leading-space title exactly fill the 40 cols. */
static void draw_header(void)
{
    static const uint8_t rainbow[6] = {
        MHX_A_RED, MHX_A_ORANGE, MHX_A_YELLOW,
        MHX_A_GREEN, MHX_A_LBLUE, MHX_A_PURPLE,
    };

    mhx_set_xy(0, 0);
    for (unsigned i = 0; i < 6; ++i)
        mhx_putch(SCR_BLOCK, rainbow[i]);
    mhx_write(" MEGA65 core loader (experimental)", MHX_A_WHITE);
}

int main(void)
{
    VID_BG     = 0;
    VID_BORDER = 0;

    entry_t entries[MAX_ENTRIES];
    fat32_fs_t fs;

    flash_geometry_init();

    for (;;)   /* rebuilt after every flash operation */
    {
        VID_BORDER = 0;
        mhx_clearscreen(0x20, MHX_A_WHITE | MHX_A_FLIP);

        unsigned num_entries = 0;

        /* Slot 0 is the boot image (normally the shell + this menu); it is
         * listed so it can be flashed/erased for cold-boot experiments. */
        for (unsigned slot = 0; slot < flash_num_slots; ++slot)
            scan_flash_slot(&entries[num_entries++], slot);
        const unsigned num_flash = num_entries;

        int sd_ok = (fat32_auto_mount(&fs) == 0);
        if (sd_ok)
        {
            fat32_dir_t dir;
            if (fat32_opendir(&fs, "/", &dir) == 0)
            {
                fat32_dir_entry_t de;
                while (num_entries < num_flash + MAX_NUM_FILES)
                {
                    if (fat32_readdir(&dir, &de) != 1)
                        break;

                    const int is_bin = de.name[9] == 'B' && de.name[10] == 'I'
                                    && de.name[11] == 'N';
                    const int is_cor = de.name[9] == 'C' && de.name[10] == 'O'
                                    && de.name[11] == 'R';
                    if (!is_bin && !is_cor)
                        continue;

                    entry_t *e = &entries[num_entries];
                    e->is_flash      = 0;
                    e->bootable      = (uint8_t)is_bin;
                    e->is_cor        = (uint8_t)is_cor;
                    e->first_cluster = de.first_cluster;
                    e->size          = de.size;
                    for (unsigned i = 0; i < 12; ++i)
                        e->label[i] = de.name[i];
                    e->label[12] = '\0';
                    num_entries++;
                }
                fat32_closedir(&dir);
            }
        }

        mhx_clearscreen(0x20, MHX_A_WHITE | MHX_A_FLIP);

        draw_header();

        if (!sd_ok)
            message("no sd card / not fat32");

        /* QSPI bring-up diagnostic (row 23). */
        {
            unsigned int timeout = 1000000;
            while (qspi_busy() && --timeout) {}
            const unsigned int id = QSPI_ID;
            mhx_set_xy(0, ROW_DIAG);
            mhx_writef("qspi e%u u%u i%u id %02x %02x %02x %uMB",
                       qspi_err(), qspi_uninit_err(), qspi_internal_err(),
                       id & 0xff, (id >> 8) & 0xff, (id >> 16) & 0xff, id >> 24);
        }

        for (unsigned i = 0; i < num_entries; ++i)
            draw_entry(entries, i, num_flash, i == 0);

        unsigned int selected = 0;
        int rebuild = 0;

        while (!rebuild)
        {
            unsigned int new_selected = selected;

            mhx_getkeycode(0);
            entry_t *e = &entries[selected];

            switch (mhx_lastkey.code.key)
            {
            case 0x0d: // ENTER
                if (e->is_flash)
                {
                    if (e->bootable)
                    {
                        const int rc = shell_desc_boot_flash(
                            e->slot * flash_slot_size);
                        /* Only reached if the shell refused the descriptor:
                         * on success the whole FPGA reloads from flash. */
                        mhx_set_xy(0, ROW_MSG);
                        mhx_writef("flash boot refused: code %02x", rc);
                    }
                    else
                        message("no core in this slot");
                }
                else if (e->is_cor)
                {
                    if (!sd_ok)
                        break;
                    mhx_set_xy(0, ROW_MSG);
                    mhx_writef("flash to slot? (%c-%c, other cancels)",
                               flash_slot0_locked ? '1' : '0',
                               (char)('0' + flash_num_slots - 1));
                    mhx_getkeycode(0);
                    const uint8_t k = mhx_lastkey.code.key;
                    if (k == '0')
                    {
                        if (flash_slot0_locked)
                        {
                            message("slot 0 is the factory core - locked");
                            break;
                        }
                        message("slot 0 is the boot image! 0 = confirm");
                        mhx_getkeycode(0);
                        if (mhx_lastkey.code.key != '0')
                        {
                            message("cancelled                        ");
                            break;
                        }
                    }
                    if (k >= '0' && k < '0' + flash_num_slots)
                    {
                        const int rc = flash_write_cor(&fs, e->first_cluster,
                                                       e->size, k - '0');
                        if (rc == 0)
                            message("done - press a key");
                        else
                        {
                            mhx_set_xy(0, ROW_MSG);
                            mhx_writef("flash failed: code %d - press a key",
                                       rc);
                        }
                        mhx_getkeycode(0);
                        rebuild = 1;
                    }
                    else
                        message("cancelled");
                }
                else
                {
                    const int rc = shell_desc_load_file(fs.partition + 1,
                                                        e->first_cluster,
                                                        e->size);
                    /* Only reached if the load failed BEFORE bitstream data
                     * hit the ICAP (no card, bad file, ...): this core is
                     * still alive. On success we are reconfigured away
                     * mid-call. */
                    mhx_set_xy(0, ROW_MSG);
                    mhx_writef("load failed: code %02x", rc);
                }
                break;

            case 'E': case 'e': // erase flash slot
                if (e->is_flash)
                {
                    if (e->slot == 0)
                    {
                        if (flash_slot0_locked)
                        {
                            message("slot 0 is the factory core - locked");
                            break;
                        }
                        message("slot 0 is the boot image! 0 = confirm");
                        mhx_getkeycode(0);
                        if (mhx_lastkey.code.key != '0')
                        {
                            message("cancelled                        ");
                            break;
                        }
                    }
                    const int rc = flash_erase_slot(e->slot);
                    if (rc == 0)
                        message("slot erased - press a key");
                    else
                    {
                        mhx_set_xy(0, ROW_MSG);
                        mhx_writef("erase failed: code %d - press a key", rc);
                    }
                    mhx_getkeycode(0);
                    rebuild = 1;
                }
                break;

            case 0x1d: // CRSR-RIGHT
            case 0x11: // CRSR-DOWN
                new_selected++;
                if (new_selected >= num_entries)
                    new_selected = 0;
                break;

            case 0x9d: // CRSR-LEFT
            case 0x91: // CRSR-UP
                if (new_selected == 0)
                    new_selected = num_entries - 1;
                else
                    new_selected--;
                break;

            default:
                break;
            }

            if (new_selected != selected)
            {
                draw_entry(entries, selected, num_flash, 0);
                draw_entry(entries, new_selected, num_flash, 1);
                selected = new_selected;
            }
        }
    }

    return 0;
}
