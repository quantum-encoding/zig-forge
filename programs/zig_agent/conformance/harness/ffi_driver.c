/* Drive an agent runtime through its C ABI (agent_ffi.h) for the conformance goldens.
 *
 *   ffi_driver CONFIG.json PLAN EVENTS.jsonl TRIGGERS.log
 *
 * CONFIG.json is passed to agent_create as is. EVENTS.jsonl receives every callback event,
 * one per line, flushed. TRIGGERS.log is the fake provider's trigger file (see
 * fake_provider.py); `*_on` steps wait for a line containing a substring there.
 *
 * PLAN is one step per line, run in order:
 *   send JSON           agent_send(JSON)            blocks until the turn's `done`
 *   confirm JSON        agent_confirm(JSON)         blocks until the resumed turn's `done`
 *   steer TEXT          agent_steer(TEXT) now
 *   steer_on SUB TEXT   arm: when TRIGGERS.log has a line containing SUB, agent_steer(TEXT)
 *   cancel_on SUB       arm: when TRIGGERS.log has a line containing SUB, agent_cancel()
 * In JSON and TEXT, {SESSION_ID} and {ACTION_ID} expand to the id of the last `session`
 * event and of the last `action_staged` / `client_tool` event. SUB is one word (no spaces);
 * `_` in SUB matches a space.
 *
 * Each blocking call's return code is written to stdout as `rc <step> <code>`.
 */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "agent_ffi.h"

static FILE *events_out;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static char session_id[256];
static char action_id[256];
static AgentHandle *handle;
static const char *triggers_path;

static void grab(const char *json, const char *type_marker, const char *key, char *dst, size_t cap) {
    if (!strstr(json, type_marker)) return;
    const char *k = strstr(json, key);
    if (!k) return;
    k += strlen(key);
    const char *end = strchr(k, '"');
    if (!end || (size_t)(end - k) >= cap) return;
    memcpy(dst, k, (size_t)(end - k));
    dst[end - k] = 0;
}

static void on_event(void *user_data, const char *event_json) {
    (void)user_data;
    pthread_mutex_lock(&mu);
    fputs(event_json, events_out);
    fputc('\n', events_out);
    fflush(events_out);
    grab(event_json, "\"type\":\"session\"", "\"id\":\"", session_id, sizeof session_id);
    grab(event_json, "\"type\":\"action_staged\"", "\"id\":\"", action_id, sizeof action_id);
    grab(event_json, "\"type\":\"client_tool\"", "\"id\":\"", action_id, sizeof action_id);
    pthread_mutex_unlock(&mu);
}

static char *expand(const char *in) {
    size_t cap = strlen(in) + 1024;
    char *out = malloc(cap);
    size_t o = 0;
    pthread_mutex_lock(&mu);
    for (const char *p = in; *p;) {
        const char *rep = NULL;
        size_t skip = 0;
        if (strncmp(p, "{SESSION_ID}", 12) == 0) rep = session_id, skip = 12;
        else if (strncmp(p, "{ACTION_ID}", 11) == 0) rep = action_id, skip = 11;
        if (rep) {
            size_t n = strlen(rep);
            if (o + n + 1 < cap) { memcpy(out + o, rep, n); o += n; }
            p += skip;
        } else {
            if (o + 2 < cap) out[o++] = *p;
            p++;
        }
    }
    pthread_mutex_unlock(&mu);
    out[o] = 0;
    return out;
}

static int trigger_seen(const char *sub) {
    FILE *f = fopen(triggers_path, "r");
    if (!f) return 0;
    char line[1024];
    int hit = 0;
    while (fgets(line, sizeof line, f)) {
        for (char *c = line; *c; c++) if (*c == ' ') *c = '_';
        if (strstr(line, sub)) { hit = 1; break; }
    }
    fclose(f);
    return hit;
}

struct armed { char sub[256]; char text[4096]; int cancel; };

static void *watch(void *arg) {
    struct armed *a = arg;
    for (int i = 0; i < 6000 && !trigger_seen(a->sub); i++) usleep(10000);
    if (a->cancel) {
        agent_cancel(handle);
    } else {
        char *t = expand(a->text);
        agent_steer(handle, t);
        free(t);
    }
    free(a);
    return NULL;
}

static void arm(const char *sub, const char *text, int cancel) {
    struct armed *a = calloc(1, sizeof *a);
    snprintf(a->sub, sizeof a->sub, "%s", sub);
    if (text) snprintf(a->text, sizeof a->text, "%s", text);
    a->cancel = cancel;
    pthread_t th;
    pthread_create(&th, NULL, watch, a);
    pthread_detach(th);
}

static char *slurp(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(2); }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *b = malloc((size_t)n + 1);
    if (fread(b, 1, (size_t)n, f) != (size_t)n) { perror(path); exit(2); }
    b[n] = 0;
    fclose(f);
    return b;
}

int main(int argc, char **argv) {
    if (argc != 5) {
        fprintf(stderr, "usage: ffi_driver CONFIG.json PLAN EVENTS.jsonl TRIGGERS.log\n");
        return 2;
    }
    char *config = slurp(argv[1]);
    events_out = fopen(argv[3], "a");
    triggers_path = argv[4];
    handle = agent_create(config, on_event, NULL);
    if (!handle) {
        char *e = agent_last_error();
        fprintf(stderr, "agent_create failed: %s\n", e ? e : "?");
        return 2;
    }
    char *plan = slurp(argv[2]);
    int step = 0;
    for (char *line = strtok(plan, "\n"); line; line = strtok(NULL, "\n")) {
        if (!*line || *line == '#') continue;
        step++;
        char *sp = strchr(line, ' ');
        char *arg = sp ? sp + 1 : "";
        if (sp) *sp = 0;
        if (!strcmp(line, "send") || !strcmp(line, "confirm")) {
            char *j = expand(arg);
            int rc = !strcmp(line, "send") ? agent_send(handle, j) : agent_confirm(handle, j);
            printf("rc %d %s %d\n", step, line, rc);
            fflush(stdout);
            if (rc != 0) {
                char *e = agent_last_error();
                fprintf(stderr, "step %d %s: rc %d: %s\n", step, line, rc, e ? e : "");
                if (e) agent_free_string(e);
            }
            free(j);
        } else if (!strcmp(line, "steer")) {
            char *t = expand(arg);
            agent_steer(handle, t);
            free(t);
        } else if (!strcmp(line, "steer_on")) {
            char *sp2 = strchr(arg, ' ');
            if (!sp2) { fprintf(stderr, "steer_on needs SUB TEXT\n"); return 2; }
            *sp2 = 0;
            arm(arg, sp2 + 1, 0);
        } else if (!strcmp(line, "cancel_on")) {
            arm(arg, NULL, 1);
        } else {
            fprintf(stderr, "unknown step: %s\n", line);
            return 2;
        }
    }
    agent_destroy(handle);
    fclose(events_out);
    return 0;
}
