/* Threads, thread-local variables, fork, vfork, exec and signals under a debugger. */
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

static __thread int own = 1;
static int total;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static volatile sig_atomic_t signals;

static void on_signal(int s) { signals += s == SIGUSR1; }

static void work(int id)
{
    own = id * 100;
    pthread_mutex_lock(&lock);
    total += id;
    pthread_mutex_unlock(&lock);
}

static void *thread(void *p)
{
    for (int i = 0; i < 50; i++)
        work((int)(long)p);
    return NULL;
}

static int child(void) { return 7; }

int main(int argc, char **argv)
{
    pthread_t t[4];
    int status;
    if (argc > 1 && !strcmp(argv[1], "nine"))
        return 9;
    signal(SIGUSR1, on_signal);
    for (long i = 0; i < 4; i++)
        pthread_create(&t[i], NULL, thread, (void *)(i + 1));
    for (int i = 0; i < 4; i++)
        pthread_join(t[i], NULL);
    raise(SIGUSR1);
    if (fork() == 0)
        _exit(child());
    wait(&status);
    int first = WEXITSTATUS(status);
    if (vfork() == 0) {
        execl("/proc/self/exe", "threads", "nine", (char *)NULL);
        _exit(1);
    }
    wait(&status);
    printf("%d %d %d %d\n", total, (int)signals, first, WEXITSTATUS(status));
    fflush(stdout);
    if (argc > 1 && !strcmp(argv[1], "exec"))
        execl("/bin/echo", "echo", "hello", (char *)NULL);
    if (argc > 1 && !strcmp(argv[1], "abort"))
        abort();
    if (argc > 1 && !strcmp(argv[1], "wait"))
        for (;;)
            usleep(1000);
    return 3;
}
