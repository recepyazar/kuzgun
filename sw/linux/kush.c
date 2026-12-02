/* kush: a tiny interactive shell for Kuzgun Linux bring-up (no libc, raw
 * syscalls).  Runs as /init from the external initrd (scripts/build_utest.sh);
 * the testbench feeds the terminal to the UART with +uart-rx.
 * Commands: see `help` (files: ls, cat, pwd, cd, mkdir, rmdir, rm, touch,
 * mv, cp, echo text > file; system: uname, cycles, primes, utest, poweroff).
 * The root file system is the initramfs (in memory, writable). */
typedef unsigned long u64;
typedef long i64;

#define SYS_getcwd 17
#define SYS_mkdirat 34
#define SYS_unlinkat 35
#define SYS_chdir 49
#define SYS_renameat2 276
#define AT_REMOVEDIR 0x200
#define O_WRONLY 01
#define O_CREAT 0100
#define O_TRUNC 01000
#define O_APPEND 02000
#define SYS_getdents64 61
#define SYS_openat 56
#define SYS_close 57
#define SYS_read 63
#define SYS_write 64
#define SYS_exit 93
#define SYS_wait4 260
#define SYS_clone 220
#define SYS_execve 221
#define SYS_uname 160
#define SYS_mount 40
#define SYS_reboot 142
#define SYS_ioctl 29
#define SYS_nanosleep 101
#define AT_FDCWD -100
#define TCSBRK 0x5409

