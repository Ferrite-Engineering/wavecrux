// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

// The worker isolate's hierarchy walk, metadata reads and enum converters
// for WellenProvider: everything the worker does to describe an opened
// file, as opposed to loading its signals (wellen_provider_io.dart).

part of 'wellen_provider_io.dart';

// ── Hierarchy construction (worker) ──────────────────────────────────────────

List<Scope> _buildRootScopes(
  WellenFfi wffi,
  ffi.Pointer<WellenHandle> handle,
) {
  final totalScopes = wffi.wellen_num_scopes(handle);
  final totalVars = wffi.wellen_num_vars(handle);

  // Variables declared outside any scope (yosys-smtbmc writes `smt_step` and
  // `smt_clock` before its first `$scope`) sit in one unnamed root scope,
  // ahead of the named ones; a file with no scopes at all shows only it.
  final rootLevel = _buildRootLevelVarScope(wffi, handle, totalVars);
  if (totalScopes == 0) return rootLevel;

  final named = using((arena) {
    // One pair of worst-case index buffers shared across the entire walk.
    // Allocating these per scope is quadratic in design size: a gate-level
    // netlist with 142k scopes / 1.3M vars would otherwise calloc (and zero)
    // a totalVars-sized buffer 142k times — ~6.4 s of pure allocator traffic
    // for a file wellen itself parses in under 200 ms. Sharing is safe
    // because every fill is copied into a Dart list before the walk recurses.
    final scopeBuf = arena<ffi.Uint64>(totalScopes);
    final varBuf = arena<ffi.Uint64>(totalVars == 0 ? 1 : totalVars);
    final indexBuf = arena<ffi.Int64>(2);
    final count = wffi.wellen_root_scopes(handle, scopeBuf, totalScopes);
    if (count <= 0) return const <Scope>[];
    // Copy the root indices out before recursing — _buildScope reuses
    // scopeBuf for its own child queries.
    final rootIndices = List<int>.generate(count, (i) => scopeBuf[i]);
    return [
      for (final idx in rootIndices)
        _buildScope(
          wffi,
          handle,
          idx,
          '',
          scopeBuf,
          totalScopes,
          varBuf,
          totalVars,
          indexBuf,
        ),
    ];
  });
  return [...rootLevel, ...named];
}

/// Variables declared at the top level with no enclosing scope, as one
/// unnamed root scope (empty when there are none).
List<Scope> _buildRootLevelVarScope(
  WellenFfi wffi,
  ffi.Pointer<WellenHandle> handle,
  int totalVars,
) {
  if (totalVars == 0) return const [];
  return using((arena) {
    final buf = arena<ffi.Uint64>(totalVars);
    final indexBuf = arena<ffi.Int64>(2);
    final count = wffi.wellen_root_vars(handle, buf, totalVars);
    if (count <= 0) return const <Scope>[];
    final vars = List.generate(
      count,
      (i) => _buildVariable(wffi, handle, buf[i], '', indexBuf),
    );
    return [
      Scope(name: '', type: ScopeType.module, path: '', variables: vars),
    ];
  });
}

/// Builds one [Scope] subtree. [scopeBuf] / [varBuf] are the walk-wide
/// scratch index buffers allocated once in [_buildRootScopes] — each fill
/// below is copied into a Dart list before recursing, so reuse is safe.
/// [indexBuf] holds two `int64`s for each variable's declared range, read
/// out before the next variable's.
Scope _buildScope(
  WellenFfi wffi,
  ffi.Pointer<WellenHandle> handle,
  int idx,
  String parentPath,
  ffi.Pointer<ffi.Uint64> scopeBuf,
  int totalScopes,
  ffi.Pointer<ffi.Uint64> varBuf,
  int totalVars,
  ffi.Pointer<ffi.Int64> indexBuf,
) {
  final namePtr = wffi.wellen_scope_name(handle, idx);
  final name = namePtr.address != 0
      ? namePtr.cast<Utf8>().toDartString()
      : '<scope$idx>';
  final scopeTypeInt = wffi.wellen_scope_type(handle, idx);
  final path = parentPath.isEmpty ? name : '$parentPath.$name';

  final scopeCount = wffi.wellen_scope_child_scopes(
    handle,
    idx,
    scopeBuf,
    totalScopes,
  );
  final childScopeIndices = scopeCount <= 0
      ? const <int>[]
      : List<int>.generate(scopeCount, (i) => scopeBuf[i]);

  final varCount = totalVars == 0
      ? 0
      : wffi.wellen_scope_child_vars(handle, idx, varBuf, totalVars);
  final childVarIndices = varCount <= 0
      ? const <int>[]
      : List<int>.generate(varCount, (i) => varBuf[i]);

  return Scope(
    name: name,
    type: _toScopeType(scopeTypeInt),
    path: path,
    childScopes: [
      for (final ci in childScopeIndices)
        _buildScope(
          wffi,
          handle,
          ci,
          path,
          scopeBuf,
          totalScopes,
          varBuf,
          totalVars,
          indexBuf,
        ),
    ],
    variables: [
      for (final vi in childVarIndices)
        _buildVariable(wffi, handle, vi, path, indexBuf),
    ],
  );
}

