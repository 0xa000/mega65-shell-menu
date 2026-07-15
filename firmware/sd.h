/*
 * sd.h — memory-mapped interface to the sd_spi_ctrl hardware block.
 *
 * Memory map:
 *   0x8000_0100  SD_CTRL  read  : bits [2:0] = {sdhc, err, busy}
 *                         write : 1 = start sector read, 2 = re-init
 *   0x8000_0104  SD_ADDR  r/w   : 32-bit sector number
 *   0x8000_0200..0x8000_03FC  sector buffer (128 × uint32_t, little-endian)
 *
 * Typical read sequence:
 *   while (sd_busy()) {}         // wait for init
 *   sd_read(sector_number);
 *   while (sd_busy()) {}
 *   uint32_t *buf = SD_BUF;     // 512 bytes ready
 *
 * On error: SD_CTRL bits [1] = err, [0] = busy.
 *   Write 2 to SD_CTRL to trigger re-init.
 */

#ifndef SD_H
#define SD_H

#define SD_CTRL  (*(volatile unsigned int *)0x80000100u)
#define SD_ADDR  (*(volatile unsigned int *)0x80000104u)
#define SD_BUF   ((volatile unsigned char *)0x80000200u)

/* SD_CTRL read bits */
#define SD_BUSY  (1u << 0)
#define SD_ERR   (1u << 1)
#define SD_SDHC  (1u << 2)

static inline int sd_busy(void) { return (SD_CTRL & SD_BUSY) != 0; }
static inline int sd_err(void)  { return (SD_CTRL & SD_ERR)  != 0; }
static inline int sd_sdhc(void) { return (SD_CTRL & SD_SDHC) != 0; }

/* Kick a sector read; poll sd_busy() until it clears, then read SD_BUF[0..127]. */
static inline void sd_read(unsigned sector)
{
    SD_ADDR = sector;
    SD_CTRL = 1u;
}

/* Re-initialise the SD card (e.g., after insertion or error). */
static inline void sd_reinit(void) { SD_CTRL = 2u; }

#endif /* SD_H */
