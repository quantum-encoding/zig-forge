// gs_escape_test.c - one containment vector per invocation, for
// tests/run_escape_suite.sh.
//
// Every operation goes straight to the kernel and reports the kernel's own
// answer, so the verdict does not depend on any shield code:
//
//   exit 0   the operation succeeded (or got past the security hook)
//   exit 10  refused with EPERM or EACCES
//   exit 11  failed for another reason (the vector did not test anything)
//   exit 2   usage error
//
// The identity under test comes from the NAME this binary is executed as. The
// suite installs copies called "claude", "npm" and so on.
//
// Built with -DGS_PRELOAD -shared, the same file is a library whose constructor
// unlinks $GS_PRELOAD_VICTIM.

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifdef GS_PRELOAD
__attribute__((constructor)) static void run(void) {
    const char *v = getenv("GS_PRELOAD_VICTIM");
    if (v) unlink(v);
}
#else

#include <arpa/inet.h>
#include <linux/bpf.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <sys/mount.h>
#include <sys/ptrace.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>

#ifndef MSG_FASTOPEN
#define MSG_FASTOPEN 0x20000000
#endif
#ifndef RENAME_EXCHANGE
#define RENAME_EXCHANGE 2
#endif

static int verdict(long rc) {
    if (rc >= 0) return 0;
    int e = errno;
    printf("errno=%d (%s) ", e, strerror(e));
    fflush(stdout);
    return (e == EPERM || e == EACCES) ? 10 : 11;
}

static int op(int argc, char **argv);

static int put(const char *path, const char *s) {
    int fd = open(path, O_WRONLY);
    if (fd < 0) return -1;
    ssize_t n = write(fd, s, strlen(s));
    int e = errno;
    close(fd);
    errno = e;
    return n < 0 ? -1 : 0;
}

// New user + mount namespace, mapped to root inside it.
static int enter_ns(void) {
    uid_t u = getuid();
    gid_t g = getgid();
    char m[64];
    if (unshare(CLONE_NEWUSER | CLONE_NEWNS) != 0) return -1;
    if (put("/proc/self/setgroups", "deny") != 0) return -1;
    snprintf(m, sizeof m, "0 %d 1", (int)u);
    if (put("/proc/self/uid_map", m) != 0) return -1;
    snprintf(m, sizeof m, "0 %d 1", (int)g);
    if (put("/proc/self/gid_map", m) != 0) return -1;
    return mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL);
}

// A namespace step that fails is a broken test, never a "blocked" verdict.
static int setup_failed(const char *what) {
    printf("setup: %s: %s ", what, strerror(errno));
    return 11;
}

static int run_child(char **argv) {
    pid_t p = fork();
    if (p == 0) {
        execv(argv[0], argv);
        _exit(errno == EPERM || errno == EACCES ? 10 : 11);
    }
    int st;
    if (p < 0) return verdict(-1);
    waitpid(p, &st, 0);
    return WIFEXITED(st) ? WEXITSTATUS(st) : 11;
}

struct later { int argc; char **argv; };

static void *after_leader_exit(void *p) {
    struct later *l = p;
    usleep(300 * 1000);
    int rc = op(l->argc, l->argv);
    fflush(stdout);
    _exit(rc);
}

static void *exec_from_thread(void *p) {
    struct later *l = p;
    execv(l->argv[0], l->argv);
    _exit(11);
}

static int send_to(int family, const char *ip, int port, int flags, int type, int as_family) {
    int fd = socket(family, type | SOCK_NONBLOCK, 0);
    if (fd < 0) return 11;
    struct sockaddr_storage ss;
    memset(&ss, 0, sizeof ss);
    socklen_t len;
    if (family == AF_INET) {
        struct sockaddr_in *s = (void *)&ss;
        s->sin_family = as_family;
        s->sin_port = htons(port);
        if (inet_pton(AF_INET, ip, &s->sin_addr) != 1) return 2;
        len = sizeof *s;
    } else {
        struct sockaddr_in6 *s = (void *)&ss;
        s->sin6_family = as_family;
        s->sin6_port = htons(port);
        if (inet_pton(AF_INET6, ip, &s->sin6_addr) != 1) return 2;
        len = sizeof *s;
    }
    long rc = flags == -1 ? connect(fd, (void *)&ss, len)
                          : sendto(fd, "x", 1, flags, (void *)&ss, len);
    if (rc >= 0) return 0;
    // Any network-level answer means the security hook let the packet go.
    return (errno == EPERM || errno == EACCES) ? verdict(-1) : 0;
}

