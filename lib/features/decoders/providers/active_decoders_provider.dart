// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';

import 'package:crux_license/crux_license.dart';
import 'package:crux_telemetry/crux_telemetry.dart';
import 'package:logging/logging.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:wavecrux/core/license/tier_unlocked_provider.dart';
import 'package:wavecrux/core/policy/wavecrux_policy_keys.dart';
import 'package:wavecrux/domain/interfaces/protocol_decoder.dart';
import 'package:wavecrux/domain/interfaces/waveform_data_source.dart';
import 'package:wavecrux/domain/models/active_decoder.dart';
import 'package:wavecrux/domain/models/decoded_transaction.dart';
import 'package:wavecrux/domain/models/decoder_config.dart';
import 'package:wavecrux/domain/models/decoder_definition.dart';
import 'package:wavecrux/domain/models/decoder_stream.dart';
import 'package:wavecrux/domain/models/persisted_decoder.dart';
import 'package:wavecrux/features/viewer/providers/waveform_source_provider.dart';
import 'package:wavecrux/plugins/decoder_registry.dart';
import 'package:wavecrux/services/collaboration/signal_identity_resolver.dart';
import 'package:wavecrux/services/decoders/decoder_chain.dart';

part 'active_decoders_provider.g.dart';

/// Captures decoder restore/signal-binding issues into the issue-reporter buffer.
final _log = Logger('wavecrux.decoders');

/// Manages the list of active protocol decoder instances in the viewer.
///
/// Each instance has a unique [ActiveDecoder.id], a registry key
/// ([ActiveDecoder.decoderId]), a signal-binding / parameter [DecoderConfig],
/// and the [DecodedTransaction]s produced by the most recent [decodeAll] run.
///
/// **The run asks the tier.** The decoder picker gates activation, but it is
/// not the only way a decoder arrives: [restoreDecoders] puts back whatever a
/// session saved, and the Pro overlay registers its decoders at every tier.
/// So [decodeAll] runs a decoder only when [tierUnlocked] admits its
/// [DecoderDefinition.requiredTier], and gives a withheld one no
/// transactions. The instance itself stays in [state], so [snapshot] writes it
/// back and its row can say why it is empty (`DecoderListEntry`). A change of
/// licence re-runs the set, so a withheld decoder follows the licence both
/// ways without a restart.
@Riverpod(keepAlive: true)
class ActiveDecodersNotifier extends _$ActiveDecodersNotifier {
  int _nextId = 0;

  /// Per-decoder-type next instance number. Monotonically increasing; numbers
  /// are never reused after removal so "SPI #1" cannot reappear after deletion.
  final Map<String, int> _nextInstanceNumbers = {};

  /// Persisted decoders this build cannot instantiate, carried verbatim from
  /// [restoreDecoders] to [snapshot] so a save does not delete them.
  ///
  /// They are not [ActiveDecoder]s and deliberately never reach [state]: there
  /// is no factory for them and nothing to decode. [heldDecodersProvider]
  /// publishes them so the signal list can show each one as "not available in
  /// this build" with its id; every change to this list is made together with
  /// a [state] assignment, which is what lets that provider follow it.
  ///
  /// Without it, opening a session in a build missing one of its decoders and
  /// then saving destroyed that decoder's configuration permanently — the
  /// viewer has no undo, and the user got no warning because from their side
  /// nothing happened. The case is not only a Pro decoder on the Open Core
  /// viewer: the FFI plugin loader registers at load time, so a plugin that is
  /// uninstalled, moved, or simply failed to load that session strands every
  /// decoder it supplied.
  ///
  /// Restoring is a whole-set replacement, so this is replaced with it rather
  /// than accumulated.
  List<PersistedDecoder> _unavailable = const [];

  /// Bumped by every state change and by every [decodeAll] start. A run
  /// whose generation is no longer current assigns nothing: its snapshot is
  /// stale, and assigning it would undo a removal or a config change made
  /// while it waited on a signal load, or put a reader built from another
  /// run's upstream on screen.
  int _decodeGeneration = 0;

  /// True between a [decodeAll] start and the end of the current run.
  bool _runInFlight = false;

  /// Called by every state mutator in the same synchronous block as its own
  /// `state =`: an in-flight run is superseded and will not assign, so a
  /// fresh one is started from the new state.
  void _supersede() {
    _decodeGeneration++;
    if (_runInFlight) unawaited(decodeAll());
  }

  @override
  List<ActiveDecoder> build() {
    ref
      ..listen<bool>(betaPeriodProvider, (_, _) => _rerunOnTierChange())
      ..listen<LicenseTier>(
        licenseTierProvider,
        (_, _) => _rerunOnTierChange(),
      );
    // Reset with [state]: the two describe one session's decoder set between
    // them, and a build that empties one while the other kept a previous
    // session's entries would let [snapshot] resurrect them.
    _unavailable = const [];
    return const [];
  }

