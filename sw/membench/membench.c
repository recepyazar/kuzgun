// Memory-hierarchy microbenchmarks for Kuzgun (bare metal, riscv-tests runtime).
// Built once per kernel/size (see scripts/build_membench.sh):
//   -DK_STREAM   STREAM triad a[i] = b[i] + 3*c[i] over three int64 arrays
//   -DK_PTR      pointer chase over a random cyclic permutation, one node per
//                64 B line (every load depends on the previous one: pure latency)
//   -DK_GUPS     random read-modify-write updates of a table (independent
//                misses: memory-level parallelism)
//   -DK_SUM      sequential read-only reduction (streaming, prefetch friendly)
//   -DBYTES=...  working-set size in bytes, -DREPS=... repetitions
// The result checksum is printed and compared with a value computed in a
// different order, so a wrong load value fails the test.
#include <stdint.h>
#include "util.h"
int printf(const char *fmt, ...);

#ifndef BYTES
#define BYTES (1 << 20)
#endif
#ifndef REPS
#define REPS 2
#endif

static inline uint64_t cyc(void) { uint64_t c; __asm__ volatile("rdcycle %0" : "=r"(c)); return c; }
static inline uint64_t ins(void) { uint64_t c; __asm__ volatile("rdinstret %0" : "=r"(c)); return c; }
static uint64_t lcg(uint64_t *s) { *s = *s * 6364136223846793005ull + 1442695040888963407ull; return *s >> 17; }

#if defined(K_STREAM)
#define N (BYTES / 3 / 8)
static int64_t a[N], b[N], c[N];
static const char *kname = "stream-triad";
static uint64_t setup(void) {
  for (long i = 0; i < N; i++) { b[i] = i; c[i] = 2 * i + 1; }
  return 0;
}
static uint64_t kernel(void) {
  for (int r = 0; r < REPS; r++)
    for (long i = 0; i < N; i++) a[i] = b[i] + 3 * c[i];
  uint64_t s = 0;
  for (long i = 0; i < N; i++) s += (uint64_t)a[i];
  return s;
}
static uint64_t expect(void) {
  // sum_i (i + 3(2i+1)) = 7*sum(i) + 3N
  uint64_t n = N;
  return 7 * (n * (n - 1) / 2) + 3 * n;
}

#elif defined(K_SUM)
#define N (BYTES / 8)
static int64_t a[N];
static const char *kname = "seq-sum";
static uint64_t setup(void) { for (long i = 0; i < N; i++) a[i] = i ^ 0x55; return 0; }
static uint64_t kernel(void) {
  uint64_t s0 = 0, s1 = 0;
  for (int r = 0; r < REPS; r++)
    for (long i = 0; i < N; i += 2) { s0 += (uint64_t)a[i]; s1 += (uint64_t)a[i + 1]; }
  return s0 + s1;
}
static uint64_t expect(void) {
  uint64_t s = 0;
  for (long i = N - 1; i >= 0; i--) s += (uint64_t)(i ^ 0x55);
  return s * REPS;
}

#elif defined(K_PTR)
#define N (BYTES / 64)
typedef struct node { struct node *next; uint64_t val; uint64_t pad[6]; } node_t;
static node_t nodes[N];
static long perm[N];
static const char *kname = "pointer-chase";
#define STEPS (REPS * N)
static uint64_t setup(void) {
  uint64_t s = 12345;
  for (long i = 0; i < N; i++) perm[i] = i;
  for (long i = N - 1; i > 0; i--) { long j = lcg(&s) % (i + 1); long t = perm[i]; perm[i] = perm[j]; perm[j] = t; }
  for (long i = 0; i < N; i++) { nodes[perm[i]].next = &nodes[perm[(i + 1) % N]]; nodes[perm[i]].val = perm[i]; }
  return 0;
}
static uint64_t kernel(void) {
  node_t *p = &nodes[perm[0]];
  uint64_t s = 0;
  for (long k = 0; k < STEPS; k++) { s += p->val; p = p->next; }
  return s;
}
static uint64_t expect(void) {
  uint64_t n = N;
  return (uint64_t)REPS * (n * (n - 1) / 2);   // every node visited REPS times
}

#elif defined(K_GUPS)
#define N (BYTES / 8)
#define UPD (REPS * 16384)
static uint64_t t[N];
static const char *kname = "gups";
static uint64_t setup(void) { for (long i = 0; i < N; i++) t[i] = i; return 0; }
static uint64_t kernel(void) {
  uint64_t s = 1;
  for (long k = 0; k < UPD; k += 4) {       // four independent updates per iteration
    uint64_t r0 = lcg(&s), r1 = lcg(&s), r2 = lcg(&s), r3 = lcg(&s);
    t[r0 % N] ^= r0; t[r1 % N] ^= r1; t[r2 % N] ^= r2; t[r3 % N] ^= r3;
  }
  uint64_t x = 0;
  for (long i = 0; i < N; i++) x += t[i];
  return x;
}
static uint64_t expect(void) {
  // Re-applying the same xor updates restores the initial table t[i] = i,
  // so any wrong load or lost store shows up as a wrong final sum.
  uint64_t s = 1, sum = 0;
  for (long i = 0; i < N; i++) sum += (uint64_t)i;
  for (long k = 0; k < UPD; k++) { uint64_t r = lcg(&s); t[r % N] ^= r; }
  uint64_t x = 0;
  for (long i = 0; i < N; i++) x += t[i];
  return x == sum ? 0 : 1;   // compared specially below
}
#else
#error "select a kernel with -DK_STREAM / -DK_SUM / -DK_PTR / -DK_GUPS"
#endif

int main(void) {
  setup();
  uint64_t c0 = cyc(), i0 = ins();
  uint64_t res = kernel();
  uint64_t c1 = cyc(), i1 = ins();
  uint64_t exp = expect();
#if defined(K_GUPS)
  int ok = (exp == 0);
#else
  int ok = (res == exp);
#endif
  printf("%s: %ld bytes, %ld reps, checksum %lx %s, kernel %ld cycles, %ld instructions\n",
         kname, (long)BYTES, (long)REPS, (long)res, ok ? "OK" : "WRONG", (long)(c1 - c0), (long)(i1 - i0));
  return ok ? 0 : 1;
}
