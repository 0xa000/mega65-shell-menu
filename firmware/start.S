.section .text.start, "ax", @progbits
.global _start
_start:
    li   sp, 0x1000        /* top of 4 KB BRAM */
    call main
_hang:
    j    _hang
