// What a tracer has to follow: fork, vfork, threads, execve by a thread that is not the
// first, job control, and ends by signals.
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static void *add(void *p) {
    getppid();
    return p;
}

static void *replace(void *p) {
    execl("/bin/echo", "echo", "from a thread", (char *)0);
    return p;
}

int main(void) {
    int s;
    pthread_t t[4];
    for (int i = 0; i < 4; i++) pthread_create(&t[i], 0, add, 0);
    for (int i = 0; i < 4; i++) pthread_join(t[i], 0);
    pid_t p;
    char *a[] = {"true", 0};
    posix_spawn(&p, "/bin/true", 0, 0, a, environ);
    waitpid(p, &s, 0);
    if (!(p = fork())) {
        raise(SIGSTOP);
        _exit(7);
    }
    waitpid(p, &s, WUNTRACED);
    kill(p, SIGCONT);
    waitpid(p, &s, 0);
    if (!(p = fork())) {
        pthread_create(&t[0], 0, replace, 0);
        pause();
    }
    waitpid(p, &s, 0);
    printf("%x\n", s);
    if (!(p = fork())) *(volatile int *)16 = 1;
    waitpid(p, &s, 0);
    printf("%x\n", s & 0x7f);
    return 5;
}
