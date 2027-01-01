// Copyright 2026 Ferrite Engineering LLC
// SPDX-License-Identifier: Apache-2.0

//! Tests of the stream handle. Expected values come from wellen's viewer path
//! (`wellen_open`, load, compact changes) cut to the window, and from the
//! hand-written generator of the synthetic files below.

use super::*;
use crate::{
    wellen_close, wellen_load_signal, wellen_num_scopes, wellen_num_vars, wellen_open,
    wellen_root_scopes, wellen_root_vars, wellen_scope_child_scopes, wellen_scope_child_vars,
    wellen_scope_name, wellen_scope_type, wellen_signal_changes_compact,
    wellen_signal_changes_shape, wellen_time_end, wellen_var_direction, wellen_var_length,
    wellen_var_name, wellen_var_signal_ref, wellen_var_type,
};
use fst_writer::{FstFileType, FstInfo, FstScopeType, FstSignalType, FstVarDirection, FstVarType};
use std::ffi::CString;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

type Change = (u64, String);

#[derive(Debug, PartialEq)]
struct Window {
    before: Option<String>,
    changes: Vec<Change>,
    total: u64,
    over_cap: bool,
}

fn cstr(p: &Path) -> CString {
    CString::new(p.to_str().unwrap()).unwrap()
}

fn open_viewer(p: &Path) -> *mut WellenHandle {
    let h = wellen_open(cstr(p).as_ptr());
    assert!(!h.is_null(), "viewer open {}", p.display());
    h
}

fn open_stream(p: &Path) -> *mut WellenHandle {
    let h = wellen_open_stream(cstr(p).as_ptr());
    assert!(!h.is_null(), "stream open {}", p.display());
    h
}

/// Every change of a signal through the viewer path.
fn viewer_changes(h: *mut WellenHandle, r: u32) -> Vec<Change> {
    assert_eq!(wellen_load_signal(h, r), 0);
    let end = wellen_time_end(h) + 1;
    let (mut count, mut bytes, mut width) = (0u64, 0u64, 0i64);
    assert_eq!(
        wellen_signal_changes_shape(h, r, end, &mut count, &mut bytes, &mut width),
        0
    );
    let mut times = vec![0u64; count as usize];
    let mut offsets = vec![0u32; count as usize + 1];
    let mut values = vec![0u8; bytes as usize];
    let n = wellen_signal_changes_compact(
        h,
        r,
        end,
        times.as_mut_ptr(),
        offsets.as_mut_ptr(),
        values.as_mut_ptr(),
        count,
        bytes,
    );
    assert_eq!(n, count as i64);
    (0..count as usize)
        .map(|i| {
            let t = &values[offsets[i] as usize..offsets[i + 1] as usize];
            (times[i], String::from_utf8(t.to_vec()).unwrap())
        })
        .collect()
}

/// The viewer path's changes cut to `[start, end]`, as a window.
fn cut(all: &[Change], start: u64, end: u64) -> Window {
    let before = all.iter().rev().find(|c| c.0 < start).map(|c| c.1.clone());
    let changes: Vec<Change> = all
        .iter()
        .filter(|c| c.0 >= start && c.0 <= end)
        .cloned()
        .collect();
    let total = changes.len() as u64;
    Window {
        before,
        changes,
        total,
        over_cap: false,
    }
}

fn read(h: *mut WellenHandle, refs: &[u32], start: u64, end: u64, cap: u64) -> Vec<Window> {
    assert_eq!(
        wellen_stream_read(h, refs.as_ptr(), refs.len() as u64, start, end, cap),
        0,
        "stream read: {:?}",
        unsafe { CStr::from_ptr(crate::wellen_last_error(h)) }
    );
    (0..refs.len() as u64)
        .map(|i| {
            let (mut count, mut bytes, mut total, mut before_len) = (0u64, 0u64, 0u64, 0u64);
            let mut over: c_int = 0;
            assert_eq!(
                wellen_stream_result_info(
                    h,
                    i,
                    &mut count,
                    &mut bytes,
                    &mut total,
                    &mut over,
                    &mut before_len
                ),
                0
            );
            let blen = if before_len == u64::MAX {
                0
            } else {
                before_len
            };
            let mut times = vec![0u64; count as usize];
            let mut offsets = vec![0u32; count as usize + 1];
            let mut values = vec![0u8; bytes as usize];
            let mut before = vec![0u8; blen as usize];
            let n = wellen_stream_result_copy(
                h,
                i,
                times.as_mut_ptr(),
                offsets.as_mut_ptr(),
                values.as_mut_ptr(),
                before.as_mut_ptr(),
                count,
                bytes,
                blen,
            );
            assert_eq!(n, count as i64);
            Window {
                before: (before_len != u64::MAX).then(|| String::from_utf8(before).unwrap()),
                changes: (0..count as usize)
                    .map(|k| {
                        let t = &values[offsets[k] as usize..offsets[k + 1] as usize];
                        (times[k], String::from_utf8(t.to_vec()).unwrap())
                    })
                    .collect(),
                total,
                over_cap: over != 0,
            }
        })
        .collect()
}

