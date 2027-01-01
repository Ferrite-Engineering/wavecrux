// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

//! Windowed, batched reads of an FST file through wellen's public stream API,
//! for the remote backend's server (`serve --stdio`).
//!
//! The viewer path (`wellen_open`) reads the file's global time table at open,
//! copies it again per load and indexes it with a `u32`; none of that scales
//! to a dump of many gigabytes. A stream handle (`wellen_open_stream`) keeps
//! wellen's own FST hierarchy (so local and remote hierarchies come from the
//! same code) and reads data with `stream_changes` over a time window, one
//! pass for a whole batch of signals, with absolute times.
//!
//! Two things wellen's stream path does not do for us, done here:
//!
//! * **Derived signals keep the window.** A vector wellen concatenates from
//!   bit-by-bit declarations is a derived signal; passing one to
//!   `stream_changes` makes wellen read the whole file (its augmented filter
//!   has no window). The read never passes a derived ref: it streams the
//!   derived signal's inputs as plain signals inside the window and rebuilds
//!   the derived value per time step with the transform's `on_change`, seeded
//!   with each input's value before the window.
//! * **Every callback is clipped to `[start, end]`.** A change after `end` is
//!   dropped; changes before `start` are not reported as changes, and the
//!   last of them is the signal's value before the window. When the window's
//!   first section carries no change of a signal before `start` (an FST frame
//!   is read only in some cases), the read looks back, one earlier window at
//!   a time, doubling, until it finds one or reaches the file's start.

use std::collections::HashMap;
use std::ffi::CStr;
use std::fs::File;
use std::io::BufReader;
use std::os::raw::{c_char, c_int};
use std::panic;

use wellen::stream::{Filter, StreamError, StreamingWaveform};
use wellen::{
    BitVecRef, Hierarchy, LoadOptions, SignalEncoding, SignalRef, SignalValue, SignalValueRef,
};

use crate::{
    Body, FORMAT_FST, WellenHandle, detect_format, set_last_open_error, value_text_len,
    write_value_text,
};

/// A stream handle's reader and the results of its last read.
pub(crate) struct StreamBody {
    wave: StreamingWaveform<BufReader<File>>,
    /// The file's first and last time, from the FST header.
    pub(crate) start_time: u64,
    pub(crate) end_time: u64,
    results: Vec<RefResult>,
    stats: ReadStats,
    /// When set, derived refs go to `stream_changes` as they are: the mutant
    /// the derived-signal tests prove themselves against. Tests only.
    #[cfg(test)]
    pass_derived_refs: bool,
    /// When set, the main pass keeps no value before the window, as when the
    /// window's first section has neither a frame nor an earlier change of a
    /// signal (no writer the tests can drive produces that section). Tests
    /// only.
    #[cfg(test)]
    forget_before_in_main_pass: bool,
}

impl StreamBody {
    pub(crate) fn hierarchy(&self) -> &Hierarchy {
        self.wave.hierarchy()
    }
}

/// What the last read's main pass received from wellen, before clipping: the
/// evidence that a read visited only the window's sections.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct ReadStats {
    /// Callbacks wellen made in the main pass.
    pub raw_callbacks: u64,
    /// Of those, callbacks for a time after the window's end. Zero when the
    /// pass was windowed: fst-reader stops at the window's end.
    pub raw_after_end: u64,
    /// The earliest time wellen reported in the main pass (`u64::MAX` when it
    /// reported none): the start of the window's first section, or the
    /// file's start when the pass read the whole file.
    pub raw_min_time: u64,
    /// Look-back passes run for values before the window.
    pub lookback_passes: u64,
}

impl Default for ReadStats {
    fn default() -> Self {
        ReadStats {
            raw_callbacks: 0,
            raw_after_end: 0,
            raw_min_time: u64::MAX,
            lookback_passes: 0,
        }
    }
}

/// Value changes as times, start offsets and value text back to back.
#[derive(Default, Debug, Clone)]
struct Changes {
    times: Vec<u64>,
    offsets: Vec<u32>,
    values: Vec<u8>,
}

