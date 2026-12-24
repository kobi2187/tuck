/* C twin of print_shim.nim: the board's console, or stdout on the host. */
#include "tuck_shim.h"

void tuck_say(tk_str text) { tk_print(text); }
