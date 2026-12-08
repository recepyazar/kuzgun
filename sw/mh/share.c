// Shared-data multi-hart kernels: the cost of coherence (one copy per hart,
// scripts/build_mh_bench.sh, KZ_MH runtime, NH = number of harts).  All
// shared data is at a fixed address outside every image.  Every kernel runs
// between two barriers; each hart times its own part with rdcycle and puts
// the count in its slot, hart 0 prints the slowest hart per kernel:
//   amo      K amoadd.d on one shared word (all harts)
//   lock     K lock / increment / unlock with an amoswap test-and-test-and-set
//            spinlock around a plain shared counter
//   false    K load / add / store on its own dword; all dwords in one line
//   padded   the same, every hart's dword in its own line
//   sum      every hart sums its slice of a read-shared array (4 x L1 size)
//   pingpong hart 0 and hart 1 pass a token back and forth K times (others idle)
// The results are checked: counters must end at NH * K, the sum at its
// closed form.
#include <stdint.h>
#include <stdio.h>
#include "util.h"

#ifndef NH
#define NH 2
#endif
#ifndef K
#define K 2000
#endif
#define NSUM    (64 * 1024)               // uint32 elements, 256 KiB
#define BASE    0x88000000ul

#define SH(off) ((volatile uint64_t *)(BASE + (off)))
static volatile uint64_t *const bar_cnt   = SH(0x000);
static volatile uint64_t *const bar_sense = SH(0x040);
static volatile uint64_t *const amo_ctr   = SH(0x080);
static volatile uint64_t *const lock_w    = SH(0x0c0);
static volatile uint64_t *const lock_ctr  = SH(0x100);
static volatile uint64_t *const fs_line   = SH(0x140);   // NH dwords in one line
static volatile uint64_t *const pp_tok    = SH(0x180);
static volatile uint64_t *const tot       = SH(0x1c0);
static volatile uint64_t *const go        = SH(0x200);
#define GO_MAGIC 0x5eed600du
#define PAD(h)  SH(0x1000 + (h) * 64)
#define RES(k, h) SH(0x2000 + ((k) * 8 + (h)) * 8)
#define ARR     ((volatile uint32_t *)(BASE + 0x10000))

static inline uint64_t amoadd(volatile uint64_t *p, uint64_t v) {
  uint64_t r;
  asm volatile("amoadd.d %0, %2, (%1)" : "=r"(r) : "r"(p), "r"(v) : "memory");
  return r;
}
static inline uint64_t amoswap_aq(volatile uint64_t *p, uint64_t v) {
  uint64_t r;
  asm volatile("amoswap.d.aq %0, %2, (%1)" : "=r"(r) : "r"(p), "r"(v) : "memory");
  return r;
}

static uint64_t sense;                    // private
static void sh_barrier(void) {
  sense ^= 1;
  asm volatile("fence rw, rw" ::: "memory");
  if (amoadd(bar_cnt, 1) == NH - 1) {
    *bar_cnt = 0;
    asm volatile("fence rw, rw" ::: "memory");
    *bar_sense = sense;
  } else {
    while (*bar_sense != sense) ;
  }
  asm volatile("fence rw, rw" ::: "memory");
}

static const char *names[] = {"amo", "lock", "false", "padded", "sum", "pingpong"};
#define NK 6

int main(void) {
  int h = read_csr(mhartid);
  int bad = 0;
  uint64_t t;
  if (h == 0) {                           // shared init, then the go flag
    *bar_cnt = 0; *bar_sense = 0; *amo_ctr = 0; *lock_w = 0; *lock_ctr = 0; *pp_tok = 0; *tot = 0;
    for (int i = 0; i < NH; i++) { fs_line[i] = 0; *PAD(i) = 0; }
    for (int i = 0; i < NSUM; i++) ARR[i] = i;
    asm volatile("fence rw, rw" ::: "memory");
    *go = GO_MAGIC;                       // (set once, never reset: no hart can miss it)
  } else {
    while (*go != GO_MAGIC) ;
  }
  asm volatile("fence rw, rw" ::: "memory");
  sh_barrier();

  // amo
  t = rdcycle();
  for (int i = 0; i < K; i++) amoadd(amo_ctr, 1);
  *RES(0, h) = rdcycle() - t;
  sh_barrier();
  if (*amo_ctr != (uint64_t)NH * K) bad = 1;

  // lock
  t = rdcycle();
  for (int i = 0; i < K; i++) {
    for (;;) {
      while (*lock_w) ;
      if (amoswap_aq(lock_w, 1) == 0) break;
    }
    *lock_ctr = *lock_ctr + 1;
    asm volatile("fence rw, w" ::: "memory");
    *lock_w = 0;
  }
  *RES(1, h) = rdcycle() - t;
  sh_barrier();
  if (*lock_ctr != (uint64_t)NH * K) bad = 2;

  // false sharing
  t = rdcycle();
  for (int i = 0; i < K; i++) fs_line[h] = fs_line[h] + 1;
  *RES(2, h) = rdcycle() - t;
  sh_barrier();
  if (fs_line[h] != K) bad = 3;

  // padded
  t = rdcycle();
  for (int i = 0; i < K; i++) *PAD(h) = *PAD(h) + 1;
  *RES(3, h) = rdcycle() - t;
  sh_barrier();
  if (*PAD(h) != K) bad = 4;

  // read-shared sum
  t = rdcycle();
  uint64_t s = 0;
  for (int i = h * (NSUM / NH); i < (h + 1) * (NSUM / NH); i++) s += ARR[i];
  amoadd(tot, s);
  *RES(4, h) = rdcycle() - t;
  sh_barrier();
  if (*tot != (uint64_t)NSUM * (NSUM - 1) / 2) bad = 5;

  // ping-pong (hart 0 <-> hart 1)
  t = rdcycle();
  if (NH > 1 && h < 2) {
    for (int i = 0; i < K; i++) {
      uint64_t want = 2 * i + h;
      while (*pp_tok != want) ;
      *pp_tok = want + 1;
    }
  }
  *RES(5, h) = rdcycle() - t;
  sh_barrier();

  if (h == 0) {
    printf("share: %d harts, K=%d%s\n", NH, K, bad ? "  FAIL" : "");
    for (int k = 0; k < NK; k++) {
      uint64_t m = 0;
      for (int i = 0; i < NH; i++) if (*RES(k, i) > m) m = *RES(k, i);
      uint64_t per = k == 4 ? m * 100 / (NSUM / NH) : m * 10 / K;
      if (k == 4) printf("  %-9s %8lu cycles  %lu.%02lu cycles/element\n", names[k], m, per / 100, per % 100);
      else        printf("  %-9s %8lu cycles  %lu.%lu cycles/op\n", names[k], m, per / 10, per % 10);
    }
  }
  return bad;
}
