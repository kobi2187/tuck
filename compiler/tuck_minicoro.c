/* The one translation unit that holds minicoro, a header-only library. */
#define MCO_USE_VMEM_ALLOCATOR
#define MINICORO_IMPL
#include "vendor/minicoro/minicoro.h"

/* Can this C compiler's program switch stacks? Under FTLC a function pointer is
 * no address, so the assembly above would jump nowhere (compiler/ftlc.nim). */
int tuck_switches_stacks(void) {
#ifdef __FTLC__
  return 0;
#else
  return 1;
#endif
}
