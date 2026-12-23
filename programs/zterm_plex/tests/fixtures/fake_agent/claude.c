/*
 * Native stand-in agent for tests/zterm_runner_qa.py on macOS.
 *
 * The runner decides a pane holds an agent by its foreground process's name.
 * On Darwin that name (proc_name) is the executable's file name, so the
 * Python stand-in next to this file reads as its interpreter ("Python"),
 * never "claude"; the harness compiles this file to a binary named `claude`
 * instead. It behaves exactly like the Python one: raw mode, bracketed paste
 * on, every byte received appended to the log named by argv[1] and echoed
 * with the paste brackets removed and CR shown as CR LF.
 *
 * It asks for focus reports and, like a TUI, takes them for itself: they are
 * neither logged nor echoed.
 *
 * argv[2] picks another kind of agent: "line" never touches the terminal and
 * exits after 4 s (a print-mode run); "plain" asks for neither bracketed
 * paste nor focus reports; "nofocus" for bracketed paste only; "stall" reads the start of the first message and then nothing for
 * 4 s. Words in a message make it leave the way a real one can:
 *   AGENT-QUIT  once submitted, reads once more 40 ms later, exits 200 ms on
 *   AGENT-DEAF  once submitted, reads nothing more, puts the terminal back
 *               1 s later and exits 300 ms after that
 *   AGENT-GONE  the same, exiting the moment the terminal is back
 *   AGENT-MUTE  shows nothing, exits 150 ms after the paste
 */
#include <fcntl.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static void put(const char *b, size_t n) {
    while (n > 0) {
        ssize_t w = write(1, b, n);
        if (w <= 0) return;
        b += w;
        n -= (size_t)w;
    }
}

static void echo(const char *b, size_t n) {
    size_t i = 0;
    while (i < n) {
        if (n - i >= 6 && (memcmp(b + i, "\x1b[200~", 6) == 0 || memcmp(b + i, "\x1b[201~", 6) == 0)) {
            i += 6;
        } else if (b[i] == '\r') {
            put("\r\n", 2);
            i += 1;
        } else {
            put(b + i, 1);
            i += 1;
        }
    }
}

static struct termios found;
static int have_found;

/* Leave as a TUI does: bracketed paste off, the terminal as it was. Input
 * nobody read stays queued (TCSANOW), for whoever reads next. */
static int leave(void) {
    put("\x1b[?1004l\x1b[?2004l\r\n", 18);
    if (have_found) tcsetattr(0, TCSANOW, &found);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2) return 2;
    const char *mode = argc > 2 ? argv[2] : "";
    if (strcmp(mode, "line") == 0) {
        put("fake-claude ready> ", 19);
        sleep(4);
        return 0;
    }
    struct termios t;
    if (tcgetattr(0, &t) == 0) {
        found = t;
        have_found = 1;
        cfmakeraw(&t);
        tcsetattr(0, TCSAFLUSH, &t);
    }
    int log = open(argv[1], O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (log < 0) return 1;
    const char ready[] = "\x1b[?2004hfake-claude ready> ";
    if (*mode == 0 || strcmp(mode, "stall") == 0) put("\x1b[?1004h", 8);
    if (strcmp(mode, "plain") == 0) put(ready + 8, sizeof ready - 9);
    else put(ready, sizeof ready - 1);
    char buf[65536];
    int quit = 0, deaf = 0, gone = 0, stall = strcmp(mode, "stall") == 0;
    for (;;) {
        ssize_t n = read(0, buf, sizeof buf);
        if (n <= 0) break;
        for (char *p = buf; p + 3 <= buf + n;) {
            if (memcmp(p, "\x1b[I", 3) == 0 || memcmp(p, "\x1b[O", 3) == 0) {
                memmove(p, p + 3, (size_t)(buf + n - p - 3));
                n -= 3;
            } else p++;
        }
        if (write(log, buf, (size_t)n) != n) return 1;
        if (memmem(buf, (size_t)n, "AGENT-MUTE", 10)) { usleep(150 * 1000); return leave(); }
        echo(buf, (size_t)n);
        if (stall) { stall = 0; sleep(4); }
        if (memmem(buf, (size_t)n, "AGENT-QUIT", 10)) quit = 1;
        if (memmem(buf, (size_t)n, "AGENT-DEAF", 10)) deaf = 1;
        if (memmem(buf, (size_t)n, "AGENT-GONE", 10)) gone = 1;
        if ((quit || deaf || gone) && memchr(buf, '\r', (size_t)n)) {
            if (gone) { sleep(1); return leave(); }
            if (deaf) { sleep(1); leave(); usleep(300 * 1000); return 0; }
            usleep(40 * 1000);
            fcntl(0, F_SETFL, O_NONBLOCK);
            (void)!read(0, buf, sizeof buf);
            fcntl(0, F_SETFL, 0);
            usleep(200 * 1000);
            return leave();
        }
    }
    return 0;
}
