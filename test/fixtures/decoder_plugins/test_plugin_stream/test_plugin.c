// Loader fixture for typed record streams (ABI 1.4). One library, three
// decoders, all on stream `test.counter` version 1 (fields `value` u64,
// `edge` u64, `tag` string):
//
//   test_stream_producer  signals `clk` (1 bit) and `data` (8 bits). On every
//                         rising edge of `clk` it counts the edge (from 1)
//                         and, when config_json requests output `out`, queues
//                         one record: value = data, edge = the edge count,
//                         tag = parameter `tag`, start_fs = end_fs = the
//                         sample's time. Its own transactions: one per edge,
//                         label `v=<data>`, with the field `outputs` = "out"
//                         when config_json requested it (none otherwise).
//                         Parameter `fail_at` = n makes
//                         record n invalid (its `value` has the STRING kind).
//   test_stream_relay     reads input `in` (`value`, `edge`) and produces
//                         output `out`: value = input value + 1, edge copied,
//                         tag = "relay", times = the input's plus 1 fs. It
//                         queues each output record during the feed_record
//                         that completes it and keeps at most ONE undrained
//                         record: a feed_record while one is undrained
//                         returns -1, so a host that does not drain after
//                         every feed_record fails. Parameter `slots` = 1
//                         makes its first drain_records that has a record to
//                         hand over return NEED_MORE_SLOTS. `slots` = 2 makes
//                         its drain_records that have a record to hand over
//                         return NEED_MORE_SLOTS with *inout_count left as
//                         given (asking for no more than it has) until the
//                         host offers more slots than the first such call
//                         had. No transactions.
//   test_stream_reader    reads inputs `a` (required) and `b` (optional), both
//                         `value` only. One transaction per record, label
//                         `<input>:<value>`, fields_json {"start_fs": "<fs>"},
//                         times = the record's. Parameter `slots` (non-zero)
//                         makes its first feed_record return NEED_MORE_SLOTS.
//                         With no "inputs" key in config_json (a host older
//                         than ABI 1.4) it reports one error transaction from
//                         flush.
//
// Build (Linux/macOS):  see ../build_test_plugins.sh
// Build (Windows):      see ../build_test_plugins.bat

#include "../../../../include/wavecrux_decoder.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(WcValue) == 32, "WcValue is 32 bytes");
_Static_assert(sizeof(WcRecord) == 40, "WcRecord is 40 bytes");
_Static_assert(sizeof(WcDecoderStreams) == 24, "WcDecoderStreams is 24 bytes");

// ── config_json helpers ───────────────────────────────────────────────────

// The integer after the first `"<key>":` in json, or fallback.
static long long json_int(const char* json, const char* key,
                          long long fallback) {
    char pattern[64];
    snprintf(pattern, sizeof pattern, "\"%s\":", key);
    const char* at = json == NULL ? NULL : strstr(json, pattern);
    if (at == NULL) return fallback;
    return strtoll(at + strlen(pattern), NULL, 10);
}

// The string after the first `"<key>":"` in json, copied into out.
static void json_str(const char* json, const char* key, char* out,
                     size_t out_len, const char* fallback) {
    char pattern[64];
    snprintf(pattern, sizeof pattern, "\"%s\":\"", key);
    const char* at = json == NULL ? NULL : strstr(json, pattern);
    if (at == NULL) {
        snprintf(out, out_len, "%s", fallback);
        return;
    }
    at += strlen(pattern);
    size_t n = 0;
    while (at[n] != '\0' && at[n] != '"' && n + 1 < out_len) {
        out[n] = at[n];
        n++;
    }
    out[n] = '\0';
}

// ── a record queue ────────────────────────────────────────────────────────

typedef struct QueuedRecord {
    uint64_t start_fs;
    uint64_t end_fs;
    WcValue  values[3];
    char     tag[32];
} QueuedRecord;

typedef struct Queue {
    QueuedRecord* pending;   // completed, not yet handed over
    size_t        pending_n;
    size_t        pending_cap;
    QueuedRecord* delivered; // handed over by the last drain; valid until
    size_t        delivered_n; // the next call on the handle
} Queue;

