#include <stddef.h>
#include <stdint.h>

#include "fat32.h"
#include "mhexes.h"
#include "qspi.h"
#include "shell_desc.h"

/*
 * Boot menu: lists loadable cores from two sources —
 *
 *   SD card     *.BIN partials in the FAT32 root, streamed through the
 *               shell's descriptor loader into the ICAP (replaces this RM)
 *   QSPI flash  full .cor images in 4 MB slots, booted via IPROG warm-boot
 *               (pending the shell doorbell — see the megaflash branch plan)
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

/* Wukong: 16 MB S25FL128L, A100T bitstream ~3.8 MB -> 4 MB slots.
 * Slot 0 holds the DFX shell (factory image); 1..3 are core slots. */
#define FLASH_SLOT_SIZE  0x400000u
#define FLASH_NUM_SLOTS  4u

/* .cor header offsets (megaflash conventions, mf_selectcore.h) */
#define COREHDR_MAGIC 0x00u
#define COREHDR_NAME  0x10u

typedef struct {
    char     label[40];
    uint8_t  is_flash;      /* 1 = flash slot, 0 = SD partial */
    uint8_t  bootable;      /* flash only: slot holds a .cor image */
    uint8_t  slot;
    uint32_t first_cluster; /* SD only */
    uint32_t size;          /* SD only */
} entry_t;

static const char cor_magic[16] = {
    'M','E','G','A','6','5','B','I','T','S','T','R','E','A','M','0'
};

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
    e->slot     = (uint8_t)slot;

    char *p = e->label;
    *p++ = (char)('0' + slot);
    *p++ = ':';
    *p++ = ' ';

    /* An action strobed while the controller is busy is silently dropped —
     * in a baked-firmware build the CPU can get here while the reset-time
     * auto-init is still running, so wait it out before strobing the read. */
    unsigned timeout = 1000000;
    while (qspi_busy() && --timeout) {}

    qspi_read(slot * FLASH_SLOT_SIZE);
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

int main(void)
{
    VID_BG     = 0;
    VID_BORDER = 6;

    mhx_clearscreen(0x20, MHX_A_WHITE | MHX_A_FLIP);

    entry_t entries[MAX_NUM_FILES + FLASH_NUM_SLOTS - 1];
    unsigned num_entries = 0;

    for (unsigned slot = 1; slot < FLASH_NUM_SLOTS; ++slot)
        scan_flash_slot(&entries[num_entries++], slot);
    const unsigned num_flash = num_entries;

    fat32_fs_t fs;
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
                if (de.name[9] != 'B' || de.name[10] != 'I' || de.name[11] != 'N')
                    continue;

                entry_t *e = &entries[num_entries];
                e->is_flash      = 0;
                e->bootable      = 0;
                e->first_cluster = de.first_cluster;
                e->size          = de.size;
                for (unsigned i = 0; i < 8; ++i)
                    e->label[i] = de.name[i];
                e->label[8] = '\0';
                num_entries++;
            }
            fat32_closedir(&dir);
        }
    }

    mhx_clearscreen(0x20, MHX_A_WHITE | MHX_A_FLIP);

    mhx_set_xy(0, 0);
    mhx_write("MEGA65 core loader (experimental)", MHX_A_WHITE);

    if (!sd_ok)
    {
        mhx_set_xy(0, 24);
        mhx_write("no sd card / not fat32", MHX_A_WHITE);
    }

    /* QSPI bring-up diagnostic: the controller auto-inits at RM reset; show
     * the outcome plus the raw JEDEC ID (valid even if the chip was rejected). */
    {
        unsigned int timeout = 1000000;
        while (qspi_busy() && --timeout) {}
        const unsigned int id = QSPI_ID;
        mhx_set_xy(0, 23);
        mhx_writef("qspi e%u u%u i%u id %02x %02x %02x %uMB",
                   qspi_err(), qspi_uninit_err(), qspi_internal_err(),
                   id & 0xff, (id >> 8) & 0xff, (id >> 16) & 0xff, id >> 24);
    }

    for (unsigned i = 0; i < num_entries; ++i)
    {
        mhx_set_xy(0, entry_row(i, num_flash));
        mhx_write(entries[i].label,
                  (i == 0) ? (MHX_A_WHITE | MHX_A_INVERT) : MHX_A_WHITE);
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
            entry_t *e = &entries[selected];
            mhx_set_xy(0, 24);
            if (e->is_flash)
            {
                if (e->bootable)
                    mhx_write("flash boot: shell doorbell pending", MHX_A_WHITE);
                else
                    mhx_write("no core in this slot              ", MHX_A_WHITE);
            }
            else
            {
                const int rc = shell_desc_load_file(fs.partition + 1,
                                                    e->first_cluster, e->size);
                /* Only reached if the load failed BEFORE bitstream data hit
                 * the ICAP (no card, bad file, ...): this core is still
                 * alive. On success we are reconfigured away mid-call. */
                mhx_writef("load failed: code %02x", rc);
            }
            break;
        }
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
            mhx_set_xy(0, entry_row(selected, num_flash));
            mhx_write(entries[selected].label, MHX_A_WHITE);
            mhx_set_xy(0, entry_row(new_selected, num_flash));
            mhx_write(entries[new_selected].label, MHX_A_WHITE | MHX_A_INVERT);
            selected = new_selected;
        }
    }

    return 0;
}
