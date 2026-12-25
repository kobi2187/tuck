/* A library's lock, and its own thread (issue #316, docs/android/DESIGN.md).
 *
 * An app calls a library from any of its threads. One thread runs Tuck code at
 * a time: the one that holds the gate. A call takes it on the way in, gives it
 * on the way out, and lets go of it while it waits or while the app's own code
 * runs. Tasks and actors that still have work when no call is in progress are
 * run by the library's own thread, which takes the gate like anyone else.
 *
 * All four backends use this file: the C runtime includes it (tuck_task.c), the
 * others link it. What a runtime says as `work`: GATE_READY, something can run
 * now; GATE_LOOKING, a task waits for a condition that Tuck code may have
 * changed. Only a library with tasks or actors has a gate. */
#define _GNU_SOURCE 1
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/eventfd.h>
#include <time.h>
#include <unistd.h>

#ifndef GATE_FN                       /* two Tuck libraries may share a process */
#define GATE_FN __attribute__((visibility("hidden")))
#endif
enum { GATE_READY = 1, GATE_LOOKING = 2 };

/* First come, first served: the library's thread takes the gate again and
 * again, and a plain mutex would let it starve the callers. */
static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t my_turn = PTHREAD_COND_INITIALIZER, changed;
static uint64_t tickets, now_served, changes;
static int wanting_change, bell = -1;
static bool asleep;                   /* the library's thread is in its reactor */
static bool touched;                  /* Tuck code ran since the gate was taken */
static _Thread_local bool ours;       /* this is the library's thread */

static void gate_take(void) {
  uint64_t mine = __atomic_fetch_add(&tickets, 1, __ATOMIC_RELAXED);   /* crowded peeks */
  while (now_served != mine) pthread_cond_wait(&my_turn, &gate);
}
static void gate_give(int work) {
  if (asleep && !ours && (work & GATE_READY || (touched && work & GATE_LOOKING))) {
    uint64_t one = 1;
    asleep = false;
    if (write(bell, &one, sizeof one) < 0) abort();
  }
  if (touched) {
    changes++;
    if (wanting_change) pthread_cond_broadcast(&changed);
  }
  touched = false;
  if (++now_served != tickets) pthread_cond_broadcast(&my_turn);
}

GATE_FN int tuck_gate_ours(void) { return ours; }
/* Tuck code ran: whoever waits for a change looks again. */
GATE_FN void tuck_gate_touch(void) { touched = true; }
/* Does anyone else want the gate? For the library's thread, between two steps. */
GATE_FN int tuck_gate_crowded(void) {
  return __atomic_load_n(&tickets, __ATOMIC_RELAXED) != now_served + 1;
}
GATE_FN void tuck_gate_take(void) {
  pthread_mutex_lock(&gate);
  gate_take();
  touched = true;
  pthread_mutex_unlock(&gate);
}
GATE_FN void tuck_gate_give(int work) {
  pthread_mutex_lock(&gate);
  gate_give(work);
  pthread_mutex_unlock(&gate);
}
/* A caller with nothing to run: until Tuck code has run on another thread, or
 * `ms` have passed (-1: no limit). */
GATE_FN void tuck_gate_wait(int64_t ms, int work) {
  struct timespec end;
  clock_gettime(CLOCK_MONOTONIC, &end);
  if (ms >= 0) {
    end.tv_nsec += (long)(ms % 1000) * 1000000;
    end.tv_sec += (time_t)(ms / 1000) + end.tv_nsec / 1000000000;
    end.tv_nsec %= 1000000000;
  }
  pthread_mutex_lock(&gate);
  gate_give(work);
  uint64_t seen = changes;
  wanting_change++;
  while (changes == seen)
    if (ms < 0) pthread_cond_wait(&changed, &gate);
    else if (pthread_cond_timedwait(&changed, &gate, &end) == ETIMEDOUT) break;
  wanting_change--;
  gate_take();
  pthread_mutex_unlock(&gate);
}
/* Round the wait of the library's thread for its reactor, which has the bell. */
GATE_FN void tuck_gate_sleep(void) {
  pthread_mutex_lock(&gate);
  asleep = true;
  gate_give(0);
  pthread_mutex_unlock(&gate);
}
GATE_FN void tuck_gate_woke(void) {
  uint64_t rings;
  pthread_mutex_lock(&gate);
  gate_take();
  asleep = touched = false;
  pthread_mutex_unlock(&gate);
  if (read(bell, &rings, sizeof rings) < 0) return;   /* it was not the bell */
}
/* The descriptor that wakes the library's thread: for its reactor to watch. */
GATE_FN int tuck_gate_bell(void) { return bell; }

static void *gate_thread(void *run) {
  ours = true;
  tuck_gate_take();
  ((void (*)(void))(intptr_t)run)();  /* never returns */
  return 0;
}
/* Start the library's thread: `run` is entered with the gate taken. `deaf`: the
 * library takes signals as values, so this thread must block them, all but those
 * a fault raises (A352). False: no thread or descriptor to be had. */
GATE_FN int tuck_gate_start(void (*run)(void), int deaf) {
  static const int faults[] = {SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGTRAP, SIGABRT};
  pthread_condattr_t steady;
  pthread_t t;
  sigset_t all, had;
  pthread_condattr_init(&steady);
  pthread_condattr_setclock(&steady, CLOCK_MONOTONIC);
  pthread_cond_init(&changed, &steady);
  bell = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  if (bell < 0) return false;
  sigfillset(&all);
  for (size_t i = 0; i < sizeof faults / sizeof *faults; i++) sigdelset(&all, faults[i]);
  if (deaf) pthread_sigmask(SIG_BLOCK, &all, &had);
  bool ok = pthread_create(&t, 0, gate_thread, (void *)(intptr_t)run) == 0;
  if (deaf) pthread_sigmask(SIG_SETMASK, &had, 0);
  if (ok) pthread_detach(t);
  return ok;
}
