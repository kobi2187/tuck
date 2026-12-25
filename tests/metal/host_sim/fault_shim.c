/* C twin of fault_shim.nim: `tuck sim --fault:isr-drop` builds with
 * -DTuckFaultIsrDrop. */
#include "tuck_shim.h"

bool tuck_faultIsrDrop(void) {
#ifdef TuckFaultIsrDrop
  return true;
#else
  return false;
#endif
}
bool tuck_faultBitFlip(void) {
#ifdef TuckFaultBitFlip
  return true;
#else
  return false;
#endif
}
void tuck_faultWrite(void) {
  void (*volatile p)(void) = 0;
  p();
}
/* A precise fault: an unaligned 32-bit store, which the startup's
 * CCR.UNALIGN_TRP makes trap AT this instruction. In C it would be written as
 * four byte stores, which no address is wrong for. */
void tuck_preciseFaultStore(void) {
#ifdef TUCK_METAL
  __asm volatile("str %0, [%1]" :: "r"(0xdeadbeefu), "r"(0x40000001u) : "memory");
#endif
}
