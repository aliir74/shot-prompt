#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <ctype.h>

static double uptime_ms(void) {
    return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6;
}

static void json_escape(FILE *f, const char *s) {
    fputc('"', f);
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        switch (*p) {
            case '"': fputs("\\\"", f); break;
            case '\\': fputs("\\\\", f); break;
            case '\n': fputs("\\n", f); break;
            case '\r': fputs("\\r", f); break;
            case '\t': fputs("\\t", f); break;
            default:
                if (*p < 0x20) fprintf(f, "\\u%04x", *p);
                else fputc(*p, f);
        }
    }
    fputc('"', f);
}

static int contains_ci(const char *hay, const char *needle) {
    if (!needle || !*needle) return 1;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == nlen) return 1;
    }
    return 0;
}

int main(int argc, char **argv) {
    double arrival_ms = uptime_ms();

    const char *delay_env = getenv("FAKE_DISPATCH_DELAY_MS");
    if (delay_env && *delay_env) {
        int delay = atoi(delay_env);
        if (delay > 0) usleep((useconds_t)delay * 1000);
    }

    int list_threads = 0;
    int list_models = 0;
    int settle = 0;
    const char *search_query = NULL;
    const char *thread_id = NULL;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--list-threads") == 0) {
            list_threads = 1;
        } else if (strcmp(argv[i], "--list-models") == 0) {
            list_models = 1;
        } else if (strcmp(argv[i], "--settle") == 0) {
            settle = 1;
        } else if (strncmp(argv[i], "--search-threads=", 17) == 0) {
            search_query = argv[i] + 17;
        } else if (strcmp(argv[i], "--thread") == 0 && i + 1 < argc) {
            thread_id = argv[++i];
        }
    }

    const char *log_path = getenv("SHOT_PROMPT_BENCH_DISPATCH_LOG");
    if (log_path && *log_path) {
        FILE *lf = fopen(log_path, "a");
        if (lf) {
            fprintf(lf, "{\"arrival_ms\":%.3f,\"pid\":%d,\"argv\":[", arrival_ms, (int)getpid());
            for (int i = 1; i < argc; i++) {
                if (i > 1) fputc(',', lf);
                json_escape(lf, argv[i]);
            }
            fprintf(lf, "]}\n");
            fclose(lf);
        }
    }

    if (list_models) {
        puts("{\"instance\":\"demo-claude\",\"model\":\"demo-sonnet-4\",\"models\":["
             "{\"instance\":\"demo-claude\",\"provider\":\"Demo Claude\",\"id\":\"demo-sonnet-4\",\"name\":\"Demo Sonnet\",\"efforts\":[{\"id\":\"low\",\"label\":\"Low\"},{\"id\":\"medium\",\"label\":\"Medium\"},{\"id\":\"high\",\"label\":\"High\"}],\"effort\":\"medium\"},"
             "{\"instance\":\"demo-claude\",\"provider\":\"Demo Claude\",\"id\":\"demo-opus-4\",\"name\":\"Demo Opus\",\"efforts\":[{\"id\":\"medium\",\"label\":\"Medium\"},{\"id\":\"high\",\"label\":\"High\"}],\"effort\":\"high\"},"
             "{\"instance\":\"demo-codex\",\"provider\":\"Demo Codex\",\"id\":\"demo-gpt-5\",\"name\":\"Demo GPT\",\"efforts\":[{\"id\":\"low\",\"label\":\"Low\"},{\"id\":\"high\",\"label\":\"High\"}],\"effort\":\"low\"}"
             "]}");
        return 0;
    }

    if (list_threads) {
        struct PeerThread { const char *id; const char *title; const char *project; const char *updated; const char *state; };
        static const struct PeerThread peers[] = {
            {"peer-thread-001", "Audit payment webhook retries", "billing-api", "2026-12-23T18:10:00.000Z", "active"},
            {"peer-thread-002", "Checkout shipping estimator rounding", "checkout-web", "2026-12-23T17:45:00.000Z", "active"},
            {"peer-thread-003", "Migrate search index schema", "search-engine", "2026-12-23T16:20:00.000Z", "active"},
            {"peer-thread-004", "Design onboarding empty states", "design-system", "2026-12-23T15:05:00.000Z", "active"},
            {"peer-thread-005", "Profile cold cache warmup", "edge-worker", "2026-12-23T14:30:00.000Z", "snoozed"},
            {"peer-thread-006", "Archive quarterly invoice export", "finance-ops", "2026-12-22T22:00:00.000Z", "settled"},
        };
        putchar('[');
        int first = 1;
        for (size_t i = 0; i < sizeof(peers) / sizeof(peers[0]); i++) {
            if (search_query) {
                if (!contains_ci(peers[i].title, search_query) && !contains_ci(peers[i].project, search_query)) {
                    continue;
                }
            } else if (strcmp(peers[i].state, "settled") == 0) {
                continue;
            }
            if (!first) putchar(',');
            first = 0;
            printf("{\"environmentId\":\"demo-studio\",\"environment\":\"Demo Studio\",\"id\":\"%s\",\"title\":\"%s\",\"project\":\"%s\",\"updatedAt\":\"%s\",\"state\":\"%s\"}",
                   peers[i].id, peers[i].title, peers[i].project, peers[i].updated, peers[i].state);
        }
        puts("]");
        return 0;
    }

    if (search_query) {
        if (contains_ci("checkout", search_query) || contains_ci("chcekout", search_query)) {
            puts("[\"thread-0001\",\"thread-0002\",\"thread-settled-0001\"]");
        } else if (contains_ci("wholesale", search_query)) {
            puts("[\"thread-0001\",\"thread-0003\",\"thread-settled-0002\"]");
        } else if (contains_ci("billing", search_query)) {
            puts("[\"thread-0010\",\"thread-0020\"]");
        } else {
            puts("[]");
        }
        return 0;
    }

    if (settle) {
        return 0;
    }

    if (thread_id && *thread_id) {
        printf("http://127.0.0.1:3773/demo-local/%s\n", thread_id);
    } else {
        puts("http://127.0.0.1:3773/demo-local/thread-new-0001");
    }
    return 0;
}