  /// The tier [decoderId] needs. An unregistered id needs nothing: it cannot
  /// run anyway, and [restoreDecoders] never admits one.
  static LicenseTier _requiredTier(String decoderId) =>
      DecoderRegistry.instance.getDefinition(decoderId)?.requiredTier ??
      LicenseTier.openCore;

  /// Re-runs the set when the licence moves, but only if some active decoder
  /// is gated: an all-open-core set decodes the same at every tier.
  void _rerunOnTierChange() {
    final gated = state.any(
      (d) => _requiredTier(d.decoderId) != LicenseTier.openCore,
    );
    if (gated) unawaited(decodeAll());
  }

  /// Adds a new decoder instance with the given [decoderId] and [config].
  ///
  /// Assigns a per-type [ActiveDecoder.instanceNumber] that is unique and
  /// never reused.  The new instance has an empty transaction list until
  /// [decodeAll] is called.
  ///
  /// This is the one seam a user activation passes through, which is why the
  /// `decoder.opened` counter lives here rather than at the config dialog:
  /// [restoreDecoders] (session reopen), [applyCompositionRecipe] (a
  /// collaboration follower mirroring the host) and [updateConfig] (editing an
  /// existing instance) all reach the same state without anyone choosing a
  /// decoder, and counting them would inflate the one usage number used to
  /// decide which protocols earn maintenance.
  ///
  /// Returns the new instance's [ActiveDecoder.id].
  String addDecoder(String decoderId, DecoderConfig config) {
    ref
        .read(telemetryServiceProvider)
        .record(
          TelemetryEvent(
            'decoder.opened',
            properties: <String, Object?>{
              // A runtime-loaded plugin reports the literal `plugin`, never its
              // own id: the SigRok bridge alone contributes ~130 decoders whose
              // names we neither choose nor document, and an id we did not
              // author is the user's vocabulary, not ours. Built-in and Pro ids
              // are lower_snake by the `DecoderDefinition.id` convention, so
              // they satisfy the Worker's value class as they stand.
              'decoder': DecoderRegistry.instance.isUserSupplied(decoderId)
                  ? 'plugin'
                  : decoderId,
            },
          ),
        );

    // The AUDIT event, beside the telemetry one and deliberately not the same
    // shape. Telemetry maps a user-supplied plugin to the literal `plugin`
    // because the SigRok bridge alone contributes ~130 decoder names we neither
    // choose nor document, and an id we did not author has no place in an
    // aggregate metric we publish. None of that reasoning survives the move to
    // audit: this file is the ORGANIZATION's record of ITS OWN machine, and an
    // administrator asking "which decoder ran against our bus traces" is asking
    // exactly the question `plugin` refuses to answer. The real id goes in,
    // with a flag saying whether it came from us.
    ref
        .read(cruxAuditRecorderProvider)
        .record(
          WaveCruxAuditKinds.decoderActivated,
          payload: <String, Object?>{
            'decoder': decoderId,
            'userSupplied': DecoderRegistry.instance.isUserSupplied(decoderId),
          },
        );

    final id = 'decoder_${_nextId++}';
    final instanceNumber = _nextInstanceNumbers[decoderId] ?? 1;
    _nextInstanceNumbers[decoderId] = instanceNumber + 1;
    state = [
      ...state,
      ActiveDecoder(
        id: id,
        decoderId: decoderId,
        config: config,
        instanceNumber: instanceNumber,
      ),
    ];
    _supersede();
    return id;
  }

