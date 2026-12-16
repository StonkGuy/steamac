/* How long a client thread polls its reply word before it blocks in the transport.
 *
 * Polling only pays off for calls the host answers within microseconds. Calls the host runs on its
 * blocking or compile queues (class B: nextDrawable, waitUntilCompleted, waitUntilSignaledValue,
 * listener start; class C: library/pipeline/shader compiles) and the event listener's wait take
 * milliseconds or longer: those block at once. Everything else polls for at most the budget
 * (WMTR_SPIN_US, default 20 us), with a CPU pause between loads and no system calls. Inside the VM
 * every guest instruction of a spinning thread is a busy vCPU on the host, and a sched_yield is a
 * system call per iteration under FEX; the previous 4000-iteration spin with sched_yield kept vCPUs
 * busy for the whole of each multi-millisecond wait. */
#ifndef WMTR_SPIN_H
#define WMTR_SPIN_H
#include <stdint.h>
#include <stdlib.h>
#include <errno.h>
#include <time.h>
#if defined(__x86_64__) || defined(__i386__)
#include <pthread.h>
#endif

#define WMTR_SPIN_US_DEFAULT 20

static inline void
wmtr_cpu_relax(void) {
#if defined(__x86_64__) || defined(__i386__)
  __builtin_ia32_pause();
#elif defined(__aarch64__)
  __asm__ __volatile__("yield");
#endif
}

static inline uint64_t
wmtr_now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

#if defined(__aarch64__)
static inline uint64_t
wmtr_cycles(void) {
  uint64_t v;
  __asm__ __volatile__("mrs %0, cntvct_el0" : "=r"(v));
  return v;
}

static inline uint64_t
wmtr_cycle_freq(void) {
  static uint64_t freq;
  uint64_t f = __atomic_load_n(&freq, __ATOMIC_RELAXED);
  if (!f) {
    __asm__ __volatile__("mrs %0, cntfrq_el0" : "=r"(f));
    if (!f) f = 24000000ull;
    __atomic_store_n(&freq, f, __ATOMIC_RELAXED);
  }
  return f;
}

static inline uint64_t
wmtr_ns_to_cycles(uint64_t ns) {
  uint64_t f = wmtr_cycle_freq();
  __uint128_t prod = (__uint128_t)ns * f;
  return (uint64_t)(prod / 1000000000ull);
}
#elif defined(__x86_64__) || defined(__i386__)
static inline uint64_t
wmtr_cycles(void) {
  uint32_t lo, hi;
  __asm__ __volatile__("rdtsc" : "=a"(lo), "=d"(hi));
  return ((uint64_t)hi << 32) | lo;
}

static uint64_t wmtr_tsc_hz;
static pthread_once_t wmtr_tsc_once = PTHREAD_ONCE_INIT;

static void
wmtr_tsc_calibrate(void) {
  uint64_t t0 = wmtr_now_ns();
  uint64_t c0 = wmtr_cycles();
  struct timespec ts = {0, 2000000}, rem = {0, 0};
  while (nanosleep(&ts, &rem) < 0 && errno == EINTR) ts = rem;
  uint64_t t1 = wmtr_now_ns();
  uint64_t c1 = wmtr_cycles();
  uint64_t dt = t1 - t0, dc = c1 - c0;
#ifdef __SIZEOF_INT128__
  uint64_t hz = (dt >= 500000ull && dc > 0) ? (uint64_t)(((__uint128_t)dc * 1000000000ull) / dt) : 0;
#else
  uint64_t hz = (dt >= 500000ull && dc > 0) ? (uint64_t)(((long double)dc * 1000000000.0L) / (long double)dt) : 0;
#endif
  __atomic_store_n(&wmtr_tsc_hz, hz, __ATOMIC_RELEASE);
}

static inline uint64_t
wmtr_ns_to_cycles(uint64_t ns) {
  pthread_once(&wmtr_tsc_once, wmtr_tsc_calibrate);
  uint64_t hz = __atomic_load_n(&wmtr_tsc_hz, __ATOMIC_ACQUIRE);
  if (!hz) return 0;
#ifdef __SIZEOF_INT128__
  return (uint64_t)(((__uint128_t)ns * hz) / 1000000000ull);
#else
  return (uint64_t)(((long double)ns * (long double)hz) / 1000000000.0L);
#endif
}
#else
static inline uint64_t wmtr_cycles(void) { return wmtr_now_ns(); }
static inline uint64_t wmtr_ns_to_cycles(uint64_t ns) { return ns; }
#endif

/* spin budget for a call of class `cls` (WMTR_CLASS_*: 0 A, 1 S, 2 B, 3 C), from WMTR_SPIN_US once */
static inline uint64_t
wmtr_spin_budget_ns(int cls) {
  static uint64_t budget = ~0ull;
  if (cls == 2 || cls == 3) return 0;
  uint64_t b = __atomic_load_n(&budget, __ATOMIC_RELAXED);
  if (b == ~0ull) {
    /* parsed by hand: strtoul binds to glibc 2.38's __isoc23_strtoul with a new compiler */
    const char *e = getenv("WMTR_SPIN_US");
    uint64_t us = WMTR_SPIN_US_DEFAULT;
    if (e && *e >= '0' && *e <= '9')
      for (us = 0; *e >= '0' && *e <= '9'; e++) us = us * 10 + (uint64_t)(*e - '0');
    b = us * 1000ull;
    __atomic_store_n(&budget, b, __ATOMIC_RELAXED);
  }
  return b;
}

/* poll *done >= seq for at most budget_ns; returns 1 when it got there */
static inline int
wmtr_spin_wait(volatile uint64_t *done, uint64_t seq, uint64_t budget_ns) {
  if (__atomic_load_n(done, __ATOMIC_ACQUIRE) >= seq) return 1;
  if (!budget_ns) return 0;
  uint64_t cyc_budget = wmtr_ns_to_cycles(budget_ns);
  if (cyc_budget) {
    uint64_t end = wmtr_cycles() + cyc_budget;
    for (unsigned i = 1;; i++) {
      wmtr_cpu_relax();
      if (__atomic_load_n(done, __ATOMIC_ACQUIRE) >= seq) return 1;
      if (!(i & 63) && (int64_t)(wmtr_cycles() - end) >= 0) return 0;
    }
  } else {
    uint64_t end = wmtr_now_ns() + budget_ns;
    for (unsigned i = 1;; i++) {
      wmtr_cpu_relax();
      if (__atomic_load_n(done, __ATOMIC_ACQUIRE) >= seq) return 1;
      if (!(i & 63) && wmtr_now_ns() >= end) return 0;
    }
  }
}

/* Whether this client must kick the sleeping host executor. The first client to see host_idle clears it and
 * kicks; requests written before the host has woken up then go without a kick of their own. Each kick is a
 * virtio-gpu submission and a VM exit; in VRChat the host slept ~97 times and was kicked ~290 times a frame. The
 * executor sets host_idle again before it next sleeps. */
static inline int
wmtr_claim_kick(volatile uint32_t *host_idle) {
  return __atomic_exchange_n(host_idle, 0, __ATOMIC_SEQ_CST) != 0;
}

#endif