static QueuedRecord* queue_push(Queue* q) {
    if (q->pending_n == q->pending_cap) {
        size_t cap = q->pending_cap == 0 ? 8 : q->pending_cap * 2;
        QueuedRecord* grown =
            (QueuedRecord*)realloc(q->pending, cap * sizeof(QueuedRecord));
        if (grown == NULL) return NULL;
        q->pending = grown;
        q->pending_cap = cap;
    }
    QueuedRecord* r = &q->pending[q->pending_n++];
    memset(r, 0, sizeof *r);
    return r;
}

static void queue_free(Queue* q) {
    free(q->pending);
    free(q->delivered);
}

// Hands over every pending record (ABI 1.4 drain_records contract).
static int32_t queue_drain(Queue* q, WcRecord* out, size_t* inout_count,
                           int force_more_slots) {
    if (inout_count == NULL) return WC_DECODER_ERR;
    size_t n = q->pending_n;
    if (n > *inout_count || (force_more_slots && n > 0)) {
        *inout_count = n > *inout_count ? n : *inout_count + 1;
        return WC_DECODER_NEED_MORE_SLOTS;
    }
    // The previous batch's storage is released; this batch stays valid
    // until the next call.
    free(q->delivered);
    q->delivered = NULL;
    q->delivered_n = 0;
    if (n > 0) {
        q->delivered = q->pending;
        q->delivered_n = n;
        q->pending = NULL;
        q->pending_n = 0;
        q->pending_cap = 0;
    }
    for (size_t i = 0; i < n; i++) {
        QueuedRecord* r = &q->delivered[i];
        // The tag's bytes live in the record itself.
        r->values[2].ptr = (const uint8_t*)r->tag;
        out[i].start_fs    = r->start_fs;
        out[i].end_fs      = r->end_fs;
        out[i].values      = r->values;
        out[i].value_count = 3;
        out[i].port        = 0;
        out[i].flags       = 0;
        out[i]._reserved0  = 0;
    }
    *inout_count = n;
    return WC_DECODER_OK;
}

static void set_u64(WcValue* v, uint64_t x) {
    memset(v, 0, sizeof *v);
    v->kind = WC_VALUE_U64;
    v->u64 = x;
}

static void set_tag(QueuedRecord* r, const char* tag) {
    snprintf(r->tag, sizeof r->tag, "%s", tag);
    memset(&r->values[2], 0, sizeof r->values[2]);
    r->values[2].kind = WC_VALUE_STRING;
    r->values[2].len = strlen(r->tag);
}

// ── manifests ─────────────────────────────────────────────────────────────

#define COUNTER_FIELDS                                                      \
    "[{\"name\":\"value\",\"type\":\"u64\"},"                              \
    "{\"name\":\"edge\",\"type\":\"u64\"},"                                \
    "{\"name\":\"tag\",\"type\":\"string\"}]"

static const char kProducerManifest[] =
    "{"
    "\"signals\":[{\"name\":\"clk\",\"bit_width\":1},"
    "{\"name\":\"data\",\"bit_width\":8}],"
    "\"parameters\":["
    "{\"name\":\"tag\",\"kind\":\"string\",\"default\":\"p\"},"
    "{\"name\":\"fail_at\",\"kind\":\"integer\",\"default\":0}],"
    "\"outputs\":[{\"name\":\"out\",\"stream\":\"test.counter\","
    "\"version\":1,\"fields\":" COUNTER_FIELDS "}],"
    "\"description\":\"Stream fixture: one record per rising clock edge.\""
    "}";

static const char kRelayManifest[] =
    "{"
    "\"signals\":[],"
    "\"parameters\":[{\"name\":\"slots\",\"kind\":\"integer\","
    "\"default\":0}],"
    "\"inputs\":[{\"name\":\"in\",\"stream\":\"test.counter\",\"version\":1,"
    "\"fields\":[{\"name\":\"value\",\"type\":\"u64\"},"
    "{\"name\":\"edge\",\"type\":\"u64\"}]}],"
    "\"outputs\":[{\"name\":\"out\",\"stream\":\"test.counter\","
    "\"version\":1,\"fields\":" COUNTER_FIELDS "}],"
    "\"description\":\"Stream fixture: reads a counter, produces value + 1.\""
    "}";