Variable _buildVariable(
  WellenFfi wffi,
  ffi.Pointer<WellenHandle> handle,
  int idx,
  String scopePath,
  ffi.Pointer<ffi.Int64> indexBuf,
) {
  final namePtr = wffi.wellen_var_name(handle, idx);
  final name = namePtr.address != 0
      ? namePtr.cast<Utf8>().toDartString()
      : '<var$idx>';
  final varTypeInt = wffi.wellen_var_type(handle, idx);
  final dirInt = wffi.wellen_var_direction(handle, idx);
  final length = wffi.wellen_var_length(handle, idx);
  final signalRef = wffi.wellen_var_signal_ref(handle, idx);
  // 1: the declaration gives a range; 0: none; -1: an error, read as none.
  final hasIndex =
      wffi.wellen_var_index(handle, idx, indexBuf, indexBuf + 1) == 1;

  return Variable(
    name: name,
    varType: _toVarType(varTypeInt),
    direction: _toVarDirection(dirInt),
    // Signal refs from wellen are opaque u32 values; stringify for the interface.
    signalRef: signalRef.toString(),
    scopePath: scopePath,
    bitWidth: length > 0 ? length : null,
    indexRange: hasIndex ? VarIndexRange(indexBuf[0], indexBuf[1]) : null,
  );
}

// ── Metadata helpers (worker) ─────────────────────────────────────────────────

Timescale? _readTimescale(
  WellenFfi wffi,
  ffi.Pointer<WellenHandle> handle,
) {
  return using((arena) {
    final factorPtr = arena<ffi.Uint32>();
    final expPtr = arena<ffi.Int32>();
    final present = wffi.wellen_get_timescale(handle, factorPtr, expPtr);
    if (present == 0) return null;
    return Timescale(
      factor: factorPtr.value,
      unit: _expToTimescaleUnit(expPtr.value),
    );
  });
}

String? _readCString(ffi.Pointer<ffi.Char> ptr) {
  if (ptr.address == 0) return null;
  final s = ptr.cast<Utf8>().toDartString();
  return s.isEmpty ? null : s;
}

// ── Enum converters (worker) ──────────────────────────────────────────────────

ScopeType _toScopeType(int v) => switch (v) {
  WELLEN_SCOPE_MODULE => ScopeType.module,
  WELLEN_SCOPE_TASK => ScopeType.task,
  WELLEN_SCOPE_FUNCTION => ScopeType.function,
  WELLEN_SCOPE_BEGIN => ScopeType.begin,
  WELLEN_SCOPE_FORK => ScopeType.fork,
  WELLEN_SCOPE_GENERATE => ScopeType.generate,
  WELLEN_SCOPE_STRUCT => ScopeType.struct,
  WELLEN_SCOPE_UNION => ScopeType.union,
  WELLEN_SCOPE_CLASS => ScopeType.svClass,
  WELLEN_SCOPE_INTERFACE => ScopeType.svInterface,
  WELLEN_SCOPE_PACKAGE => ScopeType.svPackage,
  WELLEN_SCOPE_PROGRAM => ScopeType.svProgram,
  WELLEN_SCOPE_SV_ARRAY => ScopeType.svArray,
  WELLEN_SCOPE_VHDL_ARCH => ScopeType.vhdlArchitecture,
  WELLEN_SCOPE_VHDL_PROC => ScopeType.vhdlProcedure,
  WELLEN_SCOPE_VHDL_FUNC => ScopeType.vhdlFunction,
  WELLEN_SCOPE_VHDL_RECORD => ScopeType.vhdlRecord,
  WELLEN_SCOPE_VHDL_PROCESS => ScopeType.vhdlProcess,
  WELLEN_SCOPE_VHDL_BLOCK => ScopeType.vhdlBlock,
  WELLEN_SCOPE_VHDL_FOR_GEN => ScopeType.vhdlForGenerate,
  WELLEN_SCOPE_VHDL_IF_GEN => ScopeType.vhdlIfGenerate,
  WELLEN_SCOPE_VHDL_GEN => ScopeType.vhdlGenerate,
  WELLEN_SCOPE_VHDL_PKG => ScopeType.vhdlPackage,
  WELLEN_SCOPE_GHW_GENERIC => ScopeType.ghwGeneric,
  WELLEN_SCOPE_VHDL_ARRAY => ScopeType.vhdlArray,
  _ => ScopeType.module,
};

