ENTRY(Reset_Handler)
/* STM32F103C8 (the Blue Pill): 64K flash at 0x08000000 (aliased at 0 when
   booting from flash, so the vector table is found at reset) and 20K SRAM.
   Linked at the real flash address, as an ST-Link flashes it; Renode loads
   the ELF there and is told the vector table's address. */
MEMORY
{
  FLASH (rx) : ORIGIN = 0x08000000, LENGTH = 64K
  RAM (rwx)  : ORIGIN = 0x20000000, LENGTH = 20K
}
/* Top of RAM: the vector table's initial SP (boards/common/startup_cortex_m.c).
   Derived from the MEMORY block, so it cannot disagree with the RAM size. */
_estack = ORIGIN(RAM) + LENGTH(RAM);
/* Bytes kept for the main stack below _estack; the heap ends there. */
_stack_reserve = 0x800;

SECTIONS
{
  /* .ARM.exidx (unwind tables, which --os:any emits) lives in .text, and
     .text ends word-aligned: .data's load image starts right after it and
     Reset_Handler copies it in whole words, which trap when unaligned. */
  .text : {
    KEEP(*(.isr_vector)) KEEP(*(.isr_vector_irqs)) *(.text*) *(.rodata*)
    *(.ARM.extab* .gnu.linkonce.armextab.*)
    /* libgcc's unwinder names the table's bounds; LDC's D objects carry
       .eh_frame (read by nothing on metal, kept so it is not an orphan). */
    __exidx_start = .; *(.ARM.exidx* .gnu.linkonce.armexidx.*) __exidx_end = .;
    KEEP(*(.eh_frame*))
    /* Odin's type table: built at compile time and never written, so it
       lives in flash (13 KB of it would not fit an 8 KB part's RAM). */
    *(.odinti*)
    . = ALIGN(4);
  } > FLASH
  /* 64 bytes of scratch at the start of RAM, 0x20000000..0x2000003F, kept
     out of .data/.bss. Test programs declare a `register` there when they
     need a word they can write and read back: peripheral space (0x40000000)
     is a real peripheral on every board, and an address in .bss is the
     program's own variables. */
  .scratch (NOLOAD) : { . = . + 64; } > RAM
  .data : AT (ADDR(.text) + SIZEOF(.text)) {
    _sdata = .;
    *(.data*)
    /* The thread-local block an Odin build's runtime keeps (one thread:
       __aeabi_read_tp in startup returns this block). */
    . = ALIGN(8);
    __tuck_tls_start = .;
    *(.tdata .tdata.*) *(.tbss .tbss.*)
    /* A GOT, if the toolchain emits one, is initialised with .data: QEMU's
       loaders do not all initialise RAM segments themselves. */
    *(.got) *(.got.plt)
    . = ALIGN(4);   /* Reset_Handler copies whole words up to _edata */
    _edata = .;
  } > RAM
  _sidata = LOADADDR(.data);
  .bss (NOLOAD) : {
    _sbss = .;
    *(.bss*)
    *(COMMON)
    . = ALIGN(4);   /* ...and zeroes whole words up to _ebss */
    _ebss = .;
  } > RAM
  . = ALIGN(8);
  _end = .;
  /* The heap: what picolibc's malloc (sbrk) hands out, for `Seq` and
     strings on metal. It runs from the end of .bss up to a fixed reserve
     below the initial SP; the stack grows down into that reserve. */
  __heap_start = _end;
  /* `buffer NAME: ... at ADDR` (tuck build passes the lowest start and the
     highest end of every such buffer as __tuck_at_low / __tuck_at_high;
     without one, the defaults below satisfy both checks): the
     heap ends below them, and a buffer may not overlap the program's data
     and bss or the stack reserve. */
  PROVIDE(__tuck_at_low = 0xFFFFFFFF);
  PROVIDE(__tuck_at_high = 0);
  __heap_end = MIN(_estack - _stack_reserve, __tuck_at_low);
  ASSERT(__tuck_at_low >= _end,
         "a `buffer ... at` address overlaps the program's data and bss")
  ASSERT(__tuck_at_high <= _estack - _stack_reserve,
         "a `buffer ... at` address overlaps the stack reserve")
  ASSERT(__heap_end > __heap_start, "no room left for a heap and the stack reserve")
}
