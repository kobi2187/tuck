/* C twin of isr_shim.d: the ISR-safe single-word handoff, and PRIMASK. A
 * hosted build has no interrupts to mask. */
#include "tuck_shim.h"

enum { SLOTS = 16 };
static volatile int32_t value[SLOTS];
static volatile bool pending[SLOTS];
static volatile uint32_t overrun[SLOTS];
#ifdef TUCK_METAL
unsigned tuck_irq_masked(void);
#define barrier() tuck_dmb()
#else
#define barrier() ((void)0)
#endif

void tuck_isrPost(tk_int slot, tk_int v) {
  if (slot < 0 || slot >= SLOTS) return;
  if (pending[slot]) { overrun[slot]++; return; }
  value[slot] = (int32_t)v;
  barrier();
  pending[slot] = true;
}
tk_int tuck_isrTake(tk_int slot) {
  int32_t v;
  if (slot < 0 || slot >= SLOTS || !pending[slot]) return 0;
  v = value[slot];
  barrier();
  pending[slot] = false;
  return v;
}
tk_int tuck_isrOverruns(tk_int slot) { return slot < 0 || slot >= SLOTS ? 0 : (tk_int)overrun[slot]; }
bool tuck_irqMasked(void) {
#ifdef TUCK_METAL
  return tuck_irq_masked() != 0;
#else
  return false;
#endif
}
