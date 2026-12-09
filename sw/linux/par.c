/* Parallel speed-up under Linux (runs as /init from an external initrd, no
 * libc, raw syscalls).  For P = 1, 2, 4 processes: fork P children that each
 * do the same CPU-bound job, wait for all of them and report the wall time
 * (CLOCK_MONOTONIC, from the CLINT's mtime) and the throughput relative to
 * P = 1.  On an N-hart kernel P <= N children should take about as long as
 * one; each child's result is checked against the parent's.
 *   job    a 4 KiB buffer (fits the L1): a xorshift fill, then rounds of
 *          an add/rotate/xor mix over it (integer, branchy loop, private
 *          data: no sharing between the children)
 * Prints "[par] P=<p> time=<us> us speed-up=<x.yy>" and powers off.
 */
typedef unsigned long u64;
typedef long i64;

#define SYS_ioctl 29
#define SYS_write 64
#define SYS_exit 93
#define SYS_nanosleep 101
#define SYS_clock_gettime 113
#define SYS_reboot 142
#define SYS_getpid 172
#define SYS_clone 220
#define SYS_wait4 260
#define TCSBRK 0x5409

static i64 sc(i64 n, i64 a, i64 b, i64 c, i64 d) {
  register i64 a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d, a7 asm("a7") = n;
  asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a7) : "memory");
  return a0;
}
void *memset(void *d, int c, unsigned long n) { char *p = d; while (n--) *p++ = (char)c; return d; }
void *memcpy(void *d, const void *s, unsigned long n) { char *p = d; const char *q = s; while (n--) *p++ = *q++; return d; }

static unsigned long slen(const char *s) { unsigned long n = 0; while (s[n]) n++; return n; }
static void out(const char *s) { sc(SYS_write, 1, (i64)s, (i64)slen(s), 0); }
static void outu(u64 v) {
  char b[24]; int i = 23; b[i] = 0;
  do { b[--i] = '0' + v % 10; v /= 10; } while (v);
  out(&b[i]);
}
static __attribute__((noreturn)) void die(int code) { for (;;) sc(SYS_exit, code, 0, 0, 0); }
static i64 fork_(void) { return sc(SYS_clone, 17 /* SIGCHLD */, 0, 0, 0); }
static int waitpid_(i64 pid) {
  int st = 0;
  sc(SYS_wait4, pid, (i64)&st, 0, 0);
  return (st >> 8) & 0xff;
}
static u64 now_us(void) {
  i64 ts[2];
  sc(SYS_clock_gettime, 1 /* CLOCK_MONOTONIC */, (i64)ts, 0, 0);
  return (u64)ts[0] * 1000000 + (u64)ts[1] / 1000;
}

#ifndef ROUNDS
#define ROUNDS 200
#endif
#define NW 512                       /* 4 KiB */
static u64 buf[NW];

static u64 job(void) {
  u64 x = 0x9e3779b97f4a7c15ul, h = 0;
  for (int i = 0; i < NW; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; buf[i] = x; }
  for (int r = 0; r < ROUNDS; r++)
    for (int i = 0; i < NW; i++) {
      u64 v = buf[i] + h;
      v = (v << 13) | (v >> 51);
      if (v & 1) h ^= v; else h += v >> 3;
      buf[(i * 7 + r) & (NW - 1)] = v ^ h;
    }
  return h;
}

int cmain(void) {
  int fails = 0;
  u64 ref = job() & 0xff, t1 = 0;
  out("\n[par] parallel speed-up, job = ");
  outu(ROUNDS); out(" rounds over 4 KiB\n");
  for (int p = 1; p <= 4; p *= 2) {
    i64 pid[4];
    u64 t0 = now_us();
    for (int k = 0; k < p; k++) {
      pid[k] = fork_();
      if (pid[k] == 0) die((int)(job() & 0xff));
    }
    for (int k = 0; k < p; k++) if ((u64)waitpid_(pid[k]) != ref) fails++;
    u64 t = now_us() - t0;
    if (p == 1) t1 = t;
    u64 su = t ? t1 * p * 100 / t : 0;         /* throughput vs P = 1, x100 */
    out("[par] P="); outu(p); out(" time="); outu(t); out(" us speed-up=");
    outu(su / 100); out("."); outu(su % 100 / 10); outu(su % 10); out("\n");
  }
  out(fails ? "[par] FAIL\n" : "[par] PASS\n");
  if (sc(SYS_getpid, 0, 0, 0, 0) != 1) die(fails ? 1 : 0);
  sc(SYS_ioctl, 1, TCSBRK, 1, 0);
  { i64 ts[2] = { 0, 10000000 }; sc(SYS_nanosleep, (i64)ts, 0, 0, 0); }
  sc(SYS_reboot, 0xfee1dead, 672274793, 0x4321fedc, 0);   /* power off */
  die(0);
}

asm(".globl _start\n_start:\n"
    "  andi sp, sp, -16\n"
    "  call cmain\n"
    "1: j 1b\n");