fn stats(h: *mut WellenHandle) -> ReadStats {
    let mut o = [0u64; 4];
    assert_eq!(wellen_stream_read_stats(h, o.as_mut_ptr()), 0);
    ReadStats {
        raw_callbacks: o[0],
        raw_after_end: o[1],
        raw_min_time: o[2],
        lookback_passes: o[3],
    }
}

fn name(p: *const c_char) -> String {
    if p.is_null() {
        return "<null>".into();
    }
    unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
}

/// The hierarchy as the Dart builder walks it, one line per item.
fn hierarchy_lines(h: *mut WellenHandle) -> Vec<String> {
    let ns = wellen_num_scopes(h);
    let nv = wellen_num_vars(h);
    let mut out = vec![format!("scopes {ns} vars {nv}")];
    let mut vbuf = vec![0u64; nv.max(1) as usize];
    let var_line = |v: u64| {
        format!(
            "var {} t{} d{} w{} s{}",
            name(wellen_var_name(h, v)),
            wellen_var_type(h, v),
            wellen_var_direction(h, v),
            wellen_var_length(h, v),
            wellen_var_signal_ref(h, v)
        )
    };
    let n = wellen_root_vars(h, vbuf.as_mut_ptr(), nv);
    for &v in &vbuf[..n.max(0) as usize] {
        out.push(var_line(v));
    }
    fn walk(
        h: *mut WellenHandle,
        s: u64,
        depth: usize,
        ns: u64,
        nv: u64,
        out: &mut Vec<String>,
        var_line: &dyn Fn(u64) -> String,
    ) {
        out.push(format!(
            "{}scope {} t{}",
            " ".repeat(depth),
            name(wellen_scope_name(h, s)),
            wellen_scope_type(h, s)
        ));
        let mut vbuf = vec![0u64; nv.max(1) as usize];
        let n = wellen_scope_child_vars(h, s, vbuf.as_mut_ptr(), nv);
        for &v in &vbuf[..n.max(0) as usize] {
            out.push(format!("{} {}", " ".repeat(depth), var_line(v)));
        }
        let mut sbuf = vec![0u64; ns.max(1) as usize];
        let n = wellen_scope_child_scopes(h, s, sbuf.as_mut_ptr(), ns);
        for &c in &sbuf[..n.max(0) as usize] {
            walk(h, c, depth + 1, ns, nv, out, var_line);
        }
    }
    let mut sbuf = vec![0u64; ns.max(1) as usize];
    let n = wellen_root_scopes(h, sbuf.as_mut_ptr(), ns);
    for &s in &sbuf[..n.max(0) as usize] {
        walk(h, s, 0, ns, nv, &mut out, &var_line);
    }
    out
}

/// Every signal ref the hierarchy names, once.
fn all_refs(h: *mut WellenHandle) -> Vec<u32> {
    let nv = wellen_num_vars(h);
    let mut refs: Vec<u32> = (0..nv)
        .map(|v| wellen_var_signal_ref(h, v))
        .filter(|&r| r != u32::MAX)
        .collect();
    refs.sort();
    refs.dedup();
    refs
}

fn fixtures_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../test/fixtures")
}

fn fst_fixtures() -> Vec<PathBuf> {
    fn visit(dir: &Path, out: &mut Vec<PathBuf>) {
        for e in std::fs::read_dir(dir).unwrap().flatten() {
            let p = e.path();
            if p.is_dir() {
                visit(&p, out);
            } else if p.extension().is_some_and(|x| x == "fst") {
                out.push(p);
            }
        }
    }
    let mut out = Vec::new();
    visit(&fixtures_dir(), &mut out);
    out.sort();
    assert!(out.len() >= 10, "the FST fixtures are found");
    out
}

#[test]
fn hierarchy_through_the_stream_handle_equals_the_viewer_handles() {
    for p in fst_fixtures() {
        let v = open_viewer(&p);
        let s = open_stream(&p);
        assert_eq!(hierarchy_lines(s), hierarchy_lines(v), "{}", p.display());
        assert_eq!(wellen_time_end(s), wellen_time_end(v), "{}", p.display());
        wellen_close(v);
        wellen_close(s);
    }
}

