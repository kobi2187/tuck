/* sys.ble's Linux HCI scanner: the C every backend calls (hci.tuck declares
 * it). The raw HCI socket stays in hci_shim.c; Tuck holds its handle (>= 0).
 * A packet comes back through a guarded `BufWrite`. */
#ifndef TK_HCI_SHIM_H
#define TK_HCI_SHIM_H
#include <stdint.h>

/* A scanner handle >= 0; -1 no such adapter; -2 not permitted or refused. */
int64_t tk_hci_open(int64_t adapter);
/* One HCI event packet's length, 0 after `timeoutMs` with none. */
int64_t tk_hci_read(int64_t h, int64_t timeoutMs, uint8_t *dst, uint64_t cap);
void tk_hci_close(int64_t h);
#endif