  /// Removes the decoder instance identified by [id].
  ///
  /// Every input bound to it is unbound in the same assignment, and the
  /// readers that lost it, with everything downstream of them, are emptied
  /// with [DecoderInputStatus.unbound]: no row ever shows transactions
  /// derived from a removed input, not even until the next run.
  void removeDecoder(String id) {
    final removed = state.where((d) => d.id == id).firstOrNull;
    if (removed == null) {
      state = [...state];
      _supersede();
      return;
    }
    final remaining = [
      for (final d in state)
        if (d.id != id) d,
    ];
    // Unbind every reference to the removed instance.
    final lostInput = <String, String>{};
    final unbound = [
      for (final d in remaining)
        if (d.config.inputs.values.any(
          (r) => r.names(removed.decoderId, removed.instanceNumber),
        ))
          () {
            final kept = <String, DecoderInputRef>{};
            for (final e in d.config.inputs.entries) {
              if (e.value.names(removed.decoderId, removed.instanceNumber)) {
                lostInput.putIfAbsent(d.id, () => e.key);
              } else {
                kept[e.key] = e.value;
              }
            }
            return d.copyWith(config: d.config.copyWith(inputs: kept));
          }()
        else
          d,
    ];
    // The readers that lost an input, and everything downstream of them.
    final emptied = <String, String?>{...lostInput};
    var grew = true;
    while (grew) {
      grew = false;
      for (final d in unbound) {
        if (emptied.containsKey(d.id)) continue;
        for (final e in d.config.inputs.entries) {
          final producer = instanceFor(e.value, unbound);
          if (producer != null && emptied.containsKey(producer.id)) {
            emptied[d.id] = e.key;
            grew = true;
            break;
          }
        }
      }
    }
    state = [
      for (final d in unbound)
        if (emptied.containsKey(d.id))
          d.copyWith(
            transactions: const [],
            inputStatus: DecoderInputStatus.unbound,
            inputStatusInput: emptied[d.id],
          )
        else
          d,
    ];
    _supersede();
  }

  /// The persisted decoders this build cannot instantiate, held for
  /// [snapshot]. Read it through [heldDecodersProvider], which rebuilds when
  /// it changes.
  List<PersistedDecoder> get heldDecoders => _unavailable;

  /// Drops the held decoder at [index] of [heldDecoders], so the next save no
  /// longer writes it. The user's explicit choice; nothing else discards one.
  void removeHeldDecoder(int index) {
    if (index < 0 || index >= _unavailable.length) return;
    _unavailable = List.unmodifiable([..._unavailable]..removeAt(index));
    // A fresh list notifies [heldDecodersProvider]; the decoders are unchanged.
    state = [...state];
    _supersede();
  }

  /// Removes all active decoders and clears all decoded transactions.
  ///
  /// Called by [WaveformSourceNotifier] whenever a new file is opened or the
  /// current file is closed, so stale decoder state from the previous file is
  /// never shown alongside a different waveform.
  void clearAll() {
    _nextId = 0;
    _nextInstanceNumbers.clear();
    // Held-but-unrenderable decoders belong to the session being closed. Left
    // here they would be written into the *next* file's session, which is the
    // one way this preservation could invent decoders rather than keep them.
    final hadHeld = _unavailable.isNotEmpty;
    _unavailable = const [];
    // Only emit when there is actually something to clear. openFile() calls
    // clearAll() synchronously while a mobile drawer's per-tab
    // UncontrolledProviderScope is (re)building; a redundant `state = const []`
    // on an already-empty list still notifies (the prior value may be a
    // non-canonical `[]`), and that mid-build notify makes ValueColumnPanel —
    // which watches this provider — throw "markNeedsBuild during build". A no-op
    // when already empty avoids the spurious notify and is behaviorally
    // identical on every platform (clearing nothing changes nothing).
    if (state.isNotEmpty || hadHeld) state = const [];
    // Even with nothing to clear: a run still in flight belongs to the file
    // being closed and must not assign.
    _supersede();
  }

  /// Captures the live decoder set as a list of [PersistedDecoder]
  /// records suitable for round-tripping through the `.wavecrux`
  /// session document.
  ///
  /// `id` and `transactions` are intentionally NOT carried over — see
  /// [PersistedDecoder] for the rationale. The relative order of the
  /// returned list matches the runtime order, which is the order the
  /// transaction-table tabs render.
  ///
  /// [_unavailable] rides along at the end. Appended rather than returned to
  /// its original position because the user may add, remove and reorder
  /// decoders after the restore, which makes a remembered index a lie within
  /// one session. A decoder that comes back last in the build that can finally
  /// run it is a cosmetic loss; being deleted is not.
  List<PersistedDecoder> snapshot() => [
    for (final d in state)
      PersistedDecoder(
        decoderId: d.decoderId,
        instanceNumber: d.instanceNumber,
        config: d.config,
        argbColor: d.argbColor,
      ),
    ..._unavailable,
  ];

