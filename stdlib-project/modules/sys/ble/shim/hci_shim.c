/* C impl module for sys.ble's Linux HCI scanner, the twin of hci_shim.nim. */
#define _DEFAULT_SOURCE 1
#include "tuck_shim.h"
#include <errno.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
#include <bluetooth/bluetooth.h>
#include <bluetooth/hci.h>
#include <bluetooth/hci_lib.h>
#pragma comment(lib, "bluetooth")

TUCK_TABLE(int, socks)
static int sock_of(int64_t h) { return socks_at(h) ? *socks_at(h) : -1; }

/* A scanner handle >= 0; -1 no such adapter; -2 not permitted / refused. */
int64_t tuck_hciOpen(int64_t adapter) {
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
  return socks_add(dd);
}
/* One packet, or empty after the timeout. */
tk_seq tuck_hciRead(int64_t h, int64_t timeoutMs) {
  uint8_t buf[260];
  struct pollfd p = {sock_of(h), POLLIN, 0};
  if (p.fd < 0 || poll(&p, 1, (int)timeoutMs) <= 0) return tuck_none;
  return tuck_bytes(buf, read(p.fd, buf, sizeof buf));
}
void tuck_hciClose(int64_t h) {
  if (sock_of(h) < 0) return;
  hci_le_set_scan_enable(sock_of(h), 0, 0, 1000);
  hci_close_dev(sock_of(h));
  *socks_at(h) = -1;
}
