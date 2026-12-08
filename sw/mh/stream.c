// STREAM-like memory bandwidth kernel, one private copy per hart (built with
// scripts/build_mh_bench.sh: KZ_MH runtime, image h at 0x80000000 + h * 2 MiB).
// Three arrays of N doubles (3 x 256 KiB per hart, more than the L2), the four
// STREAM kernels (copy, scale, add, triad) REPS times, then a checksum against
// the closed form. Prints cycles per kernel on hart 0; the test device gets
// pass / fail from every hart.
#include <stdint.h>
#include <stdio.h>
#include "util.h"

#ifndef N
#define N 32768
#endif
#ifndef REPS
#define REPS 2
#endif

static double a[N], b[N], c[N];

int main(void) {
  uint64_t t[4] = {0, 0, 0, 0};
  const double s = 3.0;
  for (int i = 0; i < N; i++) { a[i] = 1.0; b[i] = 2.0; c[i] = 0.0; }
  for (int r = 0; r < REPS; r++) {
    uint64_t t0 = rdcycle();
    for (int i = 0; i < N; i++) c[i] = a[i];             // copy
    uint64_t t1 = rdcycle();
    for (int i = 0; i < N; i++) b[i] = s * c[i];         // scale
    uint64_t t2 = rdcycle();
    for (int i = 0; i < N; i++) c[i] = a[i] + b[i];      // add
    uint64_t t3 = rdcycle();
    for (int i = 0; i < N; i++) a[i] = b[i] + s * c[i];  // triad
    uint64_t t4 = rdcycle();
    t[0] += t1 - t0; t[1] += t2 - t1; t[2] += t3 - t2; t[3] += t4 - t3;
  }
  // closed form: per repetition c = a, b = 3c, c = a + b = 4a, a = b + 3c = 15a
  double av = 1.0;
  for (int r = 0; r < REPS; r++) av *= 15.0;
  double bv = 3.0 * av / 15.0, cv = 4.0 * av / 15.0;
  int bad = 0;
  for (int i = 0; i < N; i++)
    if (a[i] != av || b[i] != bv || c[i] != cv) bad++;
  // bytes moved per kernel: copy/scale 2 arrays, add/triad 3 arrays
  const char *nm[4] = {"copy", "scale", "add", "triad"};
  const int na[4] = {2, 2, 3, 3};
  for (int k = 0; k < 4; k++) {
    uint64_t bytes = (uint64_t)na[k] * N * 8 * REPS;
    printf("%-6s cycles=%lu bytes/cycle=%lu.%02lu\n", nm[k], t[k], bytes / t[k],
           (bytes * 100 / t[k]) % 100);
  }
  return bad ? 2 : 0;
}