  /// Replaces the active decoder set with [persisted] in a single state
  /// assignment, preserving each entry's `instanceNumber` so post-restart
  /// labels ("SPI #2") match the user's pre-quit view.
  ///
  /// Entries whose `decoderId` is not in [DecoderRegistry.instance]
  /// (Pro decoder opened on Open Core, uninstalled user plugin, future
  /// decoder from a newer build) are skipped silently — a single
  /// warning (`package:logging`) records the IDs for diagnostic-after-the-fact.
  /// No snackbar, no exception: the cross-tier-open case must keep the
  /// rest of the session restore working.
  ///
  /// A registered decoder is restored whatever its tier. Whether it may run
  /// is [decodeAll]'s question, asked live; restoring it regardless is what
  /// keeps a Pro decoder in the session through a stretch at Open Core.
  ///
  /// Bumps the per-type instance counter past every restored entry so
  /// a subsequent [addDecoder] call assigns the next unused number for
  /// that decoder type. The transaction lists start empty; the caller
  /// is expected to invoke [decodeAll] after the source is ready.
  ///
  /// [holdUnavailable] keeps the entries this build cannot instantiate in
  /// [_unavailable], so a later [snapshot] writes them back instead of
  /// deleting them. True for a session restore, which is the case the holding
  /// exists for. False for a collaboration follower ([applyCompositionRecipe]),
  /// which is mirroring somebody else's view rather than reopening its own
  /// document, already tells the user what it could not render, and has no
  /// business writing the host's decoders into the follower's session.
  void restoreDecoders(
    List<PersistedDecoder> persisted, {
    bool holdUnavailable = true,
  }) {
    final restored = <ActiveDecoder>[];
    final unavailable = <PersistedDecoder>[];
    for (final p in persisted) {
      if (!DecoderRegistry.instance.isRegistered(p.decoderId)) {
        unavailable.add(p);
        continue;
      }
      final id = 'decoder_${_nextId++}';
      restored.add(
        ActiveDecoder(
          id: id,
          decoderId: p.decoderId,
          config: p.config,
          instanceNumber: p.instanceNumber,
          argbColor: p.argbColor,
        ),
      );
      final next = _nextInstanceNumbers[p.decoderId] ?? 1;
      if (p.instanceNumber >= next) {
        _nextInstanceNumbers[p.decoderId] = p.instanceNumber + 1;
      }
    }
    if (unavailable.isNotEmpty) {
      _log.warning(
        'SessionService restore — ${unavailable.length} persisted decoder(s) '
        'not in DecoderRegistry: '
        '${unavailable.map((p) => p.decoderId).join(", ")}. This is expected '
        'when a Pro decoder is opened on the Open Core viewer or when a user '
        'plugin was uninstalled since the session was saved. They are held '
        'unrendered and written back on save, not dropped.',
      );
    }
    _unavailable = holdUnavailable ? List.unmodifiable(unavailable) : const [];
    state = _migrateInputs(restored, _unavailable);
    _supersede();
  }

  /// The input references of [restored] after a restore (design rules, in
  /// order):
  ///
  /// 1. a reference that names no restored and no [held] decoder is dropped,
  ///    with a warning naming both;
  /// 2. a reference to a held decoder is kept (the reader shows
  ///    "unavailable");
  /// 3. a legacy stacked decoder with no `parent` input (every session written
  ///    before 2.1) is bound to the one restored instance of its parent type
  ///    when there is exactly one, and left unbound otherwise: several used to
  ///    mean "merged", which was the defect, so the user picks one;
  /// 4. references that form a loop are kept; the run shows "loop".
  static List<ActiveDecoder> _migrateInputs(
    List<ActiveDecoder> restored,
    List<PersistedDecoder> held,
  ) {
    bool exists(DecoderInputRef r) =>
        restored.any((d) => r.names(d.decoderId, d.instanceNumber)) ||
        held.any((p) => r.names(p.decoderId, p.instanceNumber));
    return [
      for (final d in restored)
        () {
          final inputs = <String, DecoderInputRef>{};
          for (final e in d.config.inputs.entries) {
            if (exists(e.value)) {
              inputs[e.key] = e.value;
            } else {
              _log.warning(
                'Session restore: ${d.decoderId} #${d.instanceNumber} input '
                '"${e.key}" names ${e.value.decoderId} '
                '#${e.value.instanceNumber}, which the session does not '
                'have; the input is left unbound.',
              );
            }
          }
          final parentId = DecoderRegistry.instance
              .getDefinition(d.decoderId)
              ?.parentDecoderId;
          if (parentId != null && !inputs.containsKey(kParentInputName)) {
            final parents = [
              for (final p in restored)
                if (p.decoderId == parentId) p,
            ];
            if (parents.length == 1) {
              inputs[kParentInputName] = DecoderInputRef(
                decoderId: parentId,
                instanceNumber: parents.single.instanceNumber,
              );
            }
          }
          if (inputs.length == d.config.inputs.length &&
              inputs.entries.every((e) => d.config.inputs[e.key] == e.value)) {
            return d;
          }
          return d.copyWith(config: d.config.copyWith(inputs: inputs));
        }(),
    ];
  }

  // ── view-composition recipe seams ──────────────────────────────────