impl Changes {
    fn len(&self) -> usize {
        self.times.len()
    }

    fn text(&self, i: usize) -> &[u8] {
        let start = self.offsets[i] as usize;
        let end = self
            .offsets
            .get(i + 1)
            .map(|&o| o as usize)
            .unwrap_or(self.values.len());
        &self.values[start..end]
    }

    fn push_text(&mut self, time: u64, text: &[u8]) {
        self.times.push(time);
        self.offsets.push(self.values.len() as u32);
        self.values.extend_from_slice(text);
    }

    fn push_value(&mut self, time: u64, value: &SignalValueRef<'_>) {
        self.times.push(time);
        self.offsets.push(self.values.len() as u32);
        let at = self.values.len();
        self.values.resize(at + value_text_len(value), 0);
        let n = write_value_text(value, &mut self.values[at..]);
        self.values.truncate(at + n);
    }

    fn clear(&mut self) {
        *self = Changes::default();
    }
}

/// One signal's part of a read: its value before the window and its changes
/// inside it, with the count kept even past the cap.
#[derive(Default, Debug, Clone)]
struct RefResult {
    before: Option<Vec<u8>>,
    changes: Changes,
    total: u64,
    over_cap: bool,
}

impl RefResult {
    fn keep(&mut self, cap: u64, push: impl FnOnce(&mut Changes)) {
        self.total += 1;
        if self.total > cap {
            if !self.over_cap {
                self.over_cap = true;
                self.changes.clear();
            }
        } else {
            push(&mut self.changes);
        }
    }
}

fn value_text(value: &SignalValueRef<'_>) -> Vec<u8> {
    let mut out = vec![0u8; value_text_len(value)];
    let n = write_value_text(value, &mut out);
    out.truncate(n);
    out
}

/// One `stream_changes` pass over `[filter_start, filter_end]` for `signals`.
/// A change before `clip_start` replaces its signal's `before`; a change in
/// `[clip_start, filter_end]` is counted and, under the cap, kept; a change
/// after `filter_end` is dropped.
#[allow(clippy::too_many_arguments)]
fn pass(
    wave: &mut StreamingWaveform<BufReader<File>>,
    signals: &[SignalRef],
    filter_start: u64,
    filter_end: u64,
    clip_start: u64,
    cap: u64,
    tracks: &mut HashMap<SignalRef, RefResult>,
    stats: &mut ReadStats,
) -> Result<(), String> {
    let filter = Filter::new(filter_start, filter_end, signals);
    let result = wave.stream_changes(filter, |time, signal, value| {
        stats.raw_callbacks += 1;
        stats.raw_min_time = stats.raw_min_time.min(time);
        if time > filter_end {
            stats.raw_after_end += 1;
            return Ok::<(), std::convert::Infallible>(());
        }
        let Some(track) = tracks.get_mut(&signal) else {
            return Ok(());
        };
        if time < clip_start {
            track.before = Some(value_text(&value));
        } else {
            track.keep(cap, |c| c.push_value(time, &value));
        }
        Ok(())
    });
    match result {
        Ok(()) => Ok(()),
        Err(StreamError::Wellen(e)) => Err(format!("{e}")),
        Err(StreamError::Callback(never)) => match never {},
    }
}

