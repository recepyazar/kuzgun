/* User-space stress test for Kuzgun under Linux (runs as /init from an
 * external initrd, no libc, raw syscalls).  Each test checks its own result
 * and prints PASS / FAIL; the run is also meant for lock-step co-simulation
 * (+cosim), which checks every instruction against Spike.
 *   fork     several children, exit codes collected with wait4
 *   pipe     ping-pong between two processes (context switches, sret paths)
 *   fp       FP loops in two processes that yield every iteration; results
 *            must equal the parent's (FP state saved / restored)
 *   mmap     anonymous pages touched one by one (page faults, A/D bits)
 *   signal   write to a read-only page, SIGSEGV handler makes it writable
 *            and returns through the vDSO sigreturn; the store then succeeds
 *   shared   AMO and LR/SC counters in a MAP_SHARED page, parent and child
 *   exec     execve of /init with an argument, exit code checked
 *   brk      heap growth
 *   sleep    nanosleep (timer interrupt, idle / WFI) and clock_gettime
 */
typedef unsigned long u64;
typedef long i64;

#define SYS_getcwd 17
#define SYS_ioctl 29
#define SYS_mount 40
#define SYS_close 57
#define SYS_pipe2 59
#define SYS_read 63
#define SYS_write 64
#define SYS_exit 93
#define SYS_nanosleep 101
#define SYS_clock_gettime 113
#define SYS_sched_yield 124
#define SYS_rt_sigaction 134
#define SYS_reboot 142
#define SYS_getpid 172
#define SYS_brk 214
#define SYS_munmap 215
#define SYS_clone 220
#define SYS_execve 221
#define SYS_mmap 222
#define SYS_mprotect 226
#define SYS_wait4 260
#define TCSBRK 0x5409

static i64 sc(i64 n, i64 a, i64 b, i64 c, i64 d, i64 e, i64 f) {
  register i64 a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d,
                                 a4 asm("a4") = e, a5 asm("a5") = f, a7 asm("a7") = n;
  asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a5), "r"(a7) : "memory");
  return a0;
}
#define S0(n) sc(n, 0, 0, 0, 0, 0, 0)
#define S1(n, a) sc(n, (i64)(a), 0, 0, 0, 0, 0)
#define S2(n, a, b) sc(n, (i64)(a), (i64)(b), 0, 0, 0, 0)
#define S3(n, a, b, c) sc(n, (i64)(a), (i64)(b), (i64)(c), 0, 0, 0)
#define S4(n, a, b, c, d) sc(n, (i64)(a), (i64)(b), (i64)(c), (i64)(d), 0, 0)
#define S6(n, a, b, c, d, e, f) sc(n, (i64)(a), (i64)(b), (i64)(c), (i64)(d), (i64)(e), (i64)(f))

void *memset(void *d, int c, unsigned long n) { char *p = d; while (n--) *p++ = (char)c; return d; }
void *memcpy(void *d, const void *s, unsigned long n) { char *p = d; const char *q = s; while (n--) *p++ = *q++; return d; }

static unsigned long slen(const char *s) { unsigned long n = 0; while (s[n]) n++; return n; }
static void out(const char *s) { S3(SYS_write, 1, s, slen(s)); }
static void outu(u64 v) {
  char b[24]; int i = 23; b[i] = 0;
  do { b[--i] = '0' + v % 10; v /= 10; } while (v);
  out(&b[i]);
}
static int streq(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return *a == *b; }

static __attribute__((noreturn)) void die(int code) { for (;;) S1(SYS_exit, code); }
static i64 fork_(void) { return S2(SYS_clone, 17 /* SIGCHLD */, 0); }
static int waitpid_(i64 pid) {
  int st = 0;
  S4(SYS_wait4, pid, &st, 0, 0);
  return (st >> 8) & 0xff;            /* exit code */
}

static int fails = 0;
static void result(const char *name, int ok) {
  out("[utest] "); out(name); out(ok ? ": PASS\n" : ": FAIL\n");
  if (!ok) fails++;
}

/* ---------------------------------------------------------------- fork */
static void t_fork(void) {
  i64 pid[8];
  int ok = 1;
  for (int i = 0; i < 8; i++) {
    pid[i] = fork_();
    if (pid[i] == 0) {
      u64 s = 0;
      for (int k = 0; k < 2000 + 100 * i; k++) s += (u64)k * (i + 1);
      die((int)(s % 200));
    }
  }
  for (int i = 0; i < 8; i++) {
    u64 s = 0;
    for (int k = 0; k < 2000 + 100 * i; k++) s += (u64)k * (i + 1);
    if (waitpid_(pid[i]) != (int)(s % 200)) ok = 0;
  }
  result("fork", ok);
}

