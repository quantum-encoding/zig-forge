/* What live.py runs in the jail: tries one thing and prints what came of it. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/ptrace.h>
#include <sys/resource.h>
#include <sys/shm.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static void say(const char *what, long r) { printf("%s: %s\n", what, r < 0 ? strerror(errno) : "ok"); }
static size_t mib(const char *s) { return strtoul(s, 0, 0) << 20; }
static void fill(const char *what, char *p, size_t n) {
    if (p == MAP_FAILED || !p) { printf("%s: %s\n", what, strerror(errno)); return; }
    memset(p, 1, n);
    printf("%s: ok\n", what);
}

int main(int c, char **v) {
    const char *w = c > 1 ? v[1] : "", *a = c > 2 ? v[2] : "";
    setvbuf(stdout, 0, _IONBF, 0);
#define IS(x) (!strcmp(w, x))
    if (IS("status")) {
        char b[8192]; int f = open("/proc/self/status", O_RDONLY); long n = read(f, b, sizeof b - 1);
        b[n > 0 ? n : 0] = 0; fputs(b, stdout);
    } else if (IS("caps1")) {
        char l[200]; unsigned long x; FILE *f = fopen("/proc/1/status", "r");
        while (f && fgets(l, sizeof l, f)) if (sscanf(l, "Cap%*[IPE]%*[nhrmf]: %lx", &x) == 1) printf("%.6s: %lx ", l, x);
        puts("");
    } else if (IS("ids")) printf("pid %d uid %d gid %d\n", getpid(), getuid(), getgid());
    else if (IS("write")) say("write", open(a, O_WRONLY | O_CREAT, 0644));
    else if (IS("read")) {
        char b[100]; int f = open(a, O_RDONLY); long n = f < 0 ? -1 : read(f, b, 99);
        if (n < 0) say("read", -1); else printf("read %ld: %.*s\n", n, (int)n, b);
    } else if (IS("fds")) { for (int i = 3; i < 1000; i++) if (fcntl(i, F_GETFD) >= 0) printf("fd %d\n", i); puts("end"); }
    else if (IS("std")) { int n = 0; for (int i = 0; i < 3; i++) n += fcntl(i, F_GETFD) >= 0; return n; }
    else if (IS("files")) { int n = 0; while (n < 100000 && dup(0) >= 0) n++; printf("%d\n", n + 3); }
    else if (IS("raise")) { struct rlimit r = {1 << 20, 1 << 20}; say("raise", setrlimit(RLIMIT_NOFILE, &r)); }
    else if (IS("heap")) fill(w, mmap(0, mib(a), 3, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0), mib(a));
    else if (IS("shared")) fill(w, mmap(0, mib(a), 3, MAP_SHARED | MAP_ANONYMOUS, -1, 0), mib(a));
    else if (IS("grows")) fill(w, mmap(0, mib(a), 3, MAP_PRIVATE | MAP_ANONYMOUS | MAP_GROWSDOWN, -1, 0), mib(a));
    else if (IS("zero")) { int f = open("/dev/zero", O_RDWR); if (f < 0) say(w, -1); else fill(w, mmap(0, mib(a), 3, MAP_SHARED, f, 0), mib(a)); }
    else if (IS("protect")) {
        char *p = mmap(0, mib(a), 0, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (mprotect(p, mib(a), 3)) say(w, -1); else fill(w, p, mib(a));
    } else if (IS("readonly")) {
        char *p = mmap(0, mib(a), PROT_READ, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        int f = open("/proc/self/mem", O_RDWR); if (f < 0) { say(w, -1); return 0; }
        char *b = malloc(1 << 20); memset(b, 1, 1 << 20);
        for (size_t i = 0; i < mib(a); i += 1 << 20) if (pwrite(f, b, 1 << 20, (off_t)(p + i)) < 0) { say(w, -1); return 0; }
        say(w, 0);
    } else if (IS("memfd")) { int f = memfd_create("x", 0); say(w, f < 0 ? -1 : 0); }
    else if (IS("shm")) say(w, shmget(IPC_PRIVATE, mib(a), IPC_CREAT | 0600));
    else if (IS("disk")) {
        int f = open(a, O_WRONLY | O_CREAT, 0600); char *b = calloc(1, 1 << 20); long n = 0;
        while (n < 100000 && write(f, b, 1 << 20) == 1 << 20) n++;
        printf("%ld\n", n);
    } else if (IS("forks")) {
        int n = 0; for (; n < 5000; n++) { pid_t p = fork(); if (p < 0) break; if (!p) { sleep(5); _exit(0); } }
        printf("%d\n", n); kill(-1, SIGKILL);
    } else if (IS("spin")) { signal(SIGXCPU, SIG_IGN); for (;;); }
    else if (IS("sleep")) { sleep(atoi(a)); puts("awake"); }
    else if (IS("ignore")) { for (int i = 1; i < 32; i++) signal(i, SIG_IGN); setsid(); if (fork()) pause(); for (;;) sleep(1); }
    else if (IS("exit")) return atoi(a);
    else if (IS("kill")) raise(atoi(a));
    else if (IS("tiocsti")) { for (const char *s = a; *s; s++) if (ioctl(0, TIOCSTI, s)) { say(w, -1); return 0; } say(w, 0); }
    else if (IS("ptrace")) say(w, syscall(SYS_ptrace, PTRACE_TRACEME, 0, 0, 0));
    else if (IS("uring")) { char p[200] = {0}; say(w, syscall(SYS_io_uring_setup, 4, p)); }
    else if (IS("userns")) say(w, unshare(CLONE_NEWUSER));
    else if (IS("cloneuser")) { long p = syscall(SYS_clone, CLONE_NEWUSER | SIGCHLD, 0, 0, 0, 0); if (!p) _exit(0); say(w, p); }
    else if (IS("clone3")) { unsigned long x[11] = {CLONE_NEWUSER, 0, 0, 0, SIGCHLD}; long p = syscall(SYS_clone3, x, sizeof x); if (!p) _exit(0); say(w, p); }
    else if (IS("i386")) { long r; __asm__ volatile("int $0x80" : "=a"(r) : "a"(20)); printf("i386: %ld\n", r); }
    else if (IS("x32")) printf("x32: %ld\n", syscall(0x40000000 + SYS_getpid));
    else if (IS("remount")) say(w, mount(0, "/", 0, MS_REMOUNT | MS_BIND, 0));
    else if (IS("umount")) say(w, umount2(a, MNT_DETACH));
    else if (IS("chroot")) say(w, chroot("/"));
    else if (IS("init")) { say("mem", open("/proc/1/mem", O_RDWR)); say("root", open("/proc/1/root/etc", O_RDONLY)); say("environ", open("/proc/1/environ", O_RDONLY)); }
    else if (IS("unix")) {
        struct sockaddr_un s = {AF_UNIX}; strncpy(s.sun_path, a, sizeof s.sun_path - 1);
        int f = socket(AF_UNIX, SOCK_STREAM, 0); say(w, f < 0 ? -1 : connect(f, (void *)&s, sizeof s));
    } else if (IS("mknod")) say(w, mknod(a, S_IFCHR | 0666, 1 << 8 | 5));
    else if (IS("setuid")) { execl(a, a, "-n", "id", "-u", (char *)0); say(w, -1); }
    else return 99;
    return 0;
}
