/* sys.ble's Linux HCI scanner, the one C file every backend links
 * (hci_shim.h says what each fn takes and gives). */
#define _DEFAULT_SOURCE 1
#include "hci_shim.h"
#include "tuck_handles.h"
#include <errno.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#include <bluetooth/bluetooth.h>
#include <bluetooth/hci.h>
#include <bluetooth/hci_lib.h>
#pragma comment(lib, "bluetooth")

/* A socket is a small int; it is kept as the pointer's value, plus one so
 * that descriptor 0 is not NULL. */
static tuck_handles socks = TUCK_HANDLES;
static int sock_of(int64_t h) { return (int)(intptr_t)tuck_handle_at(&socks, h) - 1; }

int64_t tk_hci_open(int64_t adapter) {
  struct hci_filter only;
  int dd = hci_open_dev((int)adapter);
  if (dd < 0) return errno == EPERM || errno == EACCES ? -2 : -1;
  if (hci_le_set_scan_parameters(dd, 0, 0x10, 0x10, 0, 0, 1000) < 0 ||
      hci_le_set_scan_enable(dd, 1, 0, 1000) < 0) {
    hci_close_dev(dd);
    return -2;
  }
  hci_filter_clear(&only);
  hci_filter_set_ptype(HCI_EVENT_PKT, &only);
  hci_filter_set_event(EVT_LE_META_EVENT, &only);
  setsockopt(dd, SOL_HCI, HCI_FILTER, &only, sizeof only);
  return tuck_handle_add(&socks, (void *)(intptr_t)(dd + 1));
}

int64_t tk_hci_read(int64_t h, int64_t timeoutMs, uint8_t *dst, uint64_t cap) {
  struct pollfd p = {sock_of(h), POLLIN, 0};
  ssize_t n;
  if (p.fd < 0 || poll(&p, 1, (int)timeoutMs) <= 0) return 0;
  n = read(p.fd, dst, (size_t)cap);
  return n > 0 ? (int64_t)n : 0;
}

void tk_hci_close(int64_t h) {
  int dd = (int)(intptr_t)tuck_handle_take(&socks, h) - 1;
  if (dd < 0) return;
  hci_le_set_scan_enable(dd, 0, 0, 1000);
  hci_close_dev(dd);
}