  /// Serialize the active decoders into a **signal-identity-based** recipe:
  /// each binding value (a backend-local `signalRef`) is rewritten to its
  /// canonical signal path via [resolver] so a follower on any backend can
  /// re-bind. The decoder id, instance number, parameters and the row's own
  /// color ride along unchanged; a follower with the decoder registered runs
  /// it on local data (the identity hash guarantees input parity). A row with
  /// no color of its own goes as none, so the follower's row inherits from the
  /// follower's own signal rows, as the presenter's does from the presenter's.
  List<PersistedDecoder> toCompositionRecipe(
    SignalIdentityResolver resolver,
  ) => [
    for (final d in state)
      PersistedDecoder(
        decoderId: d.decoderId,
        instanceNumber: d.instanceNumber,
        config: DecoderConfig(
          signalBindings: {
            for (final e in d.config.signalBindings.entries)
              e.key: e.value.isEmpty ? e.value : resolver.pathForRef(e.value),
          },
          parameters: d.config.parameters,
          // Input references name instances by decoder id and instance
          // number, which a follower's restore keeps, so they ride unchanged.
          inputs: d.config.inputs,
        ),
        argbColor: d.argbColor,
      ),
  ];

  /// Apply a presenter's decoder [recipe], rewriting each binding's canonical
  /// path back to the follower's local `signalRef` via [resolver] and replacing
  /// the active decoder set. Decoders whose id is not registered in the
  /// follower's build (a Pro decoder on Open Core) are dropped by
  /// [restoreDecoders] and reported. Bindings whose path no local variable
  /// matches are bound to the empty string (the decoder sees nulls and renders
  /// no transactions) and reported.
  ///
  /// Returns the missing-reference degradation sets. The caller is expected to
  /// invoke [decodeAll] afterwards (the bridge does, against the follower's
  /// freshly-opened waveform) — mirroring the session-restore contract.
  ({List<String> missingDecoderIds, List<String> missingSignalPaths})
  applyCompositionRecipe(
    List<PersistedDecoder> recipe,
    SignalIdentityResolver resolver,
  ) {
    final missingDecoderIds = <String>[];
    final missingSignalPaths = <String>[];
    final resolved = <PersistedDecoder>[];
    for (final p in recipe) {
      if (!DecoderRegistry.instance.isRegistered(p.decoderId)) {
        missingDecoderIds.add(p.decoderId);
      }
      final bindings = <String, String>{};
      for (final e in p.config.signalBindings.entries) {
        if (e.value.isEmpty) {
          bindings[e.key] = '';
          continue;
        }
        final ref = resolver.refForPath(e.value);
        if (ref == null) {
          missingSignalPaths.add(e.value);
          bindings[e.key] = '';
        } else {
          bindings[e.key] = ref;
        }
      }
      resolved.add(
        PersistedDecoder(
          decoderId: p.decoderId,
          instanceNumber: p.instanceNumber,
          config: DecoderConfig(
            signalBindings: bindings,
            parameters: p.config.parameters,
            inputs: p.config.inputs,
          ),
          argbColor: p.argbColor,
        ),
      );
    }
    // restoreDecoders drops unregistered ids here rather than holding them for
    // the next save: we have already recorded them above for the degradation
    // banner, so the follower is told, and a mirrored view is the host's
    // document, not one to write the host's decoders into.
    restoreDecoders(resolved, holdUnavailable: false);
    return (
      missingDecoderIds: missingDecoderIds,
      missingSignalPaths: missingSignalPaths,
    );
  }

  /// Replaces every decoder's config, held decoders included, with
  /// [transform]'s result in one state assignment. Ids, instance numbers and
  /// order are unchanged and transactions are kept; the caller re-runs
  /// [decodeAll] if the bindings moved.
  ///
  /// The reload seam for binding paths: `SessionNotifier.reloadCurrentFile`
  /// records each binding's hierarchical path against the old file, reopens,
  /// then re-points the refs at the new file. Calls [transform] once per
  /// active decoder, in [state] order, then once per held decoder.
  void mapConfigs(
    DecoderConfig Function(String owner, DecoderConfig config) transform,
  ) {
    final next = [
      for (final d in state)
        d.copyWith(
          config: transform('${d.decoderId} #${d.instanceNumber}', d.config),
        ),
    ];
    _unavailable = List.unmodifiable([
      for (final p in _unavailable)
        p.copyWith(
          config: transform('${p.decoderId} #${p.instanceNumber}', p.config),
        ),
    ]);
    state = next;
    _supersede();
  }

  /// Replaces the [DecoderConfig] for the decoder instance identified by [id]
  /// without changing its [ActiveDecoder.instanceNumber] or position.
  void updateConfig(String id, DecoderConfig config) {
    state = [
      for (final ActiveDecoder d in state)
        if (d.id == id) d.copyWith(config: config) else d,
    ];
    _supersede();
  }