VarType _toVarType(int v) => switch (v) {
  WELLEN_VAR_EVENT => VarType.event,
  WELLEN_VAR_INTEGER => VarType.integer,
  WELLEN_VAR_PARAMETER => VarType.parameter,
  WELLEN_VAR_REAL => VarType.real,
  WELLEN_VAR_REG => VarType.reg,
  WELLEN_VAR_SUPPLY0 => VarType.supply0,
  WELLEN_VAR_SUPPLY1 => VarType.supply1,
  WELLEN_VAR_TIME => VarType.time,
  WELLEN_VAR_TRI => VarType.tri,
  WELLEN_VAR_TRIAND => VarType.triAnd,
  WELLEN_VAR_TRIOR => VarType.triOr,
  WELLEN_VAR_TRIREG => VarType.triReg,
  WELLEN_VAR_TRI0 => VarType.tri0,
  WELLEN_VAR_TRI1 => VarType.tri1,
  WELLEN_VAR_WAND => VarType.wAnd,
  WELLEN_VAR_WIRE => VarType.wire,
  WELLEN_VAR_WOR => VarType.wOr,
  WELLEN_VAR_STRING => VarType.string,
  WELLEN_VAR_PORT => VarType.port,
  WELLEN_VAR_SPARSE_ARRAY => VarType.sparseArray,
  WELLEN_VAR_REAL_TIME => VarType.realTime,
  WELLEN_VAR_BIT => VarType.bit,
  WELLEN_VAR_LOGIC => VarType.logic,
  WELLEN_VAR_INT => VarType.svInt,
  WELLEN_VAR_SHORT_INT => VarType.svShortInt,
  WELLEN_VAR_LONG_INT => VarType.svLongInt,
  WELLEN_VAR_BYTE => VarType.svByte,
  WELLEN_VAR_ENUM => VarType.svEnum,
  WELLEN_VAR_SHORT_REAL => VarType.svShortReal,
  WELLEN_VAR_BOOLEAN => VarType.boolean,
  WELLEN_VAR_BIT_VECTOR => VarType.bitVector,
  WELLEN_VAR_STD_LOGIC => VarType.stdLogic,
  WELLEN_VAR_STD_LOGIC_VEC => VarType.stdLogicVector,
  WELLEN_VAR_STD_ULOGIC => VarType.stdULogic,
  WELLEN_VAR_STD_ULOGIC_VEC => VarType.stdULogicVector,
  WELLEN_VAR_REAL_PARAMETER => VarType.realParameter,
  WELLEN_VAR_EVENT_PARAMETER => VarType.eventParameter,
  _ => VarType.wire,
};

VarDirection _toVarDirection(int v) => switch (v) {
  WELLEN_DIR_UNKNOWN => VarDirection.unknown,
  WELLEN_DIR_IMPLICIT => VarDirection.implicit,
  WELLEN_DIR_INPUT => VarDirection.input,
  WELLEN_DIR_OUTPUT => VarDirection.output,
  WELLEN_DIR_INOUT => VarDirection.inout,
  WELLEN_DIR_BUFFER => VarDirection.buffer,
  WELLEN_DIR_LINKAGE => VarDirection.linkage,
  _ => VarDirection.unknown,
};

TimescaleUnit _expToTimescaleUnit(int exp) => switch (exp) {
  -15 => TimescaleUnit.femtoSeconds,
  -12 => TimescaleUnit.picoSeconds,
  -9 => TimescaleUnit.nanoSeconds,
  -6 => TimescaleUnit.microSeconds,
  -3 => TimescaleUnit.milliSeconds,
  0 => TimescaleUnit.seconds,
  _ => TimescaleUnit.unknown,
};
