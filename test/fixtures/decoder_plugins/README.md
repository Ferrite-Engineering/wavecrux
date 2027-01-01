# Decoder plugin loader test fixtures

Tiny native plugins used by [`test/services/decoders/ffi/ffi_decoder_loader_test.dart`](../../../test/services/decoders/ffi/ffi_decoder_loader_test.dart) to exercise every load-status path in `FfiDecoderLoader`.

| Variant | Purpose |
|---|---|
| `test_plugin/` | Baseline good plugin. Loads, registers a single `test_passthrough` decoder, and emits one transaction per `feed`. |
| `test_plugin_abi_mismatch/` | Reports ABI MAJOR=99. Loader must reject with `abiMismatch`. |
| `test_plugin_missing_symbol/` | Omits `wavecrux_decoder_register`. Loader must report `missingSymbol`. |
| `test_plugin_corrupt_manifest/` | Returns malformed JSON from `register`. Loader must report `manifestInvalid`. |
| `test_plugin_named/` | Exports the optional ABI 1.1 plugin name and description. |
| `test_plugin_config/` | Refuses a `create` configuration that does not carry its `decoder_id`, and echoes the configuration back from `flush`. |
| `test_plugin_width/` | Ties its `data` and `datak` widths to the `data_width` parameter (`width_param` / `width_scale`) and reports the sample width the host packed. |
| `test_plugin_lifecycle/` | Counts `create` and `destroy` per instance; its `fail` parameter makes `create`, `feed` or `flush` fail. The host must destroy every instance exactly once. |
| `test_plugin_stream/` | ABI 1.4 streams, used by [`test/services/decoders/ffi/ffi_decoder_stream_test.dart`](../../../test/services/decoders/ffi/ffi_decoder_stream_test.dart). Three decoders on stream `test.counter` v1 (`value` u64, `edge` u64, `tag` string): `test_stream_producer` (one record per rising `clk` edge, value = `data`; `fail_at` makes a record invalid), `test_stream_relay` (value + 1, times + 1 fs, at most one undrained record, so a host that does not drain after every `feed_record` fails; `slots` = 1 forces `NEED_MORE_SLOTS` on its drain once; `slots` = 2 keeps returning it while asking for no more slots than it was given, until the host grows the buffer) and `test_stream_reader` (inputs `a` and optional `b`, one transaction per record labelled `<input>:<value>`; `slots` forces `NEED_MORE_SLOTS` on its first `feed_record`). The file's header comment is the specification the test's expected values are derived from. |
| `test_plugin_stream_v13/` | Reports ABI 1.3 and declares `outputs`. The loader must refuse it with "rebuild against 1.4" (`manifestInvalid`). Its own library, since the ABI version is one export per library. |
| `test_plugin_v13_slot/` | Reports ABI 1.3, declares no streams, and leaves a non-NULL value in the `streams` slot. The loader must not read the slot from a 1.3 plugin, so the decoder loads and decodes as before. |

## Building

The Dart test setup invokes [`build_test_plugins.sh`](build_test_plugins.sh) (Linux/macOS) or [`build_test_plugins.bat`](build_test_plugins.bat) (Windows) via `Process.run`. Tests are skipped when no C toolchain is available — there is no fallback path that mocks the FFI surface.

To build manually:

```bash
bash test/fixtures/decoder_plugins/build_test_plugins.sh
```

This produces, for each variant directory:

* Linux: `lib<name>.so`
* macOS: `lib<name>.dylib`
* Windows: `<name>.dll`

The shared libraries are intentionally **not committed** to the repo — they are rebuilt on demand by the test runner. The C source files and `CMakeLists.txt` files **are** committed.

## Regenerating after editing the C ABI

If `include/wavecrux_decoder.h` changes in a backward-incompatible way (MAJOR bump), the variants here continue to compile but their behaviour with respect to the loader needs review:

1. Update each variant's source to match the new ABI surface.
2. Re-run `build_test_plugins.sh` and `flutter test test/services/decoders/ffi/ffi_decoder_loader_test.dart`.
3. Update the loader's `WAVECRUX_DECODER_ABI_MAJOR` constant in lock-step.