#[test]
fn windowed_reads_of_fixture_signals_equal_the_viewer_path_cut_to_the_window() {
    let mut lookbacks = 0;
    for p in fst_fixtures() {
        // Two UART captures hold millions of time steps, which takes over a
        // minute in the debug build CI tests; the receive capture from the
        // same simulator covers their encodings.
        let file = p.file_name().unwrap().to_string_lossy();
        if file.contains("sys_loopback") || file.contains("tx_9600bps") {
            continue;
        }
        let v = open_viewer(&p);
        let s = open_stream(&p);
        // The first 64 signals of each file, one batch: enough for every
        // encoding the fixtures hold, and quick in a debug build.
        let mut refs = all_refs(v);
        refs.truncate(64);
        assert_eq!(
            crate::wellen_load_signals(v, refs.as_ptr(), refs.len() as u64),
            0
        );
        let end = wellen_time_end(v);
        let expected: Vec<Vec<Change>> = refs.iter().map(|&r| viewer_changes(v, r)).collect();
        let windows = [
            (0, end),
            (end / 3, 2 * end / 3),
            (end / 2, end / 2),
            (end.saturating_sub(1), end + 10),
        ];
        for (start, stop) in windows {
            let got = read(s, &refs, start, stop, u64::MAX);
            lookbacks += stats(s).lookback_passes;
            for (k, &r) in refs.iter().enumerate() {
                assert_eq!(
                    got[k],
                    cut(&expected[k], start, stop),
                    "{} ref {r} window [{start}, {stop}]",
                    p.display()
                );
            }
        }
        wellen_close(v);
        wellen_close(s);
    }
    println!("look-back passes across the fixtures: {lookbacks}");
}

// ── a multi-section synthetic file, written by hand ───────────────────────────

const STEP: u64 = 10;
const LAST: u64 = 990;
/// `flush` after these times: sections [0, 240], [250, 490], [500, 740],
/// [750, 990].
const FLUSH_AFTER: [u64; 3] = [240, 490, 740];

fn clk_at(t: u64) -> String {
    ((t / STEP) % 2).to_string()
}

fn cnt_at(t: u64) -> String {
    format!("{:08b}", (t / 40) % 256)
}

fn data_at(t: u64) -> u64 {
    (t / 30) % 16
}

/// The generator's definition: clk toggles every step; cnt counts every 40;
/// slow rises at 100 and falls at 800, so a window in the third section
/// finds no change of it in that section before the window; data is a 4-bit
/// value declared bit by bit (`data [0]` .. `data [3]`), which wellen
/// concatenates into one derived signal, updated every 30.
fn expected(signal: &str) -> Vec<Change> {
    let times = (0..=LAST).step_by(STEP as usize);
    match signal {
        "clk" => times.map(|t| (t, clk_at(t))).collect(),
        "cnt" => times
            .filter(|t| t % 40 == 0)
            .map(|t| (t, cnt_at(t)))
            .collect(),
        "slow" => vec![(0, "0".into()), (100, "1".into()), (800, "0".into())],
        "data" => {
            let mut out: Vec<Change> = Vec::new();
            for t in times.filter(|t| t % 30 == 0) {
                out.push((t, format!("{:04b}", data_at(t))));
            }
            out
        }
        _ => unreachable!(),
    }
}

