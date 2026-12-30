// Loader fixture for an older plugin in an ABI 1.4 host: the library reports
// ABI 1.3, its one decoder `test_v13_slot` declares no streams, and it leaves
// a non-NULL value in the slot ABI 1.4 names `streams` (the 1.3 header only
// asked plugins to zero it). The host must not read that slot from a 1.3
// plugin, so the decoder loads and decodes as it always did; a host that
// followed the pointer would fault. `flush` emits one transaction, "ok".
//
// Build (Linux/macOS):  see ../build_test_plugins.sh
// Build (Windows):      see ../build_test_plugins.bat

#include "../../../../include/wavecrux_decoder.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static const char kManifest[] =
    "{"
    "\"signals\":[{\"name\":\"data\",\"bit_width\":1}],"
    "\"parameters\":[]"
    "}";

typedef struct SlotState {
    int flushed;
} SlotState;

static WcDecoderHandle s_create(const char* config_json) {
    // A 1.3 plugin never sees the 1.4 keys.
    if (config_json != NULL && (strstr(config_json, "\"outputs\"") != NULL ||
                                strstr(config_json, "\"inputs\"") != NULL)) {
        return NULL;
    }
    return calloc(1, sizeof(SlotState));
}

static int32_t s_feed(WcDecoderHandle handle, const WcSample* sample,
                      WcTransaction* out, size_t* inout_count) {
    (void)handle;
    (void)sample;
    (void)out;
    if (inout_count != NULL) *inout_count = 0;
    return WC_DECODER_OK;
}

static int32_t s_flush(WcDecoderHandle handle, WcTransaction* out,
                       size_t* inout_count) {
    SlotState* st = (SlotState*)handle;
    if (st == NULL || inout_count == NULL) return WC_DECODER_ERR;
    if (st->flushed) {
        *inout_count = 0;
        return WC_DECODER_OK;
    }
    if (*inout_count < 1) {
        *inout_count = 1;
        return WC_DECODER_NEED_MORE_SLOTS;
    }
    st->flushed = 1;
    out[0].start_fs = 0;
    out[0].end_fs = 0;
    out[0].label = "ok";
    out[0].fields_json = "{}";
    out[0].is_error = 0;
    out[0]._reserved0 = 0;
    *inout_count = 1;
    return WC_DECODER_OK;
}

static void s_destroy(WcDecoderHandle handle) { free(handle); }

uint32_t wavecrux_decoder_abi_version(void) {
    return (1u << 16) | 3u;
}

int32_t wavecrux_decoder_register(WcDecoderDef* out_defs,
                                  size_t* inout_count) {
    if (inout_count == NULL) return WC_DECODER_ERR;
    if (out_defs == NULL || *inout_count < 1) {
        *inout_count = 1;
        return WC_DECODER_NEED_MORE_SLOTS;
    }
    memset(out_defs, 0, sizeof(WcDecoderDef));
    out_defs[0].id = "test_v13_slot";
    out_defs[0].display_name = "Test 1.3 Slot";
    out_defs[0].manifest_json = kManifest;
    out_defs[0].create = s_create;
    out_defs[0].feed = s_feed;
    out_defs[0].flush = s_flush;
    out_defs[0].destroy = s_destroy;
    // Not zeroed: an address no host may follow.
    out_defs[0].streams = (const WcDecoderStreams*)(uintptr_t)0x10;
    *inout_count = 1;
    return WC_DECODER_OK;
}
