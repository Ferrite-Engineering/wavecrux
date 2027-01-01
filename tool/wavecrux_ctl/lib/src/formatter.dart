// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';

/// Formats WCP response data maps into human-readable CLI output.
class Formatter {
  const Formatter._();

  /// Formats a `wavecrux.getState` response data map.
  static String formatState(Map<String, dynamic> result) {
    final file = result['file'] as String?;
    final isLoaded = result['is_loaded'] as bool? ?? false;
    final cursor = result['cursor'];
    final secondary = result['secondary_cursor'];
    final tpp = result['ticks_per_pixel'];
    final signalCount = result['signal_count'] as int? ?? 0;

    final sb = StringBuffer()
      ..writeln('File:      ${file ?? '(none)'}')
      ..writeln('Loaded:    $isLoaded')
      ..writeln('Cursor:    ${cursor != null ? '$cursor ticks' : '(none)'}');
    if (secondary != null) sb.writeln('Cursor 2:  $secondary ticks');
    sb
      ..writeln(
        'Zoom:      ${tpp != null ? (tpp as num).toStringAsFixed(4) : '?'}'
        ' ticks/px',
      )
      ..write('Signals:   $signalCount');
    // The workspace's tabs, the active one marked, with the id
    // `wavecrux.setActiveTab` takes. Absent from an app that predates it.
    final tabs = result['tabs'] as List<dynamic>? ?? const <dynamic>[];
    for (final t in tabs.cast<Map<String, dynamic>>()) {
      final mark = t['active'] == true ? '*' : ' ';
      sb.write(
        '\nTab:     $mark ${t['tab_id']}  ${t['file'] as String? ?? '(none)'}',
      );
    }
    return sb.toString();
  }

  /// Formats a `get_item_list` response data map.
  static String formatItems(Map<String, dynamic> result) {
    final items = result['items'] as List<dynamic>? ?? [];
    if (items.isEmpty) return '(no signals displayed)';

    const idWidth = 4;
    final sb = StringBuffer()..writeln('${'ID'.padLeft(idWidth)}  PATH');
    for (final i in items) {
      final item = i as Map<String, dynamic>;
      final id = (item['id'] as int? ?? 0).toString().padLeft(idWidth);
      final path = item['path'] as String? ?? '';
      sb.writeln('$id  $path');
    }
    return sb.toString().trimRight();
  }

  /// Formats a `wavecrux.getHierarchy` response data map as a tree.
  static String formatHierarchy(Map<String, dynamic> result) {
    final scopes = result['scopes'] as List<dynamic>? ?? [];
    if (scopes.isEmpty) return '(no hierarchy — is a file loaded?)';

    final sb = StringBuffer();
    for (var i = 0; i < scopes.length; i++) {
      _printScope(
        sb,
        scopes[i] as Map<String, dynamic>,
        '',
        i == scopes.length - 1,
      );
    }
    return sb.toString().trimRight();
  }

  static void _printScope(
    StringBuffer sb,
    Map<String, dynamic> scope,
    String prefix,
    bool isLast,
  ) {
    final connector = isLast ? '└── ' : '├── ';
    final extension = isLast ? '    ' : '│   ';
    final name = scope['name'] as String? ?? '';
    final type = scope['type'] as String? ?? '';
    sb.writeln('$prefix$connector$name ($type)');

    final variables = scope['variables'] as List<dynamic>? ?? [];
    final children = scope['children'] as List<dynamic>? ?? [];
    final total = variables.length + children.length;
    var index = 0;

    for (final v in variables) {
      final vConn = index == total - 1 ? '└── ' : '├── ';
      final variable = v as Map<String, dynamic>;
      final vName = variable['name'] as String? ?? '';
      final vType = variable['var_type'] as String? ?? '';
      final width = variable['bit_width'] as int?;
      final widthStr = width != null ? ', ${width}b' : '';
      sb.writeln('$prefix$extension$vConn$vName [$vType$widthStr]');
      index++;
    }
    for (var i = 0; i < children.length; i++) {
      _printScope(
        sb,
        children[i] as Map<String, dynamic>,
        '$prefix$extension',
        index == total - 1,
      );
      index++;
    }
  }

  /// Formats a `wavecrux.getValueAt` response data map.
  static String formatValue(Map<String, dynamic> result) {
    final path = result['signal_path'] as String? ?? '';
    final time = result['time'];
    final value = result['value'] as String? ?? '(null)';
    return '$path @ tick $time: $value';
  }

  /// Formats a `wavecrux.getTransitionsInWindow` response data map: each
  /// signal with its value at the start, then one line per change, then how
  /// to continue when it was cut short.
  static String formatTransitions(Map<String, dynamic> result) {
    final sb = StringBuffer();
    final signals = result['signals'] as List<dynamic>? ?? [];
    for (final s in signals.cast<Map<String, dynamic>>()) {
      sb.writeln('${s['signal']} (at start: ${s['valueAtStart'] ?? '-'})');
      final transitions = s['transitions'] as List<dynamic>? ?? [];
      for (final t in transitions.cast<Map<String, dynamic>>()) {
        sb.writeln('  ${t['time']}  ${t['value']}');
      }
      if (s['truncated'] == true) {
        sb.writeln(
          '  ${s['returned']} of ${s['transitionCount']}; '
          'more from tick ${s['next_from']}',
        );
      }
    }
    final split = result['same_tick_split'] as List<dynamic>? ?? [];
    for (final path in split) {
      sb.writeln(
        '$path changes more than once at its last tick returned; '
        'ask again with a higher --limit to see every change at it',
      );
    }
    return sb.toString().trimRight();
  }

