// Stands in for t3-dispatch: it sends nothing. It logs what it was asked and
// when, and answers lookups from the fixture. FAKE_T3_MS (lookups) and
// FAKE_T3_SEND_MS play the part of T3, its database and the network.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static void quoted(FILE *f, const char *s) {
    fputc('"', f);
    for (; *s; s++) {
        if (*s == '"' || *s == '\\') fprintf(f, "\\%c", *s);
        else if ((unsigned char)*s < 32) fprintf(f, "\\u%04x", *s);
        else fputc(*s, f);
    }
    fputc('"', f);
}

static int answer(const char *dir, const char *name) {
    char path[2048], buffer[65536];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    FILE *f = fopen(path, "r");
    if (!f) { puts("[]"); return 0; }
    size_t n;
    while ((n = fread(buffer, 1, sizeof buffer, f)) > 0) fwrite(buffer, 1, n, stdout);
    fclose(f);
    return 0;
}

static double nowMs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }

static void rest(const char *setting) {
    const char *ms = getenv(setting);
    if (ms) usleep((useconds_t)(atof(ms) * 1000));
}

int main(int argc, char **argv) {
    double started = nowMs();
    const char *log = getenv("FAKE_T3_LOG"), *dir = getenv("FAKE_T3_ANSWERS");
    const char *term = NULL;
    int list = 0, models = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--list-threads")) list = 1;
        if (!strcmp(argv[i], "--list-models")) models = 1;
        if (!strncmp(argv[i], "--search-threads=", 17)) term = argv[i] + 17;
    }
    int lookup = list || models || term;
    if (!lookup) rest("FAKE_T3_SEND_MS");
    // A lookup is logged before it rests: the app may end it.
    FILE *f = log ? fopen(log, "a") : NULL;
    if (f) {
        // One write, so lines from lookups that run together stay whole.
        char *line = NULL;
        size_t size = 0;
        FILE *m = open_memstream(&line, &size);
        fprintf(m, "{\"at\":%.3f,\"end\":%.3f,\"send\":%s,\"argv\":[", started, nowMs(), lookup ? "false" : "true");
        for (int i = 1; i < argc; i++) { if (i > 1) fputc(',', m); quoted(m, argv[i]); }
        fputs("]}\n", m);
        fclose(m);
        fwrite(line, 1, size, f);
        fclose(f);
    }
    if (!lookup || !dir) return 0;
    rest("FAKE_T3_MS");
    char name[512];
    if (models) return answer(dir, "models.json");
    if (term) {
        snprintf(name, sizeof name, "%s-%.400s.json", list ? "linked" : "messages", term);
        return answer(dir, name);
    }
    return answer(dir, "linked.json");
}