/* ---------------------------------------------------------------- pipe */
static void t_pipe(void) {
  int a[2], b[2];
  if (S2(SYS_pipe2, a, 0) || S2(SYS_pipe2, b, 0)) { result("pipe", 0); return; }
  i64 pid = fork_();
  if (pid == 0) {
    u64 v;
    for (int i = 0; i < 200; i++) {
      if (S3(SYS_read, a[0], &v, 8) != 8) die(1);
      v = v * 3 + 1;
      S3(SYS_write, b[1], &v, 8);
    }
    die(0);
  }
  int ok = 1;
  for (u64 i = 0; i < 200; i++) {
    u64 v = i, r = 0;
    S3(SYS_write, a[1], &v, 8);
    if (S3(SYS_read, b[0], &r, 8) != 8 || r != i * 3 + 1) ok = 0;
  }
  if (waitpid_(pid) != 0) ok = 0;
  for (int i = 0; i < 2; i++) { S1(SYS_close, a[i]); S1(SYS_close, b[i]); }
  result("pipe", ok);
}

/* ---------------------------------------------------------------- fp */
static double fsqrt(double x) { double r; asm("fsqrt.d %0, %1" : "=f"(r) : "f"(x)); return r; }
static double fp_loop(double x, int n, int yield) {
  double s = 0.0, y = x;
  for (int i = 0; i < n; i++) {
    y = y * 1.0000001 + 0.5 / (y + 1.0);
    s += fsqrt(y) - (double)i * 1e-6;
    if (yield) S0(SYS_sched_yield);
  }
  return s + y;
}
static void t_fp(void) {
  double r1 = fp_loop(1.25, 300, 0), r2 = fp_loop(7.5, 300, 0);
  i64 p1 = fork_();
  if (p1 == 0) die(fp_loop(1.25, 300, 1) == r1 ? 0 : 1);
  i64 p2 = fork_();
  if (p2 == 0) die(fp_loop(7.5, 300, 1) == r2 ? 0 : 1);
  double r3 = fp_loop(3.0, 300, 1);            /* the parent switches too */
  int ok = waitpid_(p1) == 0 && waitpid_(p2) == 0 && r3 == fp_loop(3.0, 300, 0);
  result("fp", ok);
}

/* ---------------------------------------------------------------- mmap */
#define PROT_R 1
#define PROT_W 2
#define MAP_SHARED 0x01
#define MAP_PRIVATE 0x02
#define MAP_ANON 0x20
static void t_mmap(void) {
  u64 n = 256, sz = n * 4096;
  u64 *p = (u64 *)S6(SYS_mmap, 0, sz, PROT_R | PROT_W, MAP_PRIVATE | MAP_ANON, -1, 0);
  if ((i64)p < 0 && (i64)p > -4096) { result("mmap", 0); return; }
  for (u64 i = 0; i < n; i++) p[i * 512 + (i & 511)] = i * 0x9e3779b97f4a7c15ul;
  u64 x = 0, y = 0;
  for (u64 i = 0; i < n; i++) { x ^= p[i * 512 + (i & 511)]; y ^= i * 0x9e3779b97f4a7c15ul; }
  int ok = x == y && p[1] == 0;
  ok &= S2(SYS_munmap, p, sz) == 0;
  result("mmap", ok);
}

/* ---------------------------------------------------------------- signal */
struct ksigaction { void (*handler)(int, void *, void *); u64 flags; u64 mask; };
static volatile u64 *sig_page;
static volatile int sig_count;
static void segv(int sig, void *info, void *uc) {
  (void)info; (void)uc;
  if (sig == 11) {
    sig_count++;
    S3(SYS_mprotect, sig_page, 4096, PROT_R | PROT_W);
  }
}
static void t_signal(void) {
  struct ksigaction sa = { segv, 4 /* SA_SIGINFO */, 0 };
  if (S4(SYS_rt_sigaction, 11, &sa, 0, 8)) { result("signal", 0); return; }
  sig_page = (u64 *)S6(SYS_mmap, 0, 4096, PROT_R, MAP_PRIVATE | MAP_ANON, -1, 0);
  if ((i64)sig_page < 0 && (i64)sig_page > -4096) { result("signal", 0); return; }
  sig_page[3] = 1234;                          /* faults once, then succeeds */
  int ok = sig_count == 1 && sig_page[3] == 1234;
  S3(SYS_mprotect, sig_page, 4096, PROT_R);
  sig_page[5] = 99;                            /* and again */
  ok &= sig_count == 2 && sig_page[5] == 99;
  S2(SYS_munmap, sig_page, 4096);
  result("signal", ok);
}

