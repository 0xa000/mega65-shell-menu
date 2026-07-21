/*
 * qspi.h — memory-mapped interface to the qspi_flash hardware block (S25FLxxxL).
 *
 * Memory map:
 *   0x8004_0000  QSPI_CTRL  read  : bits [3:0] = {internal_err, uninit_err, busy, error}
 *                           write : action byte (see QSPI_ACT_* below)
 *   0x8004_0004  QSPI_ADDR  r/w   : 32-bit flash block address (byte address)
 *   0x8004_0008  QSPI_ID    read  : [7:0] JEDEC manufacturer, [15:8]/[23:16]
 *                                   device ID bytes, [31:24] detected size (MB);
 *                                   valid even when init rejected the chip
 *   0x8004_000C  QSPI_REGS  read  : [7:0] SR1, [15:8] SR2, [23:16] CR1, [31:24] CR3
 *                                   (last values fetched by the controller)
 *   0x8004_0200..0x8004_03FC  sector buffer (128 × uint32_t, CPU r/w with byte-enables)
 *
 * Typical read sequence:
 *   qspi_init();                     // run once; blocks until flash is ready
 *   qspi_read(flash_byte_address);
 *   while (qspi_busy()) {}
 *   volatile unsigned int *buf = QSPI_BUF;  // 512 bytes ready
 *
 * Write/erase (512-byte program writes in two 256-byte halves):
 *   qspi_erase_4k(flash_byte_address);
 *   while (qspi_busy()) {}
 *   memcpy((void *)QSPI_BUF, src, 512);  // fill sector buffer
 *   qspi_program(flash_byte_address);
 *   while (qspi_busy()) {}
 *
 * Note: strobing an action while busy is silently ignored by the hardware.
 */

#ifndef QSPI_H
#define QSPI_H

#define QSPI_CTRL  (*(volatile unsigned int *)0x80040000u)
#define QSPI_ADDR  (*(volatile unsigned int *)0x80040004u)
#define QSPI_ID    (*(volatile unsigned int *)0x80040008u)
#define QSPI_REGS  (*(volatile unsigned int *)0x8004000Cu)
#define QSPI_BUF   ((volatile unsigned int *)0x80040200u)

/* QSPI_CTRL read bits */
#define QSPI_ERR           (1u << 0)
#define QSPI_BUSY          (1u << 1)
#define QSPI_UNINIT_ERR    (1u << 2)
#define QSPI_INTERNAL_ERR  (1u << 3)

/* Action bytes written to QSPI_CTRL */
#define QSPI_ACT_INIT       0x60u
#define QSPI_ACT_READ       0x61u
#define QSPI_ACT_VERIFY     0x62u
#define QSPI_ACT_PROGRAM    0x63u
#define QSPI_ACT_ERASE_4K   0x64u
#define QSPI_ACT_ERASE_32K  0x67u
#define QSPI_ACT_ERASE_64K  0x68u
#define QSPI_ACT_ERASE_256K 0x6Au

/* Erase-support mask, QSPI_CTRL bits [11:8] (S-series controller; reads 0
 * on the L-series controller, which supports 4K/32K/64K). */
#define QSPI_ERASE_SUP_4K    (1u << 0)
#define QSPI_ERASE_SUP_32K   (1u << 1)
#define QSPI_ERASE_SUP_64K   (1u << 2)
#define QSPI_ERASE_SUP_256K  (1u << 3)

static inline unsigned qspi_erase_support(void) { return (QSPI_CTRL >> 8) & 0xfu; }

static inline int qspi_busy(void)        { return (QSPI_CTRL & QSPI_BUSY)         != 0; }
static inline int qspi_err(void)         { return (QSPI_CTRL & QSPI_ERR)          != 0; }
static inline int qspi_uninit_err(void)  { return (QSPI_CTRL & QSPI_UNINIT_ERR)   != 0; }
static inline int qspi_internal_err(void){ return (QSPI_CTRL & QSPI_INTERNAL_ERR) != 0; }

/* Initialise and auto-detect the flash chip; blocks until complete. */
static inline void qspi_init(void)
{
    QSPI_CTRL = QSPI_ACT_INIT;
    while (qspi_busy()) {}
}

/* Trigger a 512-byte sector read from flash_addr into the sector buffer. */
static inline void qspi_read(unsigned int flash_addr)
{
    QSPI_ADDR = flash_addr;
    QSPI_CTRL = QSPI_ACT_READ;
}

/* Verify sector buffer contents against flash (sets error bit on mismatch). */
static inline void qspi_verify(unsigned int flash_addr)
{
    QSPI_ADDR = flash_addr;
    QSPI_CTRL = QSPI_ACT_VERIFY;
}

/* Program 512 bytes from sector buffer to flash_addr (two 256-byte pages). */
static inline void qspi_program(unsigned int flash_addr)
{
    QSPI_ADDR = flash_addr;
    QSPI_CTRL = QSPI_ACT_PROGRAM;
}

static inline void qspi_erase_4k(unsigned int flash_addr)
{
    QSPI_ADDR = flash_addr;
    QSPI_CTRL = QSPI_ACT_ERASE_4K;
}

static inline void qspi_erase_32k(unsigned int flash_addr)
{
    QSPI_ADDR = flash_addr;
    QSPI_CTRL = QSPI_ACT_ERASE_32K;
}

static inline void qspi_erase_64k(unsigned int flash_addr)
{
    QSPI_ADDR = flash_addr;
    QSPI_CTRL = QSPI_ACT_ERASE_64K;
}

static inline void qspi_erase_256k(unsigned int flash_addr)
{
    QSPI_ADDR = flash_addr;
    QSPI_CTRL = QSPI_ACT_ERASE_256K;
}

#endif /* QSPI_H */