/// Reads `refs` over `[start, end]` into the body's results, one per ref in
/// request order (see the module documentation).
pub(crate) fn read(
    body: &mut StreamBody,
    refs: &[SignalRef],
    start: u64,
    end: u64,
    cap: u64,
) -> Result<(), String> {
    body.results.clear();
    body.stats = ReadStats::default();
    if start > end {
        return Err("the window starts after it ends".to_string());
    }
    let hier = body.wave.hierarchy();
    // The signals the pass streams: every requested plain signal and every
    // input of a requested derived one. A derived ref itself never reaches
    // `stream_changes` (see the module documentation).
    let mut streamed: Vec<SignalRef> = Vec::new();
    for &r in refs {
        if hier.get_signal_tpe(r).is_none() {
            return Err(format!("no signal {}", r.index()));
        }
        match hier.get_derived_signal(r) {
            #[cfg(test)]
            Some(_) if body.pass_derived_refs => streamed.push(r),
            Some(transform) => streamed.extend(transform.inputs().iter().copied()),
            None => streamed.push(r),
        }
    }
    streamed.sort();
    streamed.dedup();

    let mut tracks: HashMap<SignalRef, RefResult> = streamed
        .iter()
        .map(|&s| (s, RefResult::default()))
        .collect();
    let mut stats = ReadStats::default();
    pass(
        &mut body.wave,
        &streamed,
        start,
        end,
        start,
        cap,
        &mut tracks,
        &mut stats,
    )?;

    // Look back for the value before the window of every signal the pass left
    // without one, one earlier window at a time, doubling.
    #[cfg(test)]
    if body.forget_before_in_main_pass {
        tracks.values_mut().for_each(|t| t.before = None);
    }
    // Not when the main pass already began at the file's start (it reported a
    // change at the first time, which only the first section holds): a
    // signal it left without a value has none before the window.
    if start > body.start_time && stats.raw_min_time > body.start_time {
        let mut width = (end - start).saturating_add(1);
        loop {
            let missing: Vec<SignalRef> = streamed
                .iter()
                .copied()
                .filter(|s| tracks[s].before.is_none())
                .collect();
            if missing.is_empty() {
                break;
            }
            let lb_start = start.saturating_sub(width).max(body.start_time);
            let mut found: HashMap<SignalRef, RefResult> =
                missing.iter().map(|&s| (s, RefResult::default())).collect();
            let mut scratch = ReadStats::default();
            pass(
                &mut body.wave,
                &missing,
                lb_start,
                start - 1,
                start,
                0,
                &mut found,
                &mut scratch,
            )?;
            stats.lookback_passes += 1;
            for (s, t) in found {
                if t.before.is_some() {
                    tracks.get_mut(&s).expect("tracked").before = t.before;
                }
            }
            if lb_start == body.start_time {
                break;
            }
            width = width.saturating_mul(2);
        }
    }

    let hier = body.wave.hierarchy();
    for (s, track) in tracks.iter_mut() {
        if hier.get_signal_tpe(*s) != Some(SignalEncoding::BitVector(0)) {
            drop_repeats(track);
        }
    }
    let mut results = Vec::with_capacity(refs.len());
    for &r in refs {
        let result = match hier.get_derived_signal(r) {
            #[cfg(test)]
            Some(_) if body.pass_derived_refs => tracks[&r].clone(),
            Some(transform) => {
                let inputs = transform.inputs().to_vec();
                rebuild_derived(&inputs, &tracks, cap, |values| {
                    let v = transform.on_change(values);
                    value_text(&SignalValueRef::from(&v))
                })
            }
            None => tracks[&r].clone(),
        };
        results.push(result);
    }
    body.results = results;
    body.stats = stats;
    Ok(())
}

/// Drops every change whose value equals the one before it (the value before
/// the window counts), as wellen's viewer path stores a signal: an FST may
/// record a value that did not change (a section frame, a writer that does
/// not compare), and the viewer path keeps one change per distinct value. Not
/// for events, whose every occurrence is a change. Under the cap `total`
/// becomes the count kept; past it, it stays the count read.
fn drop_repeats(track: &mut RefResult) {
    let c = &track.changes;
    let mut out = Changes::default();
    let mut prev: Option<&[u8]> = track.before.as_deref();
    for i in 0..c.len() {
        let text = c.text(i);
        if prev != Some(text) {
            out.push_text(c.times[i], text);
        }
        prev = Some(text);
    }
    if !track.over_cap {
        track.total = out.len() as u64;
    }
    track.changes = out;
}

