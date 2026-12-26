/* New processes, signals and the end of a debugger while threads run into a breakpoint. */
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile int turns, signals;
static int trapped, other, lost;

__attribute__((noinline)) void here(int n) { turns += n; }
__attribute__((noinline)) void nobody(void) { turns = 0; }

static void *hits(void *p)
{
    for (;;) {
        here(1);
        usleep(100);
    }
    return p;
}

static void on_signal(int s) { signals += s == SIGURG; }

/* Sends one signal after the other to a thread, and waits for each. */
static void *sender(void *p)
{
    for (;;) {
        int before = signals;
        pthread_kill(*(pthread_t *)p, SIGURG);
        for (int i = 0; signals == before; i++) {
            if (i == 3000)
                lost = 1;
            usleep(100);
        }
    }
}

static void count(int status)
{
    if (WIFSIGNALED(status) && WTERMSIG(status) == SIGTRAP)
        __atomic_fetch_add(&trapped, 1, __ATOMIC_SEQ_CST);
    else if (status)
        __atomic_fetch_add(&other, 1, __ATOMIC_SEQ_CST);
}

static void *vforks(void *p)
{
    for (int i = 0; i < (int)(long)p; i++) {
        int status = 0;
        pid_t c = vfork();
        if (c == 0) {
            here(1);
            _exit(0);
        }
        waitpid(c, &status, 0);
        count(status);
    }
    return NULL;
}

/* The first thread is gone by then. */
static void *ends(void *p)
{
    usleep(300000);
    nobody();
    if (p)
        execl("/proc/thread-self/exe", "forks", "fork", "3", (char *)NULL);
    _exit(5);
    return p;
}

int main(int argc, char **argv)
{
    pthread_t t[4], s, v[2];
    const char *mode = argc > 1 ? argv[1] : "fork";
    int n = argc > 2 ? atoi(argv[2]) : 100;
    signal(SIGURG, on_signal);
    for (int i = 0; i < (strcmp(mode, "fork") ? 4 : 3); i++)
        pthread_create(&t[i], NULL, hits, NULL);
    if (!strcmp(mode, "fork"))
        for (int i = 0; i < n; i++) {
            int status = 0;
            pid_t c = fork();
            if (c == 0) {
                here(1);
                _exit(0);
            }
            waitpid(c, &status, 0);
            count(status);
        }
    if (!strcmp(mode, "vfork")) {
        for (int i = 0; i < 2; i++)
            pthread_create(&v[i], NULL, vforks, (void *)(long)n);
        for (int i = 0; i < 2; i++)
            pthread_join(v[i], NULL);
    }
    if (!strcmp(mode, "spin")) {
        struct timespec a, b;
        pthread_create(&s, NULL, sender, &t[0]);
        clock_gettime(CLOCK_MONOTONIC, &a);
        do {
            usleep(1000);
            clock_gettime(CLOCK_MONOTONIC, &b);
        } while ((b.tv_sec - a.tv_sec) * 1000 + (b.tv_nsec - a.tv_nsec) / 1000000 < n && !lost);
    }
    if (!strncmp(mode, "leader", 6)) {
        pthread_create(&s, NULL, ends, mode[6] ? (void *)mode : NULL);
        pthread_exit(NULL);
    }
    printf("trapped %d, other %d, lost %d\n", trapped, other, lost);
    fflush(stdout);
    _exit(0);
}