static const char kReaderManifest[] =
    "{"
    "\"signals\":[],"
    "\"parameters\":[{\"name\":\"slots\",\"kind\":\"integer\","
    "\"default\":0}],"
    "\"inputs\":["
    "{\"name\":\"a\",\"stream\":\"test.counter\",\"version\":1,"
    "\"display_name\":\"Input A\","
    "\"fields\":[{\"name\":\"value\",\"type\":\"u64\"}]},"
    "{\"name\":\"b\",\"stream\":\"test.counter\",\"version\":1,"
    "\"optional\":true,"
    "\"fields\":[{\"name\":\"value\",\"type\":\"u64\"}]}],"
    "\"description\":\"Stream fixture: one transaction per record.\""
    "}";

// ── test_stream_producer ──────────────────────────────────────────────────

typedef struct Producer {
    Queue    queue;
    int      wants_out;
    char     tag[32];
    uint64_t fail_at;
    uint64_t edges;
    int      prev_clk;
    char     label[32];
} Producer;

static WcDecoderHandle p_create(const char* config_json) {
    Producer* p = (Producer*)calloc(1, sizeof(Producer));
    if (p == NULL) return NULL;
    p->wants_out = config_json != NULL &&
                   strstr(config_json, "\"outputs\":{\"out\":true}") != NULL;
    json_str(config_json, "tag", p->tag, sizeof p->tag, "p");
    p->fail_at = (uint64_t)json_int(config_json, "fail_at", 0);
    return p;
}

// Signal bit i (clk = 0, data = 1..8) is buffer bit 2 * i (4-state packing).
static int sample_bit(const WcSample* s, unsigned i) {
    unsigned pos = 2u * i;
    return (s->bits_ptr[pos >> 3] >> (pos & 7u)) & 1;
}

static int32_t p_feed(WcDecoderHandle handle, const WcSample* sample,
                      WcTransaction* out, size_t* inout_count) {
    Producer* p = (Producer*)handle;
    if (p == NULL || sample == NULL || inout_count == NULL) {
        return WC_DECODER_ERR;
    }
    int clk = sample_bit(sample, 0);
    int rising = clk && !p->prev_clk;
    p->prev_clk = clk;
    if (!rising) {
        *inout_count = 0;
        return WC_DECODER_OK;
    }
    if (*inout_count < 1) {
        *inout_count = 1;
        return WC_DECODER_NEED_MORE_SLOTS;
    }
    uint64_t data = 0;
    for (unsigned j = 0; j < 8; j++) {
        data |= (uint64_t)sample_bit(sample, 1 + j) << j;
    }
    p->edges++;
    if (p->wants_out) {
        QueuedRecord* r = queue_push(&p->queue);
        if (r == NULL) return WC_DECODER_ERR;
        r->start_fs = sample->timestamp_fs;
        r->end_fs = sample->timestamp_fs;
        set_u64(&r->values[0], data);
        set_u64(&r->values[1], p->edges);
        set_tag(r, p->tag);
        if (p->fail_at != 0 && p->edges == p->fail_at) {
            // Invalid on purpose: `value` is declared u64.
            r->values[0].kind = WC_VALUE_STRING;
        }
    }
    snprintf(p->label, sizeof p->label, "v=%llu", (unsigned long long)data);
    out[0].start_fs = sample->timestamp_fs;
    out[0].end_fs = sample->timestamp_fs;
    out[0].label = p->label;
    // Says whether config_json requested output `out`.
    out[0].fields_json = p->wants_out ? "{\"outputs\":\"out\"}" : "{}";
    out[0].is_error = 0;
    out[0]._reserved0 = 0;
    *inout_count = 1;
    return WC_DECODER_OK;
}

static int32_t p_flush(WcDecoderHandle handle, WcTransaction* out,
                       size_t* inout_count) {
    (void)handle;
    (void)out;
    if (inout_count == NULL) return WC_DECODER_ERR;
    *inout_count = 0;
    return WC_DECODER_OK;
}

static int32_t p_drain(WcDecoderHandle handle, WcRecord* out,
                       size_t* inout_count) {
    Producer* p = (Producer*)handle;
    if (p == NULL) return WC_DECODER_ERR;
    return queue_drain(&p->queue, out, inout_count, 0);
}

static void p_destroy(WcDecoderHandle handle) {
    Producer* p = (Producer*)handle;
    if (p == NULL) return;
    queue_free(&p->queue);
    free(p);
}