  /// Gives the decoder instance [id] its own row color, as a 32-bit ARGB
  /// value, or with null takes it back so the row inherits again
  /// (`decoderRowColors`). Returns false, changing nothing, when no active
  /// decoder has that id.
  bool setColor(String id, int? argbColor) {
    if (!state.any((d) => d.id == id)) return false;
    state = [
      for (final ActiveDecoder d in state)
        if (d.id == id) d.copyWith(argbColor: argbColor) else d,
    ];
    return true;
  }

  /// Runs all active decoders against the loaded waveform and updates
  /// [ActiveDecoder.transactions] on each instance.
  ///
  /// One loop over [planDecodeRun]'s order, so every bound input's producer
  /// runs, through its flush, before its reader starts:
  ///
  /// - **No inputs**: the decoder gets raw signal data via [SignalValueQuery]
  ///   and [SignalChangesQuery] callbacks built from the loaded waveform. A
  ///   [StreamProducerDecoder] that a reader is bound to is asked for exactly
  ///   the outputs its readers read.
  /// - **Legacy `parent` input** ([StackedDecoder]): the bound instance's
  ///   sorted transactions, never the merge of every instance of the type.
  /// - **Stream inputs** ([StreamConsumerDecoder]): each bound input's
  ///   records, projected to the reader's fields and in host order
  ///   (`decoder_chain.dart`).
  ///
  /// A reader gets nothing, with its [ActiveDecoder.inputStatus] saying why,
  /// when a required input is unbound or any bound input's producer is held,
  /// withheld, stopped early, no longer compatible, in a loop, or itself not
  /// ok. Records live only inside one run.
  ///
  /// Loads any unloaded signals referenced in each decoder's bindings before
  /// running. No-ops when no waveform is loaded or [state] is empty.
  ///
  /// A decoder whose tier this seat does not have is not run: it keeps its
  /// place with no transactions, so nothing downstream (the transaction lane,
  /// the table, an assistant tool reading transactions, a reader bound to it)
  /// has anything of it to show. The tier is read once per run, so one run
  /// never mixes two answers.
  ///
  /// A run superseded by a state change, or by a newer run, assigns nothing
  /// (see [_supersede]).
  Future<void> decodeAll() async {
    final gen = ++_decodeGeneration;
    _runInFlight = true;
    try {
      await _decodeAll(gen);
    } finally {
      if (gen == _decodeGeneration) _runInFlight = false;
    }
  }

