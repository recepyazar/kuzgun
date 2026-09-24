/* Minimal /init for Kuzgun Linux bring-up: no libc, raw RISC-V syscalls.
 * Prints a banner, reads /proc/cpuinfo if procfs is available, runs a small
 * compute loop and a syscall loop in user mode (run with +uart-ts to time
 * them) and powers off (reboot syscall). */
typedef unsigned long u64;

static long sys3(long n, long a, long b, long c) {
  register long a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a7 asm("a7") = n;
  asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a7) : "memory");
  return a0;
}
static long sys5(long n, long a, long b, long c, long d, long e) {
  register long a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d, a4 asm("a4") = e,
                a7 asm("a7") = n;
  asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a7) : "memory");
  return a0;
}
static long sys4(long n, long a, long b, long c, long d) {
  register long a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d, a7 asm("a7") = n;
  asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a7) : "memory");
  return a0;
}
#define SYS_openat 56
#define SYS_close 57
#define SYS_read 63
#define SYS_write 64
#define SYS_exit 93
#define SYS_reboot 142
#define SYS_ioctl 29
#define SYS_mount 40
#define SYS_nanosleep 101
#define SYS_getppid 173
#define TCSBRK 0x5409
#define AT_FDCWD -100

static unsigned long slen(const char *s) { unsigned long n = 0; while (s[n]) n++; return n; }
static void puts_(const char *s) { sys3(SYS_write, 1, (long)s, (long)slen(s)); }
static void putu(u64 v) {
  char b[24]; int i = 23; b[i] = 0;
  do { b[--i] = '0' + v % 10; v /= 10; } while (v);
  puts_(&b[i]);
}

void _start(void) {
  puts_("\n[init] Hello from user space on Kuzgun (RV64GC OoO)!\n");
  sys5(SYS_mount, (long)"proc", (long)"/proc", (long)"proc", 0, 0);
  long fd = sys4(SYS_openat, AT_FDCWD, (long)"/proc/cpuinfo", 0, 0);
  if (fd >= 0) {
    static char buf[1024];
    long n = sys3(SYS_read, fd, (long)buf, sizeof(buf) - 1);
    if (n > 0) sys3(SYS_write, 1, (long)buf, n);
    sys3(SYS_close, fd, 0, 0);
  }
  /* a little user-mode work: sum of primes below 2000 */
  u64 sum = 0;
  for (u64 n = 2; n < 2000; n++) {
    int p = 1;
    for (u64 d = 2; d * d <= n; d++) if (n % d == 0) { p = 0; break; }
    if (p) sum += n;
  }
  puts_("[init] sum of primes < 2000 = "); putu(sum); puts_(" (expected 277050)\n");
  /* syscall round trips (trap entry/exit path) */
  puts_("[init] syscall loop start\n");
  long acc = 0;
  for (int i = 0; i < 5000; i++) acc += sys3(SYS_getppid, 0, 0, 0);
  puts_("[init] 5000 getppid() done, sum "); putu((u64)acc); puts_("\n");
  puts_("[init] done, powering off\n");
  sys3(SYS_ioctl, 1, TCSBRK, 1);                 /* tcdrain: wait for the UART to drain */
  { long ts[2] = {0, 200000000}; sys3(SYS_nanosleep, (long)ts, 0, 0); }
  sys4(SYS_reboot, 0xfee1dead, 672274793, 0x4321fedc, 0);   /* LINUX_REBOOT_CMD_POWER_OFF */
  for (;;) sys3(SYS_exit, 0, 0, 0);
}