static i64 sc(i64 n, i64 a, i64 b, i64 c, i64 d, i64 e) {
  register i64 a0 asm("a0") = a, a1 asm("a1") = b, a2 asm("a2") = c, a3 asm("a3") = d,
                                 a4 asm("a4") = e, a7 asm("a7") = n;
  asm volatile("ecall" : "+r"(a0) : "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a7) : "memory");
  return a0;
}
void *memset(void *d, int c, unsigned long n) { char *p = d; while (n--) *p++ = (char)c; return d; }
void *memcpy(void *d, const void *s, unsigned long n) { char *p = d; const char *q = s; while (n--) *p++ = *q++; return d; }

static unsigned long slen(const char *s) { unsigned long n = 0; while (s[n]) n++; return n; }
static void out(const char *s) { sc(SYS_write, 1, (i64)s, (i64)slen(s), 0, 0); }
static void outu(u64 v) {
  char b[24]; int i = 23; b[i] = 0;
  do { b[--i] = '0' + v % 10; v /= 10; } while (v);
  out(&b[i]);
}
static int streq(const char *a, const char *b) { while (*a && *a == *b) { a++; b++; } return *a == *b; }
static u64 atou(const char *s) { u64 v = 0; while (*s >= '0' && *s <= '9') v = v * 10 + (u64)(*s++ - '0'); return v; }

static int readline(char *buf, int max) {
  int n = 0;
  for (;;) {
    char c;
    if (sc(SYS_read, 0, (i64)&c, 1, 0, 0) != 1) continue;
    if (c == '\r' || c == '\n') { out("\n"); buf[n] = 0; return n; }
    if ((c == 127 || c == 8) && n > 0) { n--; out("\b \b"); continue; }
    if (n < max - 1 && c >= 32) { buf[n++] = c; char e[2] = { c, 0 }; out(e); }
  }
}

static void cmd_uname(void) {
  static char u[6 * 65];
  if (sc(SYS_uname, (i64)u, 0, 0, 0, 0)) { out("uname failed\n"); return; }
  for (int i = 0; i < 5; i++) { out(u + i * 65); out(i < 4 ? " " : "\n"); }
}
static void cmd_cat(const char *path) {
  i64 fd = sc(SYS_openat, AT_FDCWD, (i64)path, 0, 0, 0);
  if (fd < 0) { out("cat: cannot open "); out(path); out("\n"); return; }
  static char b[512];
  i64 n;
  while ((n = sc(SYS_read, fd, (i64)b, sizeof b, 0, 0)) > 0) sc(SYS_write, 1, (i64)b, n, 0, 0);
  sc(SYS_close, fd, 0, 0, 0, 0);
}
static void err(const char *cmd, const char *what, i64 r) {
  out(cmd); out(": "); out(what); out(" (error "); outu((u64)-r); out(")\n");
}
static void cmd_ls(const char *path) {
  i64 fd = sc(SYS_openat, AT_FDCWD, (i64)path, 0x10000 /* O_DIRECTORY */, 0, 0);
  if (fd < 0) { out("ls: cannot open "); out(path); out("\n"); return; }
  static char b[1024];
  i64 n;
  while ((n = sc(SYS_getdents64, fd, (i64)b, sizeof b, 0, 0)) > 0) {
    for (i64 off = 0; off < n;) {
      unsigned short reclen = *(unsigned short *)(b + off + 16);
      unsigned char type = (unsigned char)b[off + 18];
      out(b + off + 19);
      if (type == 4) out("/");                 /* DT_DIR */
      out("  ");
      off += reclen;
    }
  }
  out("\n");
  sc(SYS_close, fd, 0, 0, 0, 0);
}
static void cmd_primes(u64 lim) {
  u64 cnt = 0, sum = 0;
  for (u64 n = 2; n < lim; n++) {
    int p = 1;
    for (u64 d = 2; d * d <= n; d++) if (n % d == 0) { p = 0; break; }
    if (p) { cnt++; sum += n; }
  }
  out("primes < "); outu(lim); out(": "); outu(cnt); out(" (sum "); outu(sum); out(")\n");
}
static void cmd_run(const char *path) {
  i64 pid = sc(SYS_clone, 17, 0, 0, 0, 0);
  if (pid == 0) {
    const char *argv[] = { path, 0 };
    const char *envp[] = { 0 };
    sc(SYS_execve, (i64)path, (i64)argv, (i64)envp, 0, 0);
    out("exec failed\n");
    for (;;) sc(SYS_exit, 127, 0, 0, 0, 0);
  }
  int st = 0;
  sc(SYS_wait4, pid, (i64)&st, 0, 0, 0);
  out("exit status "); outu((u64)((st >> 8) & 0xff)); out("\n");
}
static void cmd_pwd(void) {
  static char b[256];
  if (sc(SYS_getcwd, (i64)b, sizeof b, 0, 0, 0) < 0) { out("pwd: failed\n"); return; }
  out(b); out("\n");
}
static void cmd_simple(const char *cmd, const char *arg) {
  i64 r;
  if (!*arg) { out(cmd); out(": missing name\n"); return; }
  if (streq(cmd, "cd"))         r = sc(SYS_chdir, (i64)arg, 0, 0, 0, 0);
  else if (streq(cmd, "mkdir")) r = sc(SYS_mkdirat, AT_FDCWD, (i64)arg, 0755, 0, 0);
  else if (streq(cmd, "rmdir")) r = sc(SYS_unlinkat, AT_FDCWD, (i64)arg, AT_REMOVEDIR, 0, 0);
  else if (streq(cmd, "rm"))    r = sc(SYS_unlinkat, AT_FDCWD, (i64)arg, 0, 0, 0);
  else {                                                     /* touch */
    r = sc(SYS_openat, AT_FDCWD, (i64)arg, O_WRONLY | O_CREAT, 0644, 0);
    if (r >= 0) { sc(SYS_close, r, 0, 0, 0, 0); r = 0; }
  }
  if (r < 0) err(cmd, arg, r);
}
/* split "a b" into two words (b may be empty) */
static char *second(char *a) {
  while (*a && *a != ' ') a++;
  if (!*a) return a;
  *a++ = 0;
  while (*a == ' ') a++;
  return a;
}
static void cmd_mv(char *arg) {
  char *to = second(arg);
  if (!*arg || !*to) { out("mv: usage: mv <from> <to>\n"); return; }
  i64 r = sc(SYS_renameat2, AT_FDCWD, (i64)arg, AT_FDCWD, (i64)to, 0);
  if (r < 0) err("mv", arg, r);
}
static void cmd_cp(char *arg) {
  char *to = second(arg);
  if (!*arg || !*to) { out("cp: usage: cp <from> <to>\n"); return; }
  i64 in = sc(SYS_openat, AT_FDCWD, (i64)arg, 0, 0, 0);
  if (in < 0) { err("cp", arg, in); return; }
  i64 o = sc(SYS_openat, AT_FDCWD, (i64)to, O_WRONLY | O_CREAT | O_TRUNC, 0644, 0);
  if (o < 0) { err("cp", to, o); sc(SYS_close, in, 0, 0, 0, 0); return; }
  static char b[512];
  i64 n;
  while ((n = sc(SYS_read, in, (i64)b, sizeof b, 0, 0)) > 0) sc(SYS_write, o, (i64)b, n, 0, 0);
  sc(SYS_close, in, 0, 0, 0, 0); sc(SYS_close, o, 0, 0, 0, 0);
}
/* echo text, echo text > file, echo text >> file */
static void cmd_echo(char *arg) {
  char *r = arg;
  while (*r && *r != '>') r++;
  if (!*r) { out(arg); out("\n"); return; }
  int app = r[1] == '>';
  char *end = r;
  while (end > arg && end[-1] == ' ') end--;
  *end = 0;
  char *file = r + (app ? 2 : 1);
  while (*file == ' ') file++;
  if (!*file) { out("echo: missing file name\n"); return; }
  i64 fd = sc(SYS_openat, AT_FDCWD, (i64)file, O_WRONLY | O_CREAT | (app ? O_APPEND : O_TRUNC), 0644, 0);
  if (fd < 0) { err("echo", file, fd); return; }
  sc(SYS_write, fd, (i64)arg, (i64)slen(arg), 0, 0);
  sc(SYS_write, fd, (i64)"\n", 1, 0, 0);
  sc(SYS_close, fd, 0, 0, 0, 0);
}
static void cmd_help(void) {
  out("Files (the root file system is in memory and writable):\n"
      "  ls [dir]          list a directory (directories end with /)\n"
      "  cat <file>        print a file, e.g. cat /proc/cpuinfo\n"
      "  pwd               print the current directory\n"
      "  cd <dir>          change directory\n"
      "  mkdir <dir>       create a directory\n"
      "  rmdir <dir>       remove an empty directory\n"
      "  touch <file>      create an empty file\n"
      "  rm <file>         remove a file\n"
      "  mv <from> <to>    rename / move\n"
      "  cp <from> <to>    copy a file\n"
      "  echo <text>       print text; echo <text> > <file> writes, >> appends\n"
      "System:\n"
      "  uname             kernel name and version\n"
      "  cycles            cycles and instructions retired so far\n"
      "  primes [n]        count the primes below n (default 2000): a small workload\n"
      "  utest             run the user-space tests (fork, pipe, signals, mmap, ...)\n"
      "  poweroff          shut Linux down and end the simulation\n");
}
static void cmd_cycles(void) {
  u64 c, i;
  asm volatile("rdcycle %0" : "=r"(c));
  asm volatile("rdinstret %0" : "=r"(i));
  out("cycle "); outu(c); out("  instret "); outu(i); out("\n");
}

int cmain(void) {
  sc(SYS_mount, (i64)"proc", (i64)"/proc", (i64)"proc", 0, 0);
  out("\nkush: Kuzgun tiny shell. Type 'help'.\n");
  static char line[256];
  for (;;) {
    out("kuzgun# ");
    readline(line, sizeof line);
    char *arg = line;
    while (*arg && *arg != ' ') arg++;
    if (*arg) *arg++ = 0;
    if (line[0] == 0) continue;
    if (streq(line, "help")) cmd_help();
    else if (streq(line, "echo")) cmd_echo(arg);
    else if (streq(line, "pwd")) cmd_pwd();
    else if (streq(line, "cd") || streq(line, "mkdir") || streq(line, "rmdir") || streq(line, "rm") ||
             streq(line, "touch")) cmd_simple(line, arg);
    else if (streq(line, "mv")) cmd_mv(arg);
    else if (streq(line, "cp")) cmd_cp(arg);
    else if (streq(line, "uname")) cmd_uname();
    else if (streq(line, "ls")) cmd_ls(*arg ? arg : ".");
    else if (streq(line, "cat")) cmd_cat(arg);
    else if (streq(line, "primes")) cmd_primes(*arg ? atou(arg) : 2000);
    else if (streq(line, "utest")) cmd_run("/utest");
    else if (streq(line, "cycles")) cmd_cycles();
    else if (streq(line, "poweroff")) {
      sc(SYS_ioctl, 1, TCSBRK, 1, 0, 0);
      sc(SYS_reboot, 0xfee1dead, 672274793, 0x4321fedc, 0, 0);
    } else { out(line); out(": unknown command\n"); }
  }
}

asm(".globl _start\n_start:\n  andi sp, sp, -16\n  call cmain\n1: j 1b\n");