/* ---------------------------------------------------------------- shared */
static void t_shared(void) {
  volatile u64 *c = (volatile u64 *)S6(SYS_mmap, 0, 4096, PROT_R | PROT_W, MAP_SHARED | MAP_ANON, -1, 0);
  if ((i64)c < 0 && (i64)c > -4096) { out("[utest] shared: SKIP (no shared anonymous mappings)\n"); return; }
  c[0] = 0; c[8] = 0;
  const int N = 3000;
  i64 pid = fork_();
  for (int i = 0; i < N; i++) {
    __atomic_fetch_add(&c[0], 1, __ATOMIC_SEQ_CST);          /* amoadd.d */
    u64 t;
    unsigned fail;
    do {                                                      /* lr / sc */
      asm volatile("lr.d %0, (%2)\n\taddi %0, %0, 2\n\tsc.d %1, %0, (%2)"
                   : "=&r"(t), "=&r"(fail) : "r"(&c[8]) : "memory");
    } while (fail);
    if ((i & 255) == 0) S0(SYS_sched_yield);
  }
  if (pid == 0) die(0);
  waitpid_(pid);
  result("shared", c[0] == 2u * N && c[8] == 4u * N);
}

/* ---------------------------------------------------------------- exec */
static const char *self = "/init";    /* this program's path (argv[0]) */
static void t_exec(void) {
  i64 pid = fork_();
  if (pid == 0) {
    const char *argv[] = { self, "exec-child", 0 };
    const char *envp[] = { 0 };
    S3(SYS_execve, self, argv, envp);
    die(1);
  }
  result("exec", waitpid_(pid) == 42);
}

/* ---------------------------------------------------------------- brk */
static void t_brk(void) {
  u64 b0 = (u64)S1(SYS_brk, 0);
  u64 b1 = (u64)S1(SYS_brk, b0 + (1 << 20));
  int ok = b1 == b0 + (1 << 20);
  if (ok) {
    volatile char *p = (volatile char *)b0;
    for (u64 i = 0; i < (1 << 20); i += 4096) p[i] = (char)(i >> 12);
    for (u64 i = 0; i < (1 << 20); i += 4096) ok &= p[i] == (char)(i >> 12);
  }
  result("brk", ok);
}

/* ---------------------------------------------------------------- sleep */
static void t_sleep(void) {
  i64 t0[2], t1[2], ts[2] = { 0, 20000000 };   /* 20 ms */
  S2(SYS_clock_gettime, 1 /* CLOCK_MONOTONIC */, t0);
  S2(SYS_nanosleep, ts, 0);
  S2(SYS_clock_gettime, 1, t1);
  i64 ns = (t1[0] - t0[0]) * 1000000000 + (t1[1] - t0[1]);
  result("sleep", ns >= 20000000 && ns < 2000000000);
}

int cmain(i64 argc, char **argv) {
  if (argc > 1 && streq(argv[1], "exec-child")) die(42);
  if (argc > 0 && argv[0][0] == '/') self = argv[0];
  out("\n[utest] Kuzgun user-space tests\n");
  t_fork();
  t_pipe();
  t_fp();
  t_mmap();
  t_signal();
  t_shared();
  t_exec();
  t_brk();
  t_sleep();
  out(fails ? "[utest] FAILED: " : "[utest] ALL PASS\n");
  if (fails) { outu((u64)fails); out(" test(s)\n"); }
  if (S0(SYS_getpid) != 1) die(fails ? 1 : 0);   /* started from a shell */
  S3(SYS_ioctl, 1, TCSBRK, 1);
  { i64 ts[2] = { 0, 100000000 }; S2(SYS_nanosleep, ts, 0); }
  S4(SYS_reboot, 0xfee1dead, 672274793, 0x4321fedc, 0);   /* power off */
  die(0);
}

asm(".globl _start\n_start:\n"
    "  ld a0, 0(sp)\n"          /* argc */
    "  addi a1, sp, 8\n"        /* argv */
    "  andi sp, sp, -16\n"
    "  call cmain\n"
    "1: j 1b\n");