static const WcDecoderStreams kProducerStreams = {
    sizeof(WcDecoderStreams), 0, p_drain, NULL};

// ── test_stream_relay ─────────────────────────────────────────────────────

typedef struct Relay {
    Queue  queue;
    int    wants_out;
    int    force_slots;  // `slots` = 1
    int    stuck_slots;  // `slots` = 2
    size_t stuck_first;  // the slot count of the first stuck call
} Relay;

static WcDecoderHandle r_create(const char* config_json) {
    Relay* r = (Relay*)calloc(1, sizeof(Relay));
    if (r == NULL) return NULL;
    r->wants_out = config_json != NULL &&
                   strstr(config_json, "\"outputs\":{\"out\":true}") != NULL;
    long long slots = json_int(config_json, "slots", 0);
    r->force_slots = slots == 1;
    r->stuck_slots = slots == 2;
    return r;
}

static int32_t r_feed(WcDecoderHandle handle, const WcSample* sample,
                      WcTransaction* out, size_t* inout_count) {
    (void)handle;
    (void)sample;
    (void)out;
    (void)inout_count;
    return WC_DECODER_ERR;  // a reading decoder is never fed samples
}

static int32_t r_feed_record(WcDecoderHandle handle, const WcRecord* record,
                             WcTransaction* out, size_t* inout_count) {
    (void)out;
    Relay* r = (Relay*)handle;
    if (r == NULL || record == NULL || inout_count == NULL) {
        return WC_DECODER_ERR;
    }
    if (record->port != 0 || record->value_count != 2 ||
        record->values[0].kind != WC_VALUE_U64 ||
        record->values[1].kind != WC_VALUE_U64) {
        return WC_DECODER_ERR;
    }
    // At most one undrained record: the host drains after every call.
    if (r->queue.pending_n > 0) return -1;
    if (r->wants_out) {
        QueuedRecord* q = queue_push(&r->queue);
        if (q == NULL) return WC_DECODER_ERR;
        q->start_fs = record->start_fs + 1;
        q->end_fs = record->end_fs + 1;
        set_u64(&q->values[0], record->values[0].u64 + 1);
        set_u64(&q->values[1], record->values[1].u64);
        set_tag(q, "relay");
    }
    *inout_count = 0;
    return WC_DECODER_OK;
}

static int32_t r_flush(WcDecoderHandle handle, WcTransaction* out,
                       size_t* inout_count) {
    (void)handle;
    (void)out;
    if (inout_count == NULL) return WC_DECODER_ERR;
    *inout_count = 0;
    return WC_DECODER_OK;
}

static int32_t r_drain(WcDecoderHandle handle, WcRecord* out,
                       size_t* inout_count) {
    Relay* r = (Relay*)handle;
    if (r == NULL || inout_count == NULL) return WC_DECODER_ERR;
    if (r->stuck_slots && r->queue.pending_n > 0) {
        if (r->stuck_first == 0) r->stuck_first = *inout_count;
        // Asks for exactly what it was given: no more than it has.
        if (*inout_count <= r->stuck_first) return WC_DECODER_NEED_MORE_SLOTS;
        r->stuck_slots = 0;
    }
    int force = r->force_slots && r->queue.pending_n > 0;
    if (force) r->force_slots = 0;
    return queue_drain(&r->queue, out, inout_count, force);
}

static void r_destroy(WcDecoderHandle handle) {
    Relay* r = (Relay*)handle;
    if (r == NULL) return;
    queue_free(&r->queue);
    free(r);
}

static const WcDecoderStreams kRelayStreams = {
    sizeof(WcDecoderStreams), 0, r_drain, r_feed_record};

// ── test_stream_reader ────────────────────────────────────────────────────

typedef struct Reader {
    int  has_inputs;
    int  force_slots;
    int  flushed;
    char label[64];
    char fields[64];
} Reader;

static WcDecoderHandle d_create(const char* config_json) {
    Reader* d = (Reader*)calloc(1, sizeof(Reader));
    if (d == NULL) return NULL;
    d->has_inputs = config_json != NULL &&
                    strstr(config_json, "\"inputs\":") != NULL;
    d->force_slots = json_int(config_json, "slots", 0) != 0;
    return d;
}