/// A derived signal over the window, rebuilt from its inputs' tracks with
/// `rebuild` (the transform's `on_change`, as text): its value before the
/// window from the inputs' values before it, then one change per time step at
/// which any input changes, as wellen's stream dispatcher emits it.
fn rebuild_derived(
    inputs: &[SignalRef],
    tracks: &HashMap<SignalRef, RefResult>,
    cap: u64,
    rebuild: impl Fn(&[Option<BitVecRef<'_>>]) -> Vec<u8>,
) -> RefResult {
    let parse = |text: &[u8]| -> Option<SignalValue> {
        std::str::from_utf8(text).ok()?.parse::<SignalValue>().ok()
    };
    let compute = |current: &[Option<SignalValue>]| -> Option<Vec<u8>> {
        if current.iter().all(Option::is_none) {
            return None;
        }
        let values: Vec<Option<BitVecRef<'_>>> = current
            .iter()
            .map(|v| match v.as_ref().map(SignalValueRef::from) {
                Some(SignalValueRef::BitVec(b)) => Some(b),
                _ => None,
            })
            .collect();
        Some(rebuild(&values))
    };
    let mut current: Vec<Option<SignalValue>> = inputs
        .iter()
        .map(|s| tracks[s].before.as_deref().and_then(parse))
        .collect();
    let mut out = RefResult {
        before: compute(&current),
        ..RefResult::default()
    };
    if inputs.iter().any(|s| tracks[s].over_cap) {
        // An input past the cap: the derived signal changes at least as often.
        out.total = inputs.iter().map(|s| tracks[s].total).max().unwrap_or(0);
        out.over_cap = true;
        return out;
    }
    // Every input change in time order; at each time step apply them all,
    // then emit the derived value once.
    let mut events: Vec<(u64, usize, usize)> = Vec::new();
    for (k, s) in inputs.iter().enumerate() {
        let c = &tracks[s].changes;
        events.extend((0..c.len()).map(|i| (c.times[i], k, i)));
    }
    events.sort_unstable();
    let mut e = 0;
    while e < events.len() {
        let time = events[e].0;
        while e < events.len() && events[e].0 == time {
            let (_, k, i) = events[e];
            current[k] = parse(tracks[&inputs[k]].changes.text(i));
            e += 1;
        }
        if let Some(text) = compute(&current) {
            out.keep(cap, |c| c.push_text(time, &text));
        }
    }
    drop_repeats(&mut out);
    out
}

fn open_stream_body(path: &str) -> Result<StreamBody, String> {
    let header = {
        let file = File::open(path).map_err(|e| format!("{e}"))?;
        fst_reader::FstReader::open(BufReader::new(file))
            .map_err(|e| format!("{e}"))?
            .get_header()
    };
    let wave = wellen::stream::read_from_file(path, &LoadOptions::default())
        .map_err(|e| format!("{e}"))?;
    Ok(StreamBody {
        wave,
        start_time: header.start_time,
        end_time: header.end_time,
        results: Vec::new(),
        stats: ReadStats::default(),
        #[cfg(test)]
        pass_derived_refs: false,
        #[cfg(test)]
        forget_before_in_main_pass: false,
    })
}

fn stream_body(h: &mut WellenHandle) -> Option<&mut StreamBody> {
    match &mut h.body {
        Body::Stream(s) => Some(s),
        Body::Viewer(_) => None,
    }
}

// ── C ABI ─────────────────────────────────────────────────────────────────────

/// Open an FST file for windowed reads (`wellen_stream_read`). The handle
/// answers every hierarchy and metadata call a `wellen_open` handle does
/// (`wellen_time_end` is the header's end time); the loading and query calls
/// fail on it. Returns null for any other format or a read failure, with the
/// reason in `wellen_last_open_error`. Free with `wellen_close`.
#[unsafe(no_mangle)]
pub extern "C" fn wellen_open_stream(path: *const c_char) -> *mut WellenHandle {
    set_last_open_error(String::new());
    let result = panic::catch_unwind(|| {
        let Ok(path) = unsafe { CStr::from_ptr(path) }.to_str() else {
            set_last_open_error("file path is not valid UTF-8".to_string());
            return None;
        };
        if detect_format(path) != FORMAT_FST {
            set_last_open_error("windowed reads need an FST file".to_string());
            return None;
        }
        match open_stream_body(path) {
            Ok(body) => Some(WellenHandle::with_body(
                Body::Stream(Box::new(body)),
                FORMAT_FST,
                0,
            )),
            Err(e) => {
                set_last_open_error(e);
                None
            }
        }
    });
    match result {
        Ok(Some(boxed)) => Box::into_raw(boxed),
        Ok(None) => std::ptr::null_mut(),
        Err(_) => {
            set_last_open_error("internal error while reading the file".to_string());
            std::ptr::null_mut()
        }
    }
}

/// 1 for a handle from `wellen_open_stream`, 0 otherwise.
#[unsafe(no_mangle)]
pub extern "C" fn wellen_is_stream(handle: *const WellenHandle) -> c_int {
    match unsafe { handle.as_ref() } {
        Some(h) => matches!(h.body, Body::Stream(_)) as c_int,
        None => 0,
    }
}

/// The file's start and end time from its header. Returns 0, or -1 for a
/// handle that is not a stream handle.
#[unsafe(no_mangle)]
pub extern "C" fn wellen_stream_time_range(
    handle: *mut WellenHandle,
    out_start: *mut u64,
    out_end: *mut u64,
) -> c_int {
    ffi_guard!(handle, -1, {
        let h = unsafe { &mut *handle };
        let Some(body) = stream_body(h) else {
            return -1;
        };
        if out_start.is_null() || out_end.is_null() {
            return -1;
        }
        unsafe {
            *out_start = body.start_time;
            *out_end = body.end_time;
        }
        0
    })
}

/// Read the `count` signals at `signal_refs` over `[start, end]` (both ends
/// included) in one pass. Each signal's result holds its value before
/// `start` and its changes inside the window, or only their count when it
/// has more than `max_changes`. Results replace the previous read's and are
/// read with `wellen_stream_result_info` and `wellen_stream_result_copy` by
/// the ref's index in the request. Returns 0, or -1 with the reason in
/// `wellen_last_error` (not a stream handle, an unknown ref, `start > end`,
/// a read failure).
#[unsafe(no_mangle)]
pub extern "C" fn wellen_stream_read(
    handle: *mut WellenHandle,
    signal_refs: *const u32,
    count: u64,
    start: u64,
    end: u64,
    max_changes: u64,
) -> c_int {
    ffi_guard!(handle, -1, {
        let h = unsafe { &mut *handle };
        if count > 0 && signal_refs.is_null() {
            h.set_error("signal_refs is null");
            return -1;
        }
        let raw: &[u32] = if count == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(signal_refs, count as usize) }
        };
        let mut refs = Vec::with_capacity(raw.len());
        for &r in raw {
            match SignalRef::from_index(r as usize) {
                Some(s) => refs.push(s),
                None => {
                    h.set_error(&format!("no signal {r}"));
                    return -1;
                }
            }
        }
        let outcome = match stream_body(h) {
            Some(body) => read(body, &refs, start, end, max_changes),
            None => Err("not a stream handle".to_string()),
        };
        match outcome {
            Ok(()) => 0,
            Err(e) => {
                h.set_error(&e);
                -1
            }
        }
    })
}

