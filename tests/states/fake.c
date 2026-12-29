#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stdbool.h>
// ONE_KEY keeps only the relay key.
// HEARD=grows adds a word to every transcription after the first.
// HOLD, TAPS, CLEAN and SCRIPT ("t:kind:ident ...") come from the environment.
static uint64_t now = 1000, start; static bool open_; static char *script; static uint64_t stt_id, http_id; static bool has_stt, has_http; static uint64_t stt_at, http_at; static bool ready;
static void say(const char *s) { printf("%s ", s); }
void mac_init(bool ui) { script = getenv("SCRIPT"); }
uint64_t mac_now(void) { return now; } uint64_t mac_date(void) { return 1; }
bool mac_hold(void) { return *getenv("HOLD") == '1'; } uint32_t mac_taps(void) { return atoi(getenv("TAPS")); } bool mac_cleanup(void) { return *getenv("CLEAN") == '1'; }
void mac_log(const uint8_t *p, size_t n) {} uint64_t mac_words_ver(void) { return 0; } size_t mac_words(uint8_t *o, size_t c) { return 0; } void mac_active(bool on) {} void mac_close(void) {} void mac_history(const uint8_t *p, size_t n) {}
bool mac_audio_start(void) { say("mic"); start = now; return true; } void mac_audio_stop(void) { say("stop"); } void mac_audio_hold(void) {} bool mac_audio_file(const uint8_t *p, size_t n) { return false; } bool mac_audio_full(void) { return false; }
uint64_t mac_audio_ms(void) { return now - start; }
// QUIET lists silences and SOFT faint sounds, "from-to ...", in ms since the dictation started.
static bool in(const char *name, uint64_t ms) { const char *q = getenv(name); unsigned long long a, b; int used; while (q && sscanf(q, " %llu-%llu%n", &a, &b, &used) == 2) { if (ms >= a && ms < b) return true; q += used; } return false; }
size_t mac_levels(uint64_t from, float *o, size_t cap) { if (now <= start || now - start <= from) return 0; size_t n = (now - start - from) / 20; for (size_t i = 0; i < n && i < cap; i++) o[i] = in("SOFT", from + i * 20) ? 0.005f : in("QUIET", from + i * 20) ? 0.001f : 0.1f; return n < cap ? n : cap; }
void mac_stt_load(const uint8_t *p, size_t n) {} void mac_stt_wake(void) {}
void mac_stt(uint64_t id, uint64_t a, uint64_t b) { printf("stt(%llu ms) ", b - a); has_stt = true; stt_id = id; stt_at = now + 100; }
void mac_stt_drop(uint64_t id) { say("drop"); if (has_stt && stt_id == id) has_stt = false; }
void mac_key(const uint8_t *p, size_t n, const uint8_t *u, size_t un) {} bool mac_has_key(const uint8_t *p, size_t n) { return !getenv("ONE_KEY") || *p == 'a'; }
void mac_prewarm(const uint8_t *u, size_t un) {}
void mac_cancel(uint64_t id) { if (has_http && http_id == id) has_http = false; }
void mac_post(uint64_t id, const uint8_t *u, size_t un, const uint8_t *k, size_t kn, const uint8_t *b, size_t bn) { say("ask"); has_http = true; http_id = id; http_at = now + 200; }
int32_t mac_status(uint64_t id) { return getenv("EARLY_FAILS") && id % 1000000 >= 950000 ? 503 : 200; }
size_t mac_take(uint64_t id, uint8_t *o, size_t cap) { const char *t = id % 1000000 >= 900000 ? "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"Brut dit.\"}}]}" : getenv("HEARD") && id % 1000000 ? "euh brut dit bien" : "euh brut dit"; memcpy(o, t, strlen(t)); return strlen(t); }
void mac_paste(const uint8_t *p, size_t n) { printf("paste(%.*s) ", (int)n, p); }
void mac_overlay(uint32_t s) { say((const char *[]){"hide", "LISTEN", "CLEAN", "BLOCKED", "done", "MISSING", "LOAD"}[s]); }
static uint64_t probed_session;
void mac_caret_probe(uint64_t s, bool text) { probed_session = s; }
void mac_caret_settle(uint64_t s) {}
bool mac_caret_secure(uint64_t s) { const char *v = getenv("CARET_SECURE"); return s == probed_session && v && *v == '1'; }
uint32_t mac_caret_kind(uint64_t s) { const char *k = getenv("CARET_KIND"); return (s == probed_session && k && *k) ? (uint32_t)atoi(k) : 0; }
static size_t env_copy(uint64_t s, const char *name, uint8_t *o, size_t cap) { if (s != probed_session) return 0; const char *v = getenv(name); if (!v) return 0; size_t n = strlen(v); if (n > cap) n = cap; memcpy(o, v, n); return n; }
size_t mac_caret_before(uint64_t s, uint8_t *o, size_t cap) { return env_copy(s, "CARET_BEFORE", o, cap); }
size_t mac_caret_after(uint64_t s, uint8_t *o, size_t cap) { return env_copy(s, "CARET_AFTER", o, cap); }
uint32_t mac_next(uint32_t ms, uint64_t *id, bool ui) {
    if (!ready) { ready = true; *id = 1; return 7; }
    uint64_t until = ms == 0 ? UINT64_MAX : now + ms, t = 0; unsigned k = 0; unsigned long long i = 0; int used = 0;
    bool has_ev = sscanf(script, " %llu:%u:%llu%n", &t, &k, &i, &used) == 3;
    uint64_t ev_at = has_ev ? t + 1000 : UINT64_MAX;
    uint64_t s_at = has_stt ? stt_at : UINT64_MAX;
    uint64_t h_at = has_http ? http_at : UINT64_MAX;
    if (has_stt && s_at <= until && s_at <= h_at && s_at <= ev_at) { now = s_at > now ? s_at : now; has_stt = false; *id = stt_id; return 5; }
    if (has_http && h_at <= until && h_at <= ev_at) { now = h_at > now ? h_at : now; has_http = false; *id = http_id; return 6; }
    if (!has_ev) { printf("\n"); fflush(stdout); return 4; }
    if (ev_at <= until) { now = ev_at > now ? ev_at : now; script += used; *id = i; return k; }
    now = until; return 0;
}
