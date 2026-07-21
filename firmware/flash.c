#include "flash.h"
#include "mhexes.h"
#include "progress.h"
#include "qspi.h"
#include "screen.h"

const char cor_magic[16] = {
    'M','E','G','A','6','5','B','I','T','S','T','R','E','A','M','0'
};

unsigned flash_slot_mb     = 4;
unsigned flash_num_slots   = 4;
uint32_t flash_slot_size   = 0x400000u;
unsigned flash_slot0_locked = 0;

void flash_geometry_init(void)
{
    unsigned timeout = 10000000;
    while (qspi_busy() && --timeout) {}

    /* JEDEC device byte 0x60 = L-series (Wukong, 4 MB slots); the S-series
     * chips on MEGA65 boards follow the megaflash 8 MB slot convention. */
    const unsigned id = QSPI_ID;
    const unsigned size_mb = id >> 24;
    if (!timeout || !size_mb)
        return;   /* init failed/rejected: keep the defaults for display */

    const int l_series = (((id >> 8) & 0xff) == 0x60);
    flash_slot_mb      = l_series ? 4 : 8;
    flash_slot0_locked = !l_series;
    flash_slot_size    = (uint32_t)flash_slot_mb << 20;
    flash_num_slots    = size_mb / flash_slot_mb;
    if (flash_num_slots > FLASH_MAX_SLOTS)
        flash_num_slots = FLASH_MAX_SLOTS;
}

#define PRG_YPOS 17   /* progress window at rows 17..20 */

/* Wait out the controller; returns 0 iff the action completed clean. */
static int qspi_wait(void)
{
    unsigned timeout = 10000000;
    while (qspi_busy() && --timeout) {}
    return (timeout && !qspi_err()) ? 0 : -1;
}

static void flash_fail(void)
{
    VID_BORDER = PRG_C_ERROR;
    prg_set_area(0, flash_slot_mb * 16, 'E' | MHX_A_INVERT, PRG_C_ERROR);
}

/* Top-down erase pass over the whole slot, border flashing light red per
 * block like megaflash. Uses the largest erase the chip supports: 256 KB
 * on uniform-sector S-series chips (the S25FL512S knows nothing smaller),
 * 64 KB otherwise. */
static int erase_pass(unsigned slot)
{
    prg_start(PRG_DIR_DOWN, '*' | MHX_A_INVERT, PRG_C_ERASE,
              " Erasing Slot ", MHX_A_WHITE);

    const int use_256k = (qspi_erase_support() & QSPI_ERASE_SUP_256K) != 0;
    const uint32_t blk = use_256k ? 0x40000u : 0x10000u;

    for (uint32_t rel = flash_slot_size; rel; )
    {
        rel -= blk;

        VID_BORDER = PRG_C_ERASE;
        if (use_256k)
            qspi_erase_256k(slot * flash_slot_size + rel);
        else
            qspi_erase_64k(slot * flash_slot_size + rel);
        const int rc = qspi_wait();
        VID_BORDER = 0;
        if (rc)
            return -1;

        prg_update(rel);
    }
    return 0;
}

/* Stream the file once, 512 bytes at a time, and run `action` (program or
 * verify) against the corresponding flash sector. The final partial sector
 * is padded with 0xff — identical to erased flash, so programming it is a
 * no-op for those bytes and verify still matches. */
static int stream_pass(fat32_fs_t *fs, uint32_t first_cluster, uint32_t size,
                       unsigned slot, void (*action)(unsigned int),
                       uint8_t border_color)
{
    fat32_file_t f;
    if (fat32_open(fs, first_cluster, size, &f))
        return -1;

    uint32_t buf[128];

    for (uint32_t off = 0; off < size; off += 512)
    {
        const int n = fat32_read_sector(&f, (uint8_t *)buf);
        if (n <= 0)
            return -2;
        for (unsigned i = n; i < 512; ++i)
            ((uint8_t *)buf)[i] = 0xff;

        for (unsigned i = 0; i < 128; ++i)
            QSPI_BUF[i] = buf[i];

        VID_BORDER = border_color;
        action(slot * flash_slot_size + off);
        const int rc = qspi_wait();
        VID_BORDER = 0;
        if (rc)
            return -3;

        prg_update(off + 512);
    }
    return 0;
}

static void qspi_action_program(unsigned int addr) { qspi_program(addr); }
static void qspi_action_verify(unsigned int addr)  { qspi_verify(addr); }

int flash_erase_slot(unsigned slot)
{
    if (slot >= flash_num_slots || (slot == 0 && flash_slot0_locked))
        return -1;

    prg_init(flash_slot_mb, PRG_YPOS, '-', " Erase Slot ", MHX_A_WHITE);

    if (erase_pass(slot)) {
        flash_fail();
        return -2;
    }

    prg_set_area(0, flash_slot_mb * 16, '*' | MHX_A_INVERT, PRG_C_DONE);
    return 0;
}

int flash_write_cor(fat32_fs_t *fs, uint32_t first_cluster, uint32_t size,
                    unsigned slot)
{
    if (slot >= flash_num_slots || (slot == 0 && flash_slot0_locked))
        return -1;
    if (size <= 512 || size > flash_slot_size)
        return -10;

    /* Peek the first sector: only accept .cor images. */
    {
        fat32_file_t f;
        uint8_t hdr[512];
        if (fat32_open(fs, first_cluster, size, &f) ||
            fat32_read_sector(&f, hdr) != 512)
            return -11;
        for (unsigned i = 0; i < sizeof cor_magic; ++i)
            if (hdr[COREHDR_MAGIC + i] != (uint8_t)cor_magic[i])
                return -11;
    }

    prg_init(flash_slot_mb, PRG_YPOS, '-', " Flash Core ", MHX_A_WHITE);

    if (erase_pass(slot)) {
        flash_fail();
        return -12;
    }

    prg_start(PRG_DIR_UP, 'P' | MHX_A_INVERT, PRG_C_WRITE,
              " Writing Core ", MHX_A_WHITE);
    if (stream_pass(fs, first_cluster, size, slot,
                    qspi_action_program, PRG_C_WRITE)) {
        flash_fail();
        return -20;
    }

    prg_start(PRG_DIR_UP, 'V' | MHX_A_INVERT, PRG_C_VERIFY,
              " Verifying Core ", MHX_A_WHITE);
    if (stream_pass(fs, first_cluster, size, slot,
                    qspi_action_verify, PRG_C_VERIFY)) {
        flash_fail();
        return -30;
    }

    prg_set_area(0, flash_slot_mb * 16, '*' | MHX_A_INVERT, PRG_C_DONE);
    return 0;
}