fn sectioned() -> &'static Path {
    static PATH: OnceLock<PathBuf> = OnceLock::new();
    PATH.get_or_init(|| {
        let path =
            std::env::temp_dir().join(format!("wellen_ffi_stream_{}.fst", std::process::id()));
        let info = FstInfo {
            start_time: 0,
            timescale_exponent: -9,
            version: "wellen_ffi stream test".to_string(),
            date: "2026-12-31".to_string(),
            file_type: FstFileType::Verilog,
        };
        let mut hdr = fst_writer::open_fst(&path, &info).unwrap();
        hdr.scope("top", "", FstScopeType::Module).unwrap();
        let mut var = |name: &str, width: u32| {
            hdr.var(
                name,
                FstSignalType::bit_vec(width),
                FstVarType::Wire,
                FstVarDirection::Implicit,
                None,
            )
            .unwrap()
        };
        let clk = var("clk", 1);
        let cnt = var("cnt", 8);
        let slow = var("slow", 1);
        let bits: Vec<_> = (0..4).map(|i| var(&format!("data [{i}]"), 1)).collect();
        hdr.up_scope().unwrap();
        let mut body = hdr.finish().unwrap();
        let mut prev_data: Option<u64> = None;
        for t in (0..=LAST).step_by(STEP as usize) {
            body.time_change(t).unwrap();
            body.signal_change(clk, clk_at(t).as_bytes()).unwrap();
            if t % 40 == 0 {
                body.signal_change(cnt, cnt_at(t).as_bytes()).unwrap();
            }
            match t {
                0 => body.signal_change(slow, b"0").unwrap(),
                100 => body.signal_change(slow, b"1").unwrap(),
                800 => body.signal_change(slow, b"0").unwrap(),
                _ => {}
            }
            if t % 30 == 0 {
                let d = data_at(t);
                for (i, &b) in bits.iter().enumerate() {
                    let bit = (d >> i) & 1;
                    if prev_data.is_none_or(|p| (p >> i) & 1 != bit) {
                        body.signal_change(b, bit.to_string().as_bytes()).unwrap();
                    }
                }
                prev_data = Some(d);
            }
            if FLUSH_AFTER.contains(&t) {
                body.flush().unwrap();
            }
        }
        body.finish().unwrap();
        path
    })
}

/// Signal refs of the synthetic file by variable name.
fn refs_by_name(h: *mut WellenHandle) -> HashMap<String, u32> {
    (0..wellen_num_vars(h))
        .map(|v| (name(wellen_var_name(h, v)), wellen_var_signal_ref(h, v)))
        .collect()
}

#[test]
fn the_synthetic_file_reads_as_its_generator_wrote_it() {
    let v = open_viewer(sectioned());
    let s = open_stream(sectioned());
    let names = refs_by_name(s);
    assert!(
        names.contains_key("data"),
        "wellen merges the bits into one variable: {names:?}"
    );
    let data = names["data"];
    let hier = match unsafe { &(*s).body } {
        Body::Stream(b) => b.hierarchy(),
        Body::Viewer(_) => unreachable!(),
    };
    assert!(
        hier.is_derived_signal(SignalRef::from_index(data as usize).unwrap()),
        "data is a derived signal"
    );
    for sig in ["clk", "cnt", "slow", "data"] {
        assert_eq!(viewer_changes(v, names[sig]), expected(sig), "viewer {sig}");
        let got = read(s, &[names[sig]], 0, LAST, u64::MAX);
        assert_eq!(got[0], cut(&expected(sig), 0, LAST), "stream {sig}");
    }
    wellen_close(v);
    wellen_close(s);
}

#[test]
fn windows_at_section_edges_equal_the_generator_cut_to_the_window() {
    let s = open_stream(sectioned());
    let names = refs_by_name(s);
    let sigs = ["clk", "cnt", "slow", "data"];
    let refs: Vec<u32> = sigs.iter().map(|n| names[*n]).collect();
    let windows = [
        (240, 250),
        (245, 255),
        (250, 490),
        (241, 249),
        (495, 505),
        (600, 610),
        (740, 750),
        (0, 0),
        (990, 990),
        (991, 2000),
        (123, 877),
    ];
    for (start, end) in windows {
        let got = read(s, &refs, start, end, u64::MAX);
        for (k, sig) in sigs.iter().enumerate() {
            assert_eq!(
                got[k],
                cut(&expected(sig), start, end),
                "{sig} [{start}, {end}]"
            );
        }
        assert_eq!(stats(s).raw_after_end, 0, "[{start}, {end}] stays windowed");
    }
    wellen_close(s);
}

#[test]
fn the_value_before_a_window_is_found_when_its_section_holds_no_change() {
    let s = open_stream(sectioned());
    let names = refs_by_name(s);
    // slow last changed at 100, in the first section; the window is in the
    // third, whose data has no change of slow before 600 (this writer starts
    // every section with a frame, so the value comes from it; the fixture
    // test below covers files whose sections need the look-back).
    let got = read(s, &[names["slow"]], 600, 610, u64::MAX);
    assert_eq!(got[0].before.as_deref(), Some("1"));
    assert!(got[0].changes.is_empty());
    wellen_close(s);
}

