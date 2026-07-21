#include "flash.h"
#include "mhexes.h"
#include "progress.h"
#include "qspi.h"
#include "screen.h"

const char cor_magic[16] = {
    'M','E','G','A','6','5','B','I','T','S','T','R','E','A','M','0'
};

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
    prg_set_area(0, FLASH_SLOT_MB * 16, 'E' | MHX_A_INVERT, PRG_C_ERROR);
}

/* Top-down erase pass over the whole slot (64 KB blocks), border flashing
 * light red per block like megaflash. */
static int erase_pass(unsigned slot)
{
    prg_start(PRG_DIR_DOWN, '*' | MHX_A_INVERT, PRG_C_ERASE,
              " Erasing Slot ", MHX_A_WHITE);

    for (unsigned b = FLASH_SLOT_SIZE / 0x10000u; b-- > 0; )
    {
        const uint32_t rel = (uint32_t)b << 16;

        VID_BORDER = PRG_C_ERASE;
        qspi_erase_64k(slot * FLASH_SLOT_SIZE + rel);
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
        action(slot * FLASH_SLOT_SIZE + off);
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
    if (slot < 1 || slot >= FLASH_NUM_SLOTS)
        return -1;

    prg_init(FLASH_SLOT_MB, PRG_YPOS, '-', " Erase Slot ", MHX_A_WHITE);

    if (erase_pass(slot)) {
        flash_fail();
        return -2;
    }

    prg_set_area(0, FLASH_SLOT_MB * 16, '*' | MHX_A_INVERT, PRG_C_DONE);
    return 0;
}

int flash_write_cor(fat32_fs_t *fs, uint32_t first_cluster, uint32_t size,
                    unsigned slot)
{
    if (slot < 1 || slot >= FLASH_NUM_SLOTS)
        return -1;
    if (size <= 512 || size > FLASH_SLOT_SIZE)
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

    prg_init(FLASH_SLOT_MB, PRG_YPOS, '-', " Flash Core ", MHX_A_WHITE);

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

    prg_set_area(0, FLASH_SLOT_MB * 16, '*' | MHX_A_INVERT, PRG_C_DONE);
    return 0;
}