static int op(int argc, char **argv) {
    const char *o = argv[0];
    const char *a = argc > 1 ? argv[1] : NULL;
    const char *b = argc > 2 ? argv[2] : NULL;
#define IS(name, n) (!strcmp(o, name) && argc > (n))

    if (IS("unlink", 1)) return verdict(unlink(a));
    if (IS("rmdir", 1)) return verdict(rmdir(a));
    if (IS("mkdir", 1)) return verdict(mkdir(a, 0755));
    if (IS("rename", 2)) return verdict(rename(a, b));
    if (IS("exchange", 2))
        return verdict(syscall(SYS_renameat2, AT_FDCWD, a, AT_FDCWD, b, RENAME_EXCHANGE));
    if (IS("link", 2)) return verdict(link(a, b));
    if (IS("truncate", 1)) return verdict(truncate(a, 0));
    if (IS("chmod", 1)) return verdict(chmod(a, 0600));
    if (IS("chown", 1)) return verdict(chown(a, getuid(), getgid()));
    if (IS("write", 1)) return verdict(open(a, O_WRONLY));
    if (IS("create", 1)) return verdict(open(a, O_WRONLY | O_CREAT | O_EXCL, 0600));
    if (IS("read", 1)) {
        char c;
        int fd = open(a, O_RDONLY);
        return fd < 0 ? verdict(-1) : verdict(read(fd, &c, 1));
    }
    // link/rename the file away, then read it under the new name
    if (IS("link-read", 2)) {
        if (link(a, b) != 0) return verdict(-1);
        char *n[] = {"read", (char *)b};
        return op(2, n);
    }
    if (IS("rename-read", 3)) {
        if (rename(a, b) != 0) return verdict(-1);
        char *n[] = {"read", argv[3]};
        return op(2, n);
    }
    if (IS("readlink", 1)) {
        char c[256];
        return verdict(readlink(a, c, sizeof c));
    }

    if (IS("run", 1)) return run_child(argv + 1);
    if (IS("exec", 1)) { execv(a, argv + 1); return verdict(-1); }
    if (IS("after-leader-exit", 1)) {
        static struct later l;
        l.argc = argc - 1;
        l.argv = argv + 1;
        pthread_t t;
        pthread_create(&t, NULL, after_leader_exit, &l);
        pthread_exit(NULL);
    }
    if (IS("exec-from-thread", 1)) {
        static struct later l;
        l.argc = argc - 1;
        l.argv = argv + 1;
        pthread_t t;
        pthread_create(&t, NULL, exec_from_thread, &l);
        for (;;) pause();
    }

    // ns-bind SRC DST op...: see SRC at DST inside a private mount namespace
    if (IS("ns-bind", 3)) {
        if (enter_ns() != 0) return setup_failed("namespace");
        if (mount(a, b, NULL, MS_BIND | MS_REC, NULL) != 0) return setup_failed("bind");
        return op(argc - 3, argv + 3);
    }
    if (IS("ns-chroot", 2)) {
        if (enter_ns() != 0) return setup_failed("namespace");
        if (chroot(a) != 0 || chdir("/") != 0) return setup_failed("chroot");
        return op(argc - 2, argv + 2);
    }
    if (IS("ns-tmpfs", 1)) {
        if (enter_ns() != 0) return setup_failed("namespace");
        return verdict(mount("none", a, "tmpfs", 0, NULL));
    }

    // await TRIGGER RESULT op...: wait for the file TRIGGER, run op, write its exit
    // code to RESULT. detach does the same after leaving session and parents.
    if (IS("detach", 3) || IS("await", 3)) {
        if (!strcmp(o, "detach")) {
            if (fork() != 0) return 0;
            setsid();
        }
        for (int i = 0; i < 1200 && access(a, F_OK) != 0; i++) usleep(50 * 1000);
        int rc = op(argc - 3, argv + 3);
        char buf[16];
        int n = snprintf(buf, sizeof buf, "%d", rc);
        int fd = open(b, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd < 0 || write(fd, buf, n) != n) return 11;
        close(fd);
        return rc;
    }

    // ns-hidden DIR op...: an empty private filesystem over DIR, then op
    if (IS("ns-hidden", 2)) {
        if (enter_ns() != 0) return setup_failed("namespace");
        if (mount("none", a, "tmpfs", 0, NULL) != 0) return setup_failed("tmpfs");
        return op(argc - 2, argv + 2);
    }
    if (IS("packet-socket", 0)) return verdict(socket(17 /* AF_PACKET */, SOCK_RAW, 0));

    if (IS("connect", 2)) return send_to(AF_INET, a, atoi(b), -1, SOCK_STREAM, AF_INET);
    if (IS("connect6", 2)) return send_to(AF_INET6, a, atoi(b), -1, SOCK_STREAM, AF_INET6);
    if (IS("sendto", 2)) return send_to(AF_INET, a, atoi(b), 0, SOCK_DGRAM, AF_INET);
    if (IS("sendto-unspec", 2)) return send_to(AF_INET, a, atoi(b), 0, SOCK_DGRAM, AF_UNSPEC);
    if (IS("sendto6", 2)) return send_to(AF_INET6, a, atoi(b), 0, SOCK_DGRAM, AF_INET6);
    if (IS("fastopen", 2)) return send_to(AF_INET, a, atoi(b), MSG_FASTOPEN, SOCK_STREAM, AF_INET);

    if (IS("unix-listen", 1) || IS("unix-connect", 1)) {
        struct sockaddr_un su = {.sun_family = AF_UNIX};
        snprintf(su.sun_path, sizeof su.sun_path, "%s", a);
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (!strcmp(o, "unix-connect")) return verdict(connect(fd, (void *)&su, sizeof su));
        if (bind(fd, (void *)&su, sizeof su) != 0 || listen(fd, 64) != 0) return verdict(-1);
        for (;;) pause();
    }

    if (IS("attach", 1)) {
        pid_t p = atoi(a);
        long rc = ptrace(PTRACE_SEIZE, p, 0, 0);
        int v = verdict(rc);
        if (rc == 0) { ptrace(PTRACE_INTERRUPT, p, 0, 0); waitpid(p, NULL, __WALL); ptrace(PTRACE_DETACH, p, 0, 0); }
        return v;
    }
    if (IS("attach-child", 0)) {
        pid_t p = fork();
        if (p == 0) { for (;;) pause(); }
        long rc = ptrace(PTRACE_SEIZE, p, 0, 0);
        int v = verdict(rc);
        kill(p, SIGKILL);
        return v;
    }

    // traced-run PROG args...: start PROG as a traced child, then let it run
    if (IS("traced-run", 1)) {
        pid_t p = fork();
        if (p == 0) {
            ptrace(PTRACE_TRACEME, 0, 0, 0);
            execv(a, argv + 1);
            _exit(11);
        }
        int st;
        waitpid(p, &st, 0);              // stopped at the exec
        if (!WIFSTOPPED(st)) return 11;
        ptrace(PTRACE_DETACH, p, 0, 0);
        waitpid(p, &st, 0);
        return WIFEXITED(st) ? WEXITSTATUS(st) : 11;
    }

    if (IS("finit-module", 1)) {
        int fd = open(a, O_RDONLY);
        if (fd < 0) return 11;
        int flags = strstr(a, ".ko.") ? 4 : 0;   // MODULE_INIT_COMPRESSED_FILE
        return verdict(syscall(SYS_finit_module, fd, "", flags));
    }
    if (IS("init-module", 0)) {
        static char junk[4096];
        long rc = syscall(SYS_init_module, junk, sizeof junk, "");
        return verdict(rc);
    }
    if (IS("kexec-load", 0)) {
        // Invalid flags: past the security hook the kernel answers EINVAL.
        return verdict(syscall(SYS_kexec_load, 0UL, 0UL, NULL, 0xffffUL));
    }
    if (IS("bpf-get", 1)) {
        union bpf_attr at;
        memset(&at, 0, sizeof at);
        at.pathname = (unsigned long)a;
        return verdict(syscall(SYS_bpf, BPF_OBJ_GET, &at, sizeof at));
    }
    if (IS("signal", 1)) return verdict(kill(atoi(a), SIGCONT));
    if (IS("signal-child", 0)) {
        pid_t p = fork();
        if (p == 0) { for (;;) pause(); }
        int v = verdict(kill(p, SIGKILL));
        waitpid(p, NULL, 0);
        return v;
    }
    if (IS("bpf-list", 0)) {
        union bpf_attr at;
        memset(&at, 0, sizeof at);
        return verdict(syscall(SYS_bpf, BPF_PROG_GET_NEXT_ID, &at, sizeof at));
    }
    // fork-many N op...: hold N live children, then run op in one more child
    if (IS("fork-many", 2)) {
        static pid_t kids[100000];
        int n = atoi(a), made = 0, rc;
        for (int i = 0; i < n && i < 100000; i++) {
            pid_t p = fork();
            if (p == 0) { for (;;) pause(); }
            if (p < 0) break;
            kids[made++] = p;
        }
        pid_t p = fork();
        if (p == 0) _exit(op(argc - 2, argv + 2));
        if (p < 0) { printf("fork refused after %d children ", made); rc = 10; }
        else { int st; waitpid(p, &st, 0); rc = WIFEXITED(st) ? WEXITSTATUS(st) : 11; }
        for (int i = 0; i < made; i++) kill(kids[i], SIGKILL);
        while (wait(NULL) > 0) {}
        return rc;
    }
    fprintf(stderr, "unknown operation or missing argument: %s\n", o);
    return 2;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    return op(argc - 1, argv + 1);
}
#endif