static int32_t d_feed(WcDecoderHandle handle, const WcSample* sample,
                      WcTransaction* out, size_t* inout_count) {
    (void)handle;
    (void)sample;
    (void)out;
    (void)inout_count;
    return WC_DECODER_ERR;  // a reading decoder is never fed samples
}

static int32_t d_feed_record(WcDecoderHandle handle, const WcRecord* record,
                             WcTransaction* out, size_t* inout_count) {
    Reader* d = (Reader*)handle;
    if (d == NULL || record == NULL || inout_count == NULL) {
        return WC_DECODER_ERR;
    }
    if (record->port > 1 || record->value_count != 1 ||
        record->values[0].kind != WC_VALUE_U64) {
        return WC_DECODER_ERR;
    }
    if (*inout_count < 1 || d->force_slots) {
        *inout_count = *inout_count + 1;
        d->force_slots = 0;
        return WC_DECODER_NEED_MORE_SLOTS;
    }
    snprintf(d->label, sizeof d->label, "%s:%llu",
             record->port == 0 ? "a" : "b",
             (unsigned long long)record->values[0].u64);
    snprintf(d->fields, sizeof d->fields, "{\"start_fs\":\"%llu\"}",
             (unsigned long long)record->start_fs);
    out[0].start_fs = record->start_fs;
    out[0].end_fs = record->end_fs;
    out[0].label = d->label;
    out[0].fields_json = d->fields;
    out[0].is_error = 0;
    out[0]._reserved0 = 0;
    *inout_count = 1;
    return WC_DECODER_OK;
}

static int32_t d_flush(WcDecoderHandle handle, WcTransaction* out,
                       size_t* inout_count) {
    Reader* d = (Reader*)handle;
    if (d == NULL || inout_count == NULL) return WC_DECODER_ERR;
    if (d->has_inputs || d->flushed) {
        *inout_count = 0;
        return WC_DECODER_OK;
    }
    if (*inout_count < 1) {
        *inout_count = 1;
        return WC_DECODER_NEED_MORE_SLOTS;
    }
    d->flushed = 1;
    out[0].start_fs = 0;
    out[0].end_fs = 0;
    out[0].label = "needs WaveCrux 2.1 or later";
    out[0].fields_json = "{}";
    out[0].is_error = 1;
    out[0]._reserved0 = 0;
    *inout_count = 1;
    return WC_DECODER_OK;
}

static void d_destroy(WcDecoderHandle handle) { free(handle); }

static const WcDecoderStreams kReaderStreams = {
    sizeof(WcDecoderStreams), 0, NULL, d_feed_record};

// ── entry points ──────────────────────────────────────────────────────────

uint32_t wavecrux_decoder_abi_version(void) {
    return WAVECRUX_DECODER_ABI_VERSION;
}

int32_t wavecrux_decoder_register(WcDecoderDef* out_defs,
                                  size_t* inout_count) {
    if (inout_count == NULL) return WC_DECODER_ERR;
    if (out_defs == NULL || *inout_count < 3) {
        *inout_count = 3;
        return WC_DECODER_NEED_MORE_SLOTS;
    }
    memset(out_defs, 0, 3 * sizeof(WcDecoderDef));
    out_defs[0].id = "test_stream_producer";
    out_defs[0].display_name = "Test Stream Producer";
    out_defs[0].manifest_json = kProducerManifest;
    out_defs[0].create = p_create;
    out_defs[0].feed = p_feed;
    out_defs[0].flush = p_flush;
    out_defs[0].destroy = p_destroy;
    out_defs[0].streams = &kProducerStreams;

    out_defs[1].id = "test_stream_relay";
    out_defs[1].display_name = "Test Stream Relay";
    out_defs[1].manifest_json = kRelayManifest;
    out_defs[1].create = r_create;
    out_defs[1].feed = r_feed;
    out_defs[1].flush = r_flush;
    out_defs[1].destroy = r_destroy;
    out_defs[1].streams = &kRelayStreams;

    out_defs[2].id = "test_stream_reader";
    out_defs[2].display_name = "Test Stream Reader";
    out_defs[2].manifest_json = kReaderManifest;
    out_defs[2].create = d_create;
    out_defs[2].feed = d_feed;
    out_defs[2].flush = d_flush;
    out_defs[2].destroy = d_destroy;
    out_defs[2].streams = &kReaderStreams;

    *inout_count = 3;
    return WC_DECODER_OK;
}