/// Describe result `index` of the last read: the changes kept (`*out_count`,
/// 0 when over the cap) and their text bytes (`*out_value_bytes`), the
/// changes in the window (`*out_total`, counted past the cap), whether the
/// cap was passed (`*out_over_cap`, 0 or 1) and the byte length of the value
/// before the window (`*out_before_len`, `u64::MAX` when there is none).
/// Returns 0, or -1 for a bad handle, index or pointer.
#[unsafe(no_mangle)]
pub extern "C" fn wellen_stream_result_info(
    handle: *mut WellenHandle,
    index: u64,
    out_count: *mut u64,
    out_value_bytes: *mut u64,
    out_total: *mut u64,
    out_over_cap: *mut c_int,
    out_before_len: *mut u64,
) -> c_int {
    ffi_guard!(handle, -1, {
        let h = unsafe { &mut *handle };
        let Some(body) = stream_body(h) else {
            return -1;
        };
        let Some(r) = body.results.get(index as usize) else {
            return -1;
        };
        if out_count.is_null()
            || out_value_bytes.is_null()
            || out_total.is_null()
            || out_over_cap.is_null()
            || out_before_len.is_null()
        {
            return -1;
        }
        unsafe {
            *out_count = r.changes.len() as u64;
            *out_value_bytes = r.changes.values.len() as u64;
            *out_total = r.total;
            *out_over_cap = r.over_cap as c_int;
            *out_before_len = r
                .before
                .as_ref()
                .map(|b| b.len() as u64)
                .unwrap_or(u64::MAX);
        }
        0
    })
}

