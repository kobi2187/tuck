/* Minimal newlib syscall stubs for freestanding. */
#include <sys/types.h>
#include <errno.h>

int _write(int file, char *ptr, int len) { return len; }
int _read(int file, char *ptr, int len) { return 0; }
int _close(int file) { return -1; }
int _lseek(int file, int ptr, int dir) { return 0; }
void *_sbrk(int incr) { return (void *)-1; }
void _exit(int status) { while (1) {} }
int _kill(int pid, int sig) { return -1; }
int _getpid(void) { return 1; }

/* No TLS: a board build passes --threads:off and nothing overrides it, so
   Nim emits plain globals. (A host `--threads:on` used to land after the
   board's flags, which is why a 1 KB tuck_tls block and an assembly
   __aeabi_read_tp lived here until 2026-11-22.) */

/* newlib fini array */
void _fini(void) { }

/* Console and exit: boards/common/semihosting.c (tuck_board_puts,
   tuck_board_exit), or a real board's own file with the same two functions. */

/* A C `assert` (and a D program's own array bounds and `assert` under
   betterC, which LDC lowers to this) stops the way every runtime check does:
   a PANIC line and a trap the fault recorder reports. picolibc's version
   prints to stderr, which a board has none of. */
void tuck_fatal(const char *msg) __attribute__((noreturn));
void __assert_func(const char *file, int line, const char *func, const char *expr) {
  (void)file; (void)line; (void)func; (void)expr;
  tuck_fatal("assertion failed");
}

/* What Nim's runtime reports a failed allocation through. The hook tuck_rt
   sets stops the program first (PANIC: tuck heap exhausted), so these are here for
   the link, and keep picolibc's stdio out of it. Weak: a program's own C may
   bring a real stderr. The kernel targets define the same (tuck_kglue.c). */
void tuck_board_puts(const char *s);
__attribute__((weak)) void *const stderr = 0;
__attribute__((weak)) size_t fwrite(const void *p, size_t size, size_t n, void *stream) {
  (void)size; (void)stream;
  tuck_board_puts(p);
  return n;
}
__attribute__((weak)) int fflush(void *stream) { (void)stream; return 0; }

/* The ARM EHABI personality routines. LLVM's unwind tables (Odin and LDC
   objects) name them, and libgcc's versions pull in its whole unwinder,
   about 2.2 KB of flash. Nothing unwinds on a board: Odin and betterC D have
   no exceptions, and a failed check traps. Defining them here keeps
   libgcc's out of the link; reaching one would mean something tried to
   unwind, and it stops the way every runtime check does
   (docs/bare-metal/FOOTPRINT.md, F3). */
void __aeabi_unwind_cpp_pr0(void) { tuck_fatal("unwind (no exceptions on a board)"); }
void __aeabi_unwind_cpp_pr1(void) { tuck_fatal("unwind (no exceptions on a board)"); }
void __aeabi_unwind_cpp_pr2(void) { tuck_fatal("unwind (no exceptions on a board)"); }
