/* C twin of hal_shim.nim: the same words on a board's console and on the
 * host's stdout. */
#include "tuck_shim.h"

static void say(const char *s) { tk_str t = {(char *)s, (int64_t)strlen(s), 0}; tk_print(t); }
static void number(uint64_t v) { tk_str t = tk_uint_text(v); tk_print(t); tk_str_drop(&t); }

void tuck_ledOn(void) { say("LED ON\n"); }
void tuck_ledOff(void) { say("LED OFF\n"); }
void tuck_delayMs(tk_int ms) { (void)ms; }
uint32_t tuck_regRead(uint32_t a) { (void)a; return 0; }
bool tuck_buttonPressed(void) { return false; }
bool tuck_uartHasByte(void) { return false; }
uint8_t tuck_uartReadByte(void) { return 0; }
void tuck_applyState(bool l0, bool l1) {
  say(l0 ? "STATE l0=true" : "STATE l0=false");
  say(l1 ? " l1=true\n" : " l1=false\n");
}
#ifdef TUCK_METAL
void tuck_regWrite(uint32_t a, uint32_t value) { (void)a; (void)value; }
void tuck_uartWriteByte(uint8_t b) { (void)b; }
void tuck_ledSet(uint8_t id, bool lit) { (void)id; say(lit ? "LED ON\n" : "LED OFF\n"); }
#else
void tuck_regWrite(uint32_t a, uint32_t value) {
  say("REG WRITE "); number(a); say(" = "); number(value); say("\n");
}
void tuck_uartWriteByte(uint8_t b) { say("UART TX "); number(b); say("\n"); }
void tuck_ledSet(uint8_t id, bool lit) { say("LED "); number(id); say(lit ? " ON\n" : " OFF\n"); }
#endif