  /// Formats a `wavecrux.listDecoders` response data map: the decoders in
  /// the tab, then the ids that can be added.
  static String formatDecoders(Map<String, dynamic> result) {
    final sb = StringBuffer();
    final instances = result['instances'] as List<dynamic>? ?? [];
    if (instances.isEmpty) sb.writeln('(no decoders in the active tab)');
    for (final i in instances.cast<Map<String, dynamic>>()) {
      final withheld = i['withheld'] == true ? '  (needs a license)' : '';
      final status = i['input_status'];
      final about = i['input_status_input'];
      final input = status == null || status == 'ok'
          ? ''
          : '  (input ${about == null ? '' : '$about '}$status)';
      sb.writeln(
        '${i['instance']}  ${i['label']}  '
        '${i['transaction_count']} transaction(s)$withheld$input',
      );
      final inputs = i['inputs'] as Map<String, dynamic>? ?? {};
      for (final entry in inputs.entries) {
        final bound = entry.value as Map<String, dynamic>?;
        sb.writeln(
          '  input ${entry.key} <- '
          '${bound == null ? '-' : _producer(bound['instance'], bound['output'])}',
        );
      }
    }
    final available = result['available'] as List<dynamic>? ?? [];
    if (available.isNotEmpty) {
      sb.writeln('Available:');
      for (final d in available.cast<Map<String, dynamic>>()) {
        sb.writeln('  ${d['decoder']}  ${d['name']}');
        for (final input
            in (d['inputs'] as List<dynamic>? ?? [])
                .cast<Map<String, dynamic>>()) {
          final reads = input['stream'] ?? input['transactions_of'];
          final optional = input['optional'] == true ? ', optional' : '';
          sb.writeln('    reads ${input['name']}: $reads$optional');
        }
        for (final output
            in (d['outputs'] as List<dynamic>? ?? [])
                .cast<Map<String, dynamic>>()) {
          sb.writeln('    produces ${output['name']}: ${output['stream']}');
        }
      }
    }
    return sb.toString().trimRight();
  }

  /// `instance (output)`, or the instance alone for a transactions input.
  static String _producer(Object? instance, Object? output) =>
      output == null ? '$instance' : '$instance ($output)';

  /// Formats a `wavecrux.addDecoder` or `wavecrux.configureDecoder` response
  /// data map: the instance, each binding with its signal, and what is
  /// missing.
  static String formatDecoderBinding(Map<String, dynamic> result) {
    final sb = StringBuffer();
    final done = result['added'] ?? result['applied'];
    if (done == true) {
      sb.writeln(
        '${result['instance']}  ${result['label']}  '
        '${result['transaction_count']} transaction(s)',
      );
    } else {
      sb.writeln('Not applied: required inputs are unbound.');
    }
    final bindings = result['bindings'] as List<dynamic>? ?? [];
    for (final b in bindings.cast<Map<String, dynamic>>()) {
      final how = b['how'] == null ? '' : '  (${b['how']})';
      sb.writeln('  ${b['name']} = ${b['signal'] ?? '-'}$how');
    }
    final inputs = result['inputs'];
    if (inputs is List) {
      for (final i in inputs.cast<Map<String, dynamic>>()) {
        final how = i['how'] == null ? '' : ' [${i['how']}]';
        final producer = i['instance'] == null
            ? '-'
            : _producer(i['instance'], i['output']);
        sb.writeln('  input ${i['input']} <- $producer$how');
      }
    }
    final missing = [
      ...result['missing'] as List<dynamic>? ?? [],
      ...result['missing_inputs'] as List<dynamic>? ?? [],
    ];
    if (missing.isNotEmpty) sb.writeln('Missing: ${missing.join(', ')}');
    return sb.toString().trimRight();
  }

  /// Formats a `wavecrux.getTransactions` response data map: one line per
  /// transaction, then how to continue when it was cut short.
  static String formatTransactions(Map<String, dynamic> result) {
    final sb = StringBuffer();
    final txs = result['transactions'] as List<dynamic>? ?? [];
    for (final t in txs.cast<Map<String, dynamic>>()) {
      final error = t['is_error'] == true
          ? '  [error: ${t['error_message'] ?? ''}]'
          : '';
      sb.writeln('${t['start']}  ${t['end']}  ${t['label']}$error');
    }
    if (result['truncated'] == true) {
      sb.writeln(
        '${result['returned']} of ${result['total']}; '
        'more from tick ${result['next_from']}',
      );
    }
    if (result['same_tick_split'] == true) {
      sb.writeln(
        'Several transactions start at the last tick returned; ask again '
        'with a higher --limit to see them all',
      );
    }
    return sb.toString().trimRight();
  }

  /// Returns the raw JSON of [result], for use with --json.
  static String rawJson(Map<String, dynamic> result) => jsonEncode(result);
}