/// Copy result `index` of the last read in the compact layout of
/// `wellen_signal_changes_compact` (`out_offsets` holds `count + 1` entries,
/// the last the byte total) and its value before the window into
/// `out_before` (unterminated; ignored when there is none). Size the buffers
/// with `wellen_stream_result_info`. Returns the number of changes written,
/// -1 for a bad handle, index or pointer, -2 when a buffer is too small
/// (nothing written).
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub extern "C" fn wellen_stream_result_copy(
    handle: *mut WellenHandle,
    index: u64,
    out_times: *mut u64,
    out_offsets: *mut u32,
    out_values: *mut u8,
    out_before: *mut u8,
    count_cap: u64,
    value_cap: u64,
    before_cap: u64,
) -> i64 {
    ffi_guard!(handle, -1, {
        let h = unsafe { &mut *handle };
        let Some(body) = stream_body(h) else {
            return -1;
        };
        let Some(r) = body.results.get(index as usize) else {
            return -1;
        };
        let n = r.changes.len();
        let bytes = r.changes.values.len();
        let before_len = r.before.as_ref().map(Vec::len).unwrap_or(0);
        if n as u64 > count_cap || bytes as u64 > value_cap || before_len as u64 > before_cap {
            return -2;
        }
        if out_offsets.is_null()
            || (n > 0 && out_times.is_null())
            || (bytes > 0 && out_values.is_null())
            || (before_len > 0 && out_before.is_null())
        {
            return -1;
        }
        unsafe {
            if n > 0 {
                std::slice::from_raw_parts_mut(out_times, n).copy_from_slice(&r.changes.times);
            }
            let offsets = std::slice::from_raw_parts_mut(out_offsets, n + 1);
            offsets[..n].copy_from_slice(&r.changes.offsets);
            offsets[n] = bytes as u32;
            if bytes > 0 {
                std::slice::from_raw_parts_mut(out_values, bytes)
                    .copy_from_slice(&r.changes.values);
            }
            if let Some(b) = &r.before
                && !b.is_empty()
            {
                std::slice::from_raw_parts_mut(out_before, b.len()).copy_from_slice(b);
            }
        }
        n as i64
    })
}

/// Free the last read's results.
#[unsafe(no_mangle)]
pub extern "C" fn wellen_stream_results_clear(handle: *mut WellenHandle) {
    if let Some(h) = unsafe { handle.as_mut() }
        && let Some(body) = stream_body(h)
    {
        body.results = Vec::new();
    }
}

/// Write the last read's main-pass statistics into `out` (4 entries): raw
/// callbacks, raw callbacks after the window's end, the earliest raw time
/// (`u64::MAX` for none) and the look-back passes. Returns 0, or -1.
#[unsafe(no_mangle)]
pub extern "C" fn wellen_stream_read_stats(handle: *mut WellenHandle, out: *mut u64) -> c_int {
    ffi_guard!(handle, -1, {
        let h = unsafe { &mut *handle };
        let Some(body) = stream_body(h) else {
            return -1;
        };
        if out.is_null() {
            return -1;
        }
        let s = body.stats;
        let o = unsafe { std::slice::from_raw_parts_mut(out, 4) };
        o.copy_from_slice(&[
            s.raw_callbacks,
            s.raw_after_end,
            s.raw_min_time,
            s.lookback_passes,
        ]);
        0
    })
}

#[cfg(test)]
#[path = "stream_read_tests.rs"]
mod tests;