  Future<void> _decodeAll(int gen) async {
    final source = ref.read(waveformSourceProvider).value;
    if (source == null || state.isEmpty) return;
    final snapshot = state;
    final registry = DecoderRegistry.instance;

    // Read directly, not through `tierUnlockedProvider`: this also runs from
    // the licence listener in [build], where the derived provider may not yet
    // have seen the change.
    final beta = ref.read(betaPeriodProvider);
    final tier = ref.read(licenseTierProvider);
    final withheld = <String>{
      for (final d in snapshot)
        if (!tierUnlocked(
          _requiredTier(d.decoderId),
          beta: beta,
          tier: tier,
        ))
          d.id,
    };

    final startTime = source.startTime;
    final endTime = source.endTime;
    final timescale = source.timescale;

    final plan = planDecodeRun(
      snapshot,
      registry,
      held: {for (final p in _unavailable) (p.decoderId, p.instanceNumber)},
    );

    // The outputs each producer's readers read, keyed by producer id.
    final requested = <String, Set<String>>{};
    for (final inputs in plan.inputs.values) {
      for (final r in inputs) {
        final output = r.output;
        if (r.kind == ResolvedInputKind.bound && output != null) {
          (requested[r.producerId!] ??= <String>{}).add(output.name);
        }
      }
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    // The third field is null when every bound signal loaded; otherwise the
    // status that says why one did not (`tooLarge`: a remote signal too
    // large to load whole; `loadFailed`: any other failed load). The decoder
    // must not run then: it would read nulls for the missing signal and
    // report ok with no transactions.
    Future<
      (
        String? Function(String, int),
        List<(int, String)> Function(String, int, int),
        DecoderInputStatus?,
      )
    >
    buildCallbacks(Map<String, String> bindings) async {
      DecoderInputStatus? failed;
      final refs = [
        for (final signalRef in bindings.values)
          if (signalRef.isNotEmpty && !source.isSignalLoaded(signalRef))
            signalRef,
      ];
      if (refs.isNotEmpty) {
        try {
          // Together, so a remote source answers the whole set in one batch
          // and checks it against its analysis budget at once.
          await source.loadSignals(refs);
          // A remote source answers the synchronous queries only for signals
          // loaded whole, and promises every signal of a load that completes
          // is loaded; check it, so a load that completes short is never
          // read as data. (Only there: other sources' isSignalLoaded is not
          // a promise, and the local stubs always say false.)
          if (source is RemoteQuerySource &&
              !refs.every(source.isSignalLoaded)) {
            failed = DecoderInputStatus.loadFailed;
            _log.warning(
              'Decoder signals $refs: the load completed with some not '
              'loaded',
            );
          }
        } on RemoteSignalTooLargeException catch (e) {
          failed = DecoderInputStatus.tooLarge;
          _log.warning('Decoder signal too large to load: $e');
        } on RemoteAnalysisBudgetException catch (e) {
          failed = DecoderInputStatus.tooLarge;
          _log.warning('Decoder signals over the analysis budget: $e');
        } on Exception catch (e) {
          // The link dropped, or the server or the engine failed the read:
          // the decoder does not run on a missing input. Logged, so the
          // status line's cause is on record.
          failed = DecoderInputStatus.loadFailed;
          _log.warning('Decoder signals $refs failed to load: $e');
        }
      }
      String? query(String logicalName, int time) {
        final signalRef = bindings[logicalName];
        if (signalRef == null || signalRef.isEmpty) return null;
        return source.valueAt(signalRef, time);
      }

      List<(int, String)> changesQuery(String logicalName, int start, int end) {
        final signalRef = bindings[logicalName];
        if (signalRef == null || signalRef.isEmpty) return [];
        return source
            .changesInRange(signalRef, start, end)
            .map((c) => (c.time, c.value))
            .toList();
      }

      return (query, changesQuery, failed);
    }

    // ── the run, in plan order ───────────────────────────────────────────────

    final results = <String, ActiveDecoder>{};
    // What a reader of each instance gets: ok, or the status that propagates.
    final health = <String, DecoderInputStatus>{};
    final records = <String, Map<String, List<StreamRecord>>>{};
    final transactionsOf = <String, List<DecodedTransaction>>{};

    for (final active in plan.order) {
      final def = registry.getDefinition(active.decoderId);
      final factory = registry.getFactory(active.decoderId);

      if (withheld.contains(active.id)) {
        results[active.id] = active.copyWith(
          transactions: const [],
          inputStatus: DecoderInputStatus.none,
          inputStatusInput: null,
        );
        health[active.id] = DecoderInputStatus.withheld;
        continue;
      }
      if (def == null || factory == null) {
        results[active.id] = active.copyWith(
          inputStatus: DecoderInputStatus.none,
          inputStatusInput: null,
        );
        health[active.id] = DecoderInputStatus.unavailable;
        continue;
      }

      final resolved = plan.inputs[active.id] ?? const <ResolvedInput>[];
      final (status, statusInput) = plan.inLoop.contains(active.id)
          ? (
              DecoderInputStatus.cycle,
              resolved
                  .where((r) => plan.inLoop.contains(r.producerId))
                  .firstOrNull
                  ?.name,
            )
          : _inputStatus(def, resolved, health);
      if (status != DecoderInputStatus.none &&
          status != DecoderInputStatus.ok) {
        results[active.id] = active.copyWith(
          transactions: const [],
          inputStatus: status,
          inputStatusInput: statusInput,
        );
        health[active.id] = status;
        continue;
      }

      // Every bound signal, loaded already or not, is held from before the
      // load until the decoder has run: a remote source makes room for the
      // unloaded ones by evicting signals nobody holds, and a binding another
      // view loaded earlier must not be one of them (the decoder would read
      // nulls from it and report ok).
      final bound = [
        for (final signalRef in active.config.signalBindings.values)
          if (signalRef.isNotEmpty) signalRef,
      ];
      source.holdSignals(bound);
      var output = const DecoderOutput(transactions: []);
      try {
        final (query, changesQuery, loadStatus) = await buildCallbacks(
          active.config.signalBindings,
        );
        if (gen != _decodeGeneration) return;
        if (loadStatus != null) {
          results[active.id] = active.copyWith(
            transactions: const [],
            inputStatus: loadStatus,
            inputStatusInput: null,
          );
          health[active.id] = loadStatus;
          continue;
        }
        final decoder = factory(active.config);
        final wanted = requested[active.id] ?? const <String>{};
        try {
          if (def.parentDecoderId != null && decoder is StackedDecoder) {
            final parent = resolved
                .where((r) => r.name == kParentInputName)
                .firstOrNull
                ?.producerId;
            output = DecoderOutput(
              transactions: decoder.decodeStacked(
                [...?transactionsOf[parent]],
                startTime,
                endTime,
                query,
                changesQuery,
                timescale: timescale,
              ),
            );
          } else if (def.inputs.isNotEmpty &&
              decoder is StreamConsumerDecoder) {
            final inputs = <String, List<StreamRecord>>{
              for (final r in resolved)
                if (r.kind == ResolvedInputKind.bound)
                  r.name: projectAndSort(
                    r.output!,
                    def.inputNamed(r.name)!,
                    records[r.producerId]?[r.output!.name] ??
                        const <StreamRecord>[],
                  ),
            };
            output = decoder.decodeRecords(
              inputs,
              outputs: wanted,
              timescale: timescale,
            );
          } else if (wanted.isNotEmpty && decoder is StreamProducerDecoder) {
            output = decoder.decodeWithOutputs(
              startTime,
              endTime,
              query,
              changesQuery,
              outputs: wanted,
              timescale: timescale,
            );
          } else {
            output = DecoderOutput(
              transactions: decoder.decode(
                startTime,
                endTime,
                query,
                changesQuery,
                timescale: timescale,
              ),
            );
          }
        } on Exception catch (_) {
          output = const DecoderOutput(transactions: [], complete: false);
        }
      } finally {
        source.releaseSignals(bound);
      }
      // Sort once at the provider boundary by ascending startTime. Decoders
      // that emit at completion time (AXI4-full and friends) produce unsorted,
      // overlapping transactions; TransactionPainter's binary-searched visible
      // window and the transaction table both require ascending startTime.
      final sorted = [...output.transactions]
        ..sort((a, b) => a.startTime.compareTo(b.startTime));
      transactionsOf[active.id] = sorted;
      records[active.id] = output.records;
      health[active.id] = output.complete
          ? DecoderInputStatus.ok
          : DecoderInputStatus.failed;
      results[active.id] = active.copyWith(
        transactions: sorted,
        inputStatus: status,
        inputStatusInput: null,
      );
    }

    if (gen != _decodeGeneration) return;
    // The run worked from the decoders as they were when it started and
    // awaited signal loads on the way, so a row color set meanwhile (the
    // picker, `set_item_color`) is on the current state, not on [snapshot].
    // Take each row's color from the current state, so the run never undoes it.
    final colorNow = {for (final d in state) d.id: d.argbColor};
    state = [
      for (final d in snapshot)
        if (colorNow.containsKey(d.id) &&
            colorNow[d.id] != (results[d.id] ?? d).argbColor)
          (results[d.id] ?? d).copyWith(argbColor: colorNow[d.id])
        else
          results[d.id] ?? d,
    ];
  }

  /// The input status of a reader of [definition] whose inputs resolved as
  /// [resolved], given the [health] of the instances already run: the first
  /// input, in declaration order, that is not fine decides it.
  static (DecoderInputStatus, String?) _inputStatus(
    DecoderDefinition definition,
    List<ResolvedInput> resolved,
    Map<String, DecoderInputStatus> health,
  ) {
    if (!definition.hasInputs) return (DecoderInputStatus.none, null);
    for (final r in resolved) {
      switch (r.kind) {
        case ResolvedInputKind.unbound:
          // An optional input left at None is the user's choice: the reader
          // runs on its other inputs.
          if (definition.isInputRequired(r.name)) {
            return (DecoderInputStatus.unbound, r.name);
          }
        case ResolvedInputKind.unavailable:
          return (DecoderInputStatus.unavailable, r.name);
        case ResolvedInputKind.incompatible:
          return (DecoderInputStatus.incompatible, r.name);
        case ResolvedInputKind.bound:
          // A bound input, required or optional, whose producer is not ok
          // gives the reader nothing: partial input is refused.
          final producer = health[r.producerId];
          if (producer != DecoderInputStatus.ok) {
            return (producer ?? DecoderInputStatus.unavailable, r.name);
          }
      }
    }
    return (DecoderInputStatus.ok, null);
  }
}

/// The session decoders this build cannot load (a Pro decoder on the Open Core
/// viewer, or one from a plugin that is missing or failed to load), held by
/// [ActiveDecodersNotifier] so a save writes them back.
///
/// The signal list renders one "not available in this build" row per entry,
/// after the active decoders, and the canvas and value column reserve a
/// matching blank lane so the three columns stay aligned. A collaboration
/// follower holds none ([ActiveDecodersNotifier.applyCompositionRecipe]), so
/// it neither shows nor saves them.
@Riverpod(keepAlive: true)
List<PersistedDecoder> heldDecoders(Ref ref) {
  // The notifier changes its held list only together with a state assignment,
  // so watching the state is what re-reads it.
  ref.watch(activeDecodersProvider);
  return ref.read(activeDecodersProvider.notifier).heldDecoders;
}
