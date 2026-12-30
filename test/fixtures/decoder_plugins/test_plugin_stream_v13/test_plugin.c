// Loader fixture for the stream version rule (ABI 1.4): a library that
// reports ABI 1.3 but whose only decoder, `test_stream_v13`, declares
// "outputs". The streams slot is zeroed, as a 1.3 plugin must. The host
// refuses the manifest ("rebuild against 1.4"); the ABI version is one
// export per library, so this fixture is its own library.
//
// Build (Linux/macOS):  see ../build_test_plugins.sh
// Build (Windows):      see ../build_test_plugins.bat

#include "../../../../include/wavecrux_decoder.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static const char kManifest[] =
    "{"
    "\"signals\":[{\"name\":\"clk\",\"bit_width\":1}],"
    "\"parameters\":[],"
    "\"outputs\":[{\"name\":\"out\",\"stream\":\"test.counter\","
    "\"version\":1,\"fields\":[{\"name\":\"value\",\"type\":\"u64\"}]}]"
    "}";

static WcDecoderHandle v_create(const char* config_json) {
    (void)config_json;
    return calloc(1, 1);
}

static int32_t v_feed(WcDecoderHandle handle, const WcSample* sample,
                      WcTransaction* out, size_t* inout_count) {
    (void)handle;
    (void)sample;
    (void)out;
    if (inout_count != NULL) *inout_count = 0;
    return WC_DECODER_OK;
}

static int32_t v_flush(WcDecoderHandle handle, WcTransaction* out,
                       size_t* inout_count) {
    (void)handle;
    (void)out;
    if (inout_count != NULL) *inout_count = 0;
    return WC_DECODER_OK;
}

static void v_destroy(WcDecoderHandle handle) { free(handle); }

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
    out_defs[0].id = "test_stream_v13";
    out_defs[0].display_name = "Test Stream 1.3";
    out_defs[0].manifest_json = kManifest;
    out_defs[0].create = v_create;
    out_defs[0].feed = v_feed;
    out_defs[0].flush = v_flush;
    out_defs[0].destroy = v_destroy;
    out_defs[0].streams = NULL;  // zeroed, as a 1.3 plugin must
    *inout_count = 1;
    return WC_DECODER_OK;
}
