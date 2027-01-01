// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The worker's side of windowed reads (`WellenProvider.openStream` and
// `readWindow`): copying a `wellen_stream_read` result out of the native
// handle, and adopting it on the main isolate.

part of 'wellen_provider_io.dart';

/// Result [index] of the worker's last `wellen_stream_read`, copied into Dart
/// typed lists to send to the main isolate (a windowed read is bounded by its
/// cap, so a copy costs little).
Map<String, Object?> _streamResult(
  WellenFfi wffi,
  ffi.Pointer<WellenHandle> handle,
  int index,
) {
  return using((arena) {
    final countOut = arena<ffi.Uint64>();
    final bytesOut = arena<ffi.Uint64>();
    final totalOut = arena<ffi.Uint64>();
    final overOut = arena<ffi.Int32>();
    final beforeLenOut = arena<ffi.Uint64>();
    final ok = wffi.wellen_stream_result_info(
      handle,
      index,
      countOut,
      bytesOut,
      totalOut,
      overOut,
      beforeLenOut,
    );
    if (ok != 0) throw StateError('No stream result $index');
    final count = countOut.value;
    final bytes = bytesOut.value;
    // UINT64_MAX (no value before the window) reads as -1 in a Dart int.
    final beforeLen = beforeLenOut.value;
    final hasBefore = beforeLen >= 0;
    final times = arena<ffi.Uint64>(count == 0 ? 1 : count);
    final offsets = arena<ffi.Uint32>(count + 1);
    final values = arena<ffi.Uint8>(bytes == 0 ? 1 : bytes);
    final before = arena<ffi.Uint8>(hasBefore && beforeLen > 0 ? beforeLen : 1);
    final written = wffi.wellen_stream_result_copy(
      handle,
      index,
      times,
      offsets,
      values,
      before,
      count,
      bytes,
      hasBefore ? beforeLen : 0,
    );
    if (written != count) throw StateError('Copying stream result failed');
    return {
      'before': hasBefore
          ? String.fromCharCodes(before.asTypedList(beforeLen))
          : null,
      'times': Uint64List.fromList(times.asTypedList(count)),
      'offsets': Uint32List.fromList(offsets.asTypedList(count + 1)),
      'values': Uint8List.fromList(values.asTypedList(bytes)),
      'total': totalOut.value,
      'overCap': overOut.value != 0,
    };
  });
}

CompactChanges _compactFromCopies(Map<String, dynamic> r) {
  final offsets = r['offsets'] as Uint32List;
  final values = r['values'] as Uint8List;
  return CompactChanges(
    times: r['times'] as Uint64List,
    valueOffsets: offsets,
    valueBuf: values,
    xChangeIndex: buildXChangeIndex(offsets, values),
  );
}