#[test]
fn the_look_back_recovers_values_a_section_without_a_frame_would_lose() {
    // The main pass keeps no value before the window here (see
    // `forget_before_in_main_pass`), so every value before it must come from
    // the look-back. Without the look-back this test fails.
    let s = open_stream(sectioned());
    if let Body::Stream(b) = unsafe { &mut (*s).body } {
        b.forget_before_in_main_pass = true;
    }
    let names = refs_by_name(s);
    let sigs = ["clk", "cnt", "slow", "data"];
    let refs: Vec<u32> = sigs.iter().map(|n| names[*n]).collect();
    // Windows past the first section: a pass that starts in the first
    // section has read everything before the window already.
    for (start, end) in [(600, 610), (995, 995), (300, 310), (741, 760)] {
        let got = read(s, &refs, start, end, u64::MAX);
        for (k, sig) in sigs.iter().enumerate() {
            assert_eq!(
                got[k],
                cut(&expected(sig), start, end),
                "{sig} [{start}, {end}]"
            );
        }
        assert!(stats(s).lookback_passes >= 1);
    }
    wellen_close(s);
}

#[test]
fn a_derived_signal_keeps_the_window_alone_and_batched_with_plain_signals() {
    let s = open_stream(sectioned());
    let names = refs_by_name(s);
    let (start, end) = (600, 610);
    for refs in [
        vec![names["data"]],
        vec![names["clk"], names["data"], names["cnt"]],
    ] {
        let got = read(s, &refs, start, end, u64::MAX);
        let k = refs.iter().position(|&r| r == names["data"]).unwrap();
        assert_eq!(got[k], cut(&expected("data"), start, end));
        assert!(got[k].changes.iter().all(|c| c.0 >= start && c.0 <= end));
        let st = stats(s);
        assert_eq!(st.raw_after_end, 0, "nothing after the window was read");
        // The third section spans [490, 740] (this writer starts a section at
        // the previous one's end time).
        assert!(
            st.raw_min_time >= 490,
            "the read began at the window's section, not the file's start: {st:?}"
        );
    }
    wellen_close(s);
}

#[test]
fn the_mutant_that_passes_derived_refs_to_wellen_fails_the_window_checks() {
    // Rule 8's mutation proof, kept as a test: with derived refs passed
    // straight to `stream_changes`, wellen reads the whole file, and the
    // section evidence the test above asserts is violated.
    let s = open_stream(sectioned());
    let names = refs_by_name(s);
    if let Body::Stream(b) = unsafe { &mut (*s).body } {
        b.pass_derived_refs = true;
    }
    let _ = read(s, &[names["data"]], 600, 610, u64::MAX);
    let st = stats(s);
    assert!(
        st.raw_after_end > 0 || st.raw_min_time < 490,
        "the mutant is caught: {st:?}"
    );
    wellen_close(s);
}

#[test]
fn the_cap_keeps_the_count_and_drops_the_changes() {
    let s = open_stream(sectioned());
    let names = refs_by_name(s);
    let got = read(s, &[names["clk"], names["data"]], 0, LAST, 5);
    assert_eq!(got[0].total, (LAST / STEP) + 1);
    assert!(got[0].over_cap);
    assert!(got[0].changes.is_empty());
    assert!(got[1].over_cap);
    assert!(got[1].total >= 5);
    let under = read(s, &[names["slow"]], 0, LAST, 5);
    assert!(!under[0].over_cap);
    assert_eq!(under[0].changes.len(), 3);
    wellen_close(s);
}

#[test]
fn bad_requests_fail_with_a_reason() {
    let s = open_stream(sectioned());
    let names = refs_by_name(s);
    let r = [names["clk"]];
    assert_eq!(
        wellen_stream_read(s, r.as_ptr(), 1, 10, 5, 100),
        -1,
        "start > end"
    );
    let bad = [999_999u32];
    assert_eq!(wellen_stream_read(s, bad.as_ptr(), 1, 0, 10, 100), -1);
    let v = open_viewer(sectioned());
    assert_eq!(
        wellen_stream_read(v, r.as_ptr(), 1, 0, 10, 100),
        -1,
        "viewer handle"
    );
    assert_eq!(wellen_is_stream(v), 0);
    assert_eq!(wellen_is_stream(s), 1);
    let (mut a, mut b) = (0u64, 0u64);
    assert_eq!(wellen_stream_time_range(s, &mut a, &mut b), 0);
    assert_eq!((a, b), (0, LAST));
    assert_eq!(
        wellen_load_signal(s, names["clk"]),
        -1,
        "a stream handle loads nothing"
    );
    wellen_close(v);
    wellen_close(s);
    let not_fst = std::env::temp_dir().join("wellen_ffi_stream_not_fst.vcd");
    std::fs::write(&not_fst, "$timescale 1ns $end\n$enddefinitions $end\n").unwrap();
    assert!(wellen_open_stream(cstr(&not_fst).as_ptr()).is_null());
    let _ = std::fs::remove_file(not_fst);
}
