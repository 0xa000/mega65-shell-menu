.section .text.start, "ax", @progbits
.global _start
_start:
    li   sp, 0x10000       /* top of 64 KB BRAM */
    call main
_hang:
    j    _hang
