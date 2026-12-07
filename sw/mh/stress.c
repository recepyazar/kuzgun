// Random multi-hart coherence stress (multicore M3.5), one copy per hart
// (scripts/build_mh_bench.sh, KZ_MH runtime).  Shared data at a fixed
// address, outside every image: NLINE lines, half of them 4 KiB apart (same
// D$ set: D$ evictions / Releases) and half 32 KiB apart (same L2 set: L2
// evictions with back-invalidation).  Word w of the pool is written only by
// hart w % NH, with value (hart << 48) | seq (seq counts that hart's stores
// to that word).  Every hart makes random loads and stores and checks:
//   * read-read coherence: the seq it reads from a word never goes back
//     below the one it read (or wrote) before
//   * values only come from the right writer
//   * at the end (after a barrier), every word holds its writer's last seq
// Plain loads / stores and fences only (atomics: M4).
#include <stdint.h>
#include <stdio.h>
#include "util.h"

#ifndef NH
#define NH 2
#endif
#ifndef OPS
#define OPS 20000
#endif
#define NLINE   16
#define WPL     8                       // dwords per line
#define NW      (NLINE * WPL)
#define BASE    0x88000000ul            // far from the images (2 MiB apart from 0x80000000)

static inline volatile uint64_t *word(int w) {
  int l = w / WPL, o = w % WPL;
  uintptr_t a = l < NLINE / 2 ? BASE + (uintptr_t)l * 4096                     // same D$ set
                              : BASE + 0x100000 + (uintptr_t)(l - NLINE / 2) * 32768;   // same L2 set
  return (volatile uint64_t *)(a + o * 8);
}

static uint64_t last[NW];               // highest seq seen per word (private, in the image)
static uint64_t mine[NW];               // my stores' seq per word I own

static volatile uint64_t *bar(int i) { return (volatile uint64_t *)(BASE + 0x200000 + i * 64); }

int main(void) {
  int h = read_csr(mhartid);
  uint64_t x = 0x9e3779b97f4a7c15ull ^ ((uint64_t)(h + 1) << 32);
  int bad = 0;
  for (int i = 0; i < OPS && !bad; i++) {
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    int w = (int)((x >> 8) % NW);
    int st = (x >> 40) % 3 == 0;
    if (st) w = w - w % NH + h;                     // a word of mine
    if (w >= NW) w -= NH;
    if (st) {
      uint64_t s = ++mine[w];
      *word(w) = ((uint64_t)h << 48) | s;
      last[w] = s;
    } else {
      uint64_t v = *word(w);
      uint64_t who = v >> 48, s = v & 0xffffffffffffull;
      if (v != 0 && who != (uint64_t)(w % NH)) { printf("hart %d: word %d from hart %lu\n", h, w, who); bad = 1; }
      if (s < last[w]) { printf("hart %d: word %d went back %lu -> %lu\n", h, w, last[w], s); bad = 2; }
      last[w] = s;
    }
  }
  // barrier: a turn ring
  asm volatile("fence rw, rw" ::: "memory");
  while (*bar(0) != (uint64_t)h) ;
  asm volatile("fence rw, rw" ::: "memory");
  *bar(0) = h + 1;
  while (*bar(0) != NH) ;
  asm volatile("fence rw, rw" ::: "memory");
  // final values: every word holds its writer's last seq (the writer
  // publishes it in its own line of the barrier area first)
  for (int w = 0; w < NW && !bad; w++) {
    uint64_t v = *word(w);
    if (w % NH == h && (v & 0xffffffffffffull) != mine[w]) { printf("hart %d: word %d final %lu, wrote %lu\n", h, w, v, mine[w]); bad = 3; }
  }
  if (h == 0 && !bad) printf("stress: %d harts x %d ops ok\n", NH, OPS);
  return bad;
}
