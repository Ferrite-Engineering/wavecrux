# WaveCrux for coding agents

WaveCrux reads simulation waveforms (VCD, FST, GHW and the other formats the
app opens) and answers questions about them from the command line or over the
Model Context Protocol. This file is for an agent, and for the person who
configures one: when to call WaveCrux, how to read what it returns, and how to
cite it so a person can check the answer.

## Starting the server

```
wavecrux mcp --root <project directory>
```

The server speaks MCP over stdin and stdout. Every path a tool receives must be
inside `--root` (the working directory when omitted); a path outside it, a
symbolic link that leads outside it, or a network path is refused and never
opened. The server writes nothing and opens no listening socket. It exits 0
when stdin closes; if reading stdin fails, it answers the requests already
read, writes the error on stderr and exits 3.

Its only network traffic is a usage count: for each tool call, the tool's
name, its outcome and how long it took, never an argument, a path or a name
from your design. The count is sent only when usage sharing is on in the
WaveCrux desktop app on that machine (**Send anonymous usage statistics**
under Settings > Privacy), and never when the `CI` environment variable is
set.

Each tool is also a command, with the same inputs as flags and the same output
with `--json`:

```
wavecrux info dump.vcd --json
wavecrux search dump.vcd fifo --json
wavecrux values dump.vcd --signal top.u_fifo.count --at 1500ns --json
wavecrux transitions dump.vcd --signal top.u_fifo.full --from 0 --to 20us --json
wavecrux unknowns dump.vcd --at 10us --scope top.u_fifo --json
```

A tool's text is byte for byte what the command writes, so a script and an
agent read the same document.

## When to call it

- **A waveform exists and re-running the simulation is slow or impossible.**
  Read the dump instead of adding prints and simulating again.
- **The question is about what a signal did in time:** when it changed, what
  it held at an instant, what it held at each clock edge, whether it was ever
  `x` or `z`.
- **The source cannot answer it,** because the behavior depends on
  stimulus, timing or a model you cannot read.

Start with `info` (the timescale, the time range and the top of the
hierarchy), then `search` to find the full path of each signal you need.
Signal names in the other tools are full hierarchical paths, as `search`
returns them. An array element keeps the name the dump gives it, index
included: Icarus' escaped word is `top.\mem[0]`, and a Verilator element
under its array's scope is `top.cam_dphy_dat.cam_dphy_dat[0]`.

## The five tools

| Tool | Returns | Limits |
|---|---|---|
| `info` | Format, timescale, first and last tick, signal and scope counts, the scopes level by level, roots first | 50 scopes; `truncated` is `true` when `scope_count` is larger than the list |
| `search` | Signals whose name matches a substring, or a glob with `glob: true`: full path, width, type, direction | `limit`: default 50, at most 500 |
| `values` | The value of each signal at one time (`at`), or at each rising edge of `clock` in `[from, to)` | 32 signals; `limit` clock edges: default 200, at most 5000 |
| `transitions` | Every recorded change of each signal in `[from, to)`, and its value at `from` | 32 signals; `limit` changes per signal: default 200, at most 10000 |
| `unknowns` | Every signal with an `x` or `z` in any bit at one time (`at`), grouped by scope, each with its value and `since`, the tick it took that value; only under `scope` when given | `limit` signals: default 500, at most 5000 |

Use `transitions` rather than sampling with `values` when you need to know
what happened between two times: it returns every change, including a pulse
shorter than any sampling step.

Use `unknowns` at a time after reset to find what is still unknown: a flop
with no reset on a feedback loop stays `x` for ever in a 4-state simulator.
A signal is listed when any bit is `x` or `z` (so a bus that is partly known
is listed), when it is VHDL's `U` or `W`, and when nothing was recorded for it
by then (`value` `"x"`, `since` null). A real or string variable is listed
only in that last case, and an event never. A signal with several names (an
alias, such as a port and the net wired to it) is listed under each name, in
its own scope, with the same value and `since`; `total` counts names. One call
reads at most 50,000 signals, and a second name of a signal already read does
not count against that. `unknowns` names the signals
and cites them; it does not trace an `x` back to what drove it, which needs
the netlist (NetCrux).

## The running app over WCP

A script already driving an open WaveCrux window over WCP (Settings, Remote
Control) can ask the same question of the file in the active tab with
`wavecrux.getTransitionsInWindow`: `signal_paths` (at most 32), `start` and
`end` in whole ticks, and an optional `limit` (default 200, at most 10000).
Each signal's entry is the `transitions` entry without its `location`. One
reply carries at most 20000 changes; with many signals the `limit` it applied
is lower, and each signal cut short gives `next_from`. From a terminal:
`wavecrux-ctl transitions top.irq --from 0 --to 100`.

`load` opens a waveform in the active tab, or a `.wavecrux` session in a new
tab with its signals, colors and decoders, as File > Open File… does. A file it
refuses is an error reply, and the tab keeps what it showed. A waveform loaded
over the tab's file keeps the tab's Stage: each widget pin is bound again to
the signal at the same hierarchical path in the new file, never by its old
reference. A pin whose path the new file lacks is left unbound, and
`wavecrux.getState` lists it under `unresolved_bindings`, each entry with the
widget (`owner`), the pin (`slot`) and the `path`; the list is empty when
nothing is missing. `load`'s own reply is unchanged.

Commands act on the active tab. `wavecrux.getState` lists every tab under
`tabs`, each with its `tab_id`, `pane_id`, `file` and whether it is `active`;
pass a `tab_id` to `wavecrux.setActiveTab` to make it the active one. A
viewport command sent straight after (`set_viewport_range`,
`set_viewport_to`, `zoom_to_fit`) waits up to two seconds for that tab to open
its file and draw it; "No waveform file loaded" then means the tab has no
file, its file did not open, or it took longer. Item ids describe the rows on
screen: after a session is opened over another, ask `get_item_list` again,
since an id of the earlier session's rows is no longer found (error code 6).

A script can decode a bus and read the result as data, in the active tab:

| Command | Takes | Returns |
|---|---|---|
| `wavecrux.listDecoders` | nothing | `available`: each decoder id with its signal bindings, parameters and tier, the decoders it reads (`inputs`: each with its `stream`, or `transactions_of` for a stacked decoder) and the streams it produces (`outputs`); `instances`: the decoders in the tab, a reader with its `inputs` (input name to the `instance` and `output` it reads, or null) and `input_status` (`ok`, `unbound`, `unavailable`, `withheld`, `failed`, `cycle`, `incompatible`, `too_large`: a bound signal of a remote waveform too large to load whole, `load_failed`: a bound signal could not be loaded; with either the decoder does not run), naming the input in `input_status_input` |
| `wavecrux.addDecoder` | `decoder`; `bindings` (binding name to signal path), `parameters`, `prefix`, `auto_bind` (default true), and for a decoder that reads another decoder's output `inputs` (input name to an instance id, or to `{"instance", "output"}`) or `input` (the instance id, for a decoder with one input), each optional | `added`, the `instance` id, one row per binding with the `signal` it bound and `how` (`given` or `auto`, with the auto-bind `confidence` and `reason`), the required bindings left `missing`, the `parameters` applied; for a reader, one row per input (`input`, `instance`, `output`, `how`) and the required inputs left `missing_inputs` |
| `wavecrux.configureDecoder` | `instance`; `bindings`, `parameters`, `inputs` (`null` unbinds an optional input), `input`, `auto_bind` (default false) | `applied` and the same rows; bindings, inputs and parameters not given are kept |
| `wavecrux.removeDecoder` | `instance` | `removed` |
| `wavecrux.getTransactions` | `instance`, `start`, `end` in whole ticks; `limit` (default 200, at most 10000) | The transactions that start in `[start, end)`: `start`, `end`, `label`, `is_error`, `error_message` and `fields`, the columns of the transaction table's export; `total`, `truncated`, `next_from` and `same_tick_split` as for transitions |

Unbound signal bindings are bound by name, as the Inspector's Auto-bind
signals and Apply all do; read the
rows to see what it chose before you trust a decode. A decoder whose required
bindings are not all bound is not added (`added` false, with `missing`). A
decoder that reads another decoder's output (a TLP decoder reading a Data Link
Layer row, SPI Flash reading one SPI row) reads exactly the instance named:
an add binds a required input itself only when one active output fits, and is
refused while a required input stays unbound (`missing_inputs`). Name the
instance when two rows could feed it, one for each direction of a link. An
unknown instance is error code 6; an output the input cannot read, an input
the decoder does not have, a loop, or `input` on a decoder with several inputs
is code 3. A reader whose input stopped with an error shows no transactions
and `input_status` `failed`, never part of the input. A
decoder needs the tier the app needs for it: below it, the command is refused
with error code 7 (`arguments` `["licence.tier_required"]` in the spec
envelope), and a decoder a session put back below its tier is listed with
`withheld` true. From a terminal: `wavecrux-ctl decoder-add uart --bind
tx=tb.tx --param baud_rate=115200`, then `wavecrux-ctl transactions decoder_0
--from 0 --to 100000`; a reader takes `--input name=instance[:output]`, or a
bare `--input decoder_0` for its one input.

A decoder row is not a WCP item: `get_item_list` lists signal rows and
markers only. A command that acts on one row names it either by `id` (an item
id) or by `instance` (a decoder instance id, as above), never both: that is
`set_item_color`, `wavecrux.renameItem` and `wavecrux.setItemHeight`.
`{"instance": "decoder_0", "color": "#ff8800"}` colors a decoder row, with the
same hex forms and color names a signal row
takes, and the color `inherit` takes the row's own color back. A decoder row
with no color of its own is drawn in the color of the signal row bound to its
`data` input; with no input named `data`, the first bound input whose name ends
in `data` (`tdata`, `tlp_data`); failing that, its only bound input when it has
just one (a UART on `tx` or on `rx`); otherwise its palette color. It follows
that signal row's color as it changes. An unknown `instance` is error code 6;
`id` and `instance` together, or neither, is error code 3. From a terminal:
`wavecrux-ctl color --decoder decoder_0 orange`, or
`wavecrux-ctl color top.tx orange` for a signal row.

A script can arrange the signal list, export an image and save the session,
as the app's own controls and menus do:

| Command | Takes | Returns |
|---|---|---|
| `wavecrux.moveItems` | `ids` (item ids) and `index` | `ids`: every signal row's item id, top to bottom. The rows move together, in the order given, to `index` among the top-level rows left once they are taken out (signal rows, group headers, separators and comments; 0 is the top) |
| `wavecrux.renameItem` | `id`; `name`, or null for the signal's own name | `id` and the `name` shown |
| `wavecrux.setItemHeight` | `id`; `height` in pixels, from 16 to 200 | `id` and `height` |
| `wavecrux.exportImage` | `path` ending in `.png` or `.svg`; `format`, `width`, `range` (`start` and `end` in ticks), `annotations` (default true), `overwrite` (default false), each optional | `path`, `format`, `width` and `height` of the image written |
| `wavecrux.saveSession` | `path` ending in `.wavecrux`; `overwrite` (default false) | `path` |

A row inside a group is renamed and resized, but not moved: the signal list
moves top-level rows only. A decoder row keeps its place below the signal
rows, its decoder's name and its height, so these commands refuse one (error
code 3). A height outside 16 to 200 is refused, never clamped.

`wavecrux.exportImage` writes what File > Export Waveform… writes, from the same code.
A PNG is the view on screen, at the dialog's 2x unless `width` asks for
another size (at most 3 times the view); with a `range` the view moves to it
first, as `set_viewport_range` moves it, and stays there. The capture waits
for the viewer's next frame, so it shows what the commands before it changed;
a viewer that draws no frame within two seconds (a minimised window) is error
code 4. An SVG draws the
tab's signal rows over the `range`, or over the view, 1200 units wide unless
`width` says otherwise (320 to 16384). Any tier can export, as in the app; an
educational licence adds its mark, as in the app. The app must be showing its
viewer (error code 4 otherwise). `wavecrux.saveSession` writes the file File >
Save Session As… writes, byte for byte, with the waveform's path relative to
the session's folder when the waveform is inside it; the tab's session file is
that file from then on.

A path is absolute, in a folder that exists (error code 6 otherwise), and ends
in the kind's extension. An existing file is replaced only with `overwrite`
true (error code 4 otherwise); a folder, or a link to anything but a file of
the same kind, is never written (error code 3). From a terminal:
`wavecrux-ctl move top.rx --to 0`, `wavecrux-ctl rename top.tx "serial out"`,
`wavecrux-ctl height top.rx 48`, `wavecrux-ctl export-image view.png --from 0
--to 5000`, `wavecrux-ctl save-session view.wavecrux`; `wavecrux-ctl` makes a
relative path absolute against its own working directory.

## advise (Pro)

The Pro binary, `wavecrux_pro`, serves the same five tools and a sixth,
`advise`, started the same way (`wavecrux_pro mcp --root <dir>`). Its
description starts with "Pro." and it is listed whatever the license.

| Tool | Returns | Limits |
|---|---|---|
| `advise` | The Debug Advisor's rule-based findings at one time (`at`): X propagation, clock-domain crossing, stuck-at and setup/hold proximity, most confident first, each with a `confidence`, a `message` in English and a `location` with its link. Given a `signal` that is X at `at`, also an `xTrace`: same-scope signals that went X at or before it | `limit`: default 50, at most 200 |

**A finding is a heuristic, not a verdict.** Each one says what a rule
noticed and how confident it is; the X trace lists signals that went X at
about the same time in the same scope, which is not proof that one caused
another. Check a finding in the waveform (its link) before you report it as
a fact, and say that it came from a heuristic when you do.

`advise` reads a license on every call: `--license-file` given to `mcp`,
then the `WAVECRUX_LICENSE_FILE` environment variable, then the
organization's `.crux-policy.json`. Without a license that admits Pro it
answers `licence_error` (exit code 77) with a `licence.tier_required`
diagnostic whose `fix` names those three places, and nothing is read.

## Times

Every time in a document is a whole number of **ticks** of the file's
timescale (`info` gives it, for example `1ns` with `seconds_per_tick`
`1e-9`). An input time is either a tick count (`1500`) or a time with a unit
(`1500ns`, `1.5us`, `2ms`), converted with the file's timescale. A time that
falls between two ticks, or a unit on a file with no timescale, is refused
rather than rounded.

Windows are half-open: `from` is included, `to` is not, so a change at
exactly `to` is not in the answer.

A value at a tick is the value recorded at that tick, after every change at
it. At a clock edge, a register clocked by that edge already shows its new
value; for the value it sampled, ask for the tick before.

## Reading a document

Every answer is one JSON object with eight members, always present, in this
order:

| Member | Meaning |
|---|---|
| `schema_version` | `1` |
| `tool` | `{"name": "wavecrux", "version": ...}` |
| `command` | The command or tool that ran |
| `outcome` | `completed` when there is an answer; otherwise `usage_error`, `input_error`, `engine_error` or, for `advise`, `licence_error` |
| `engines` | `[{"name": "wellen", ...}]` once the file was handed to the reader |
| `design` | Always `null` for WaveCrux |
| `body` | The answer, or `null` when there is none |
| `diagnostics` | Errors that say why there is no answer, and warnings that qualify one |

**The `outcome` is the authority.** Read `body` only when `outcome` is
`completed`. On anything else, read the `error` diagnostics: their `message`
says what went wrong and `fix`, when present, what to do. The tool result's
`isError` is true exactly when there is no answer.

| Outcome | Exit code | Typical cause |
|---|---|---|
| `completed` | 0 | An answer; check the warnings |
| `usage_error` | 64 | A bad or missing input, a path outside the root, a time between ticks |
| `input_error` | 65 | No such file, a file the reader refused, no signal by any name given, no scope by the `scope` given |
| `engine_error` | 3 | The reader hung or failed |
| `licence_error` | 77 | `advise` without a license that admits Pro |

**Warnings qualify an answer.** A signal name that is not in the file is a
`signal.not_found` warning, and the other signals are still answered. Do not
treat a missing signal as a value. A path more than one signal holds (a dump
that declares each bit of a register on its own, `q [3]` and `q [1]`, names
both `q`) is the same warning, saying the path is ambiguous and naming each
signal's declared index and signal reference; ask again with the one you
mean by its path and declared index, such as `tb.dut.q[3]`, or by its signal
reference. Every answer names such a signal the same way, `tb.dut.q[3]`, in
its body and its `wavecrux://` link. One signal declared twice under the same
path (a scope opened twice) is one signal, and its path is answered.

**Truncated lists say so.** Each list that can grow carries `returned`,
`truncated` and a way on: `transitions` gives `next_from` per signal and
`values` gives `next_from` for clock edges. Ask again with `from` set to
`next_from` to continue. `unknowns` gives `total` and `truncated`: when it is
cut short, ask again with a narrower `scope` or a higher `limit`. One call
reads at most 50,000 signals; an `unknowns.scan_budget` warning means it
stopped there, `total` counts only the signals it read, and a narrower
`scope` reads the rest. A `transitions.same_tick_split` warning means several
changes share the last tick returned and the limit fell among them; ask again
with a higher `limit` to see them all.

The schemas of every body are in this repository under `spec/mcp/schemas/`,
with a golden document for every outcome each tool can produce under
`spec/mcp/goldens/`.

## Citing

Every signal in `values`, `transitions` and `unknowns` carries a `location`:

```json
{
  "file": "/work/sim/dump.vcd",
  "signal": "top.u_fifo.full",
  "time": {"at": 1500, "unit": "tick"},
  "link": "wavecrux://open?file=%2Fwork%2Fsim%2Fdump.vcd&signal=top.u_fifo.full&t=1500"
}
```

**Cite every finding with its `link`.** It opens WaveCrux at that file, adds
the signal and puts the cursor on that tick, zoomed in around it, so the
person reviewing your answer can check it in one click. Copy links from the
answer; do not build
them. One link is given per signal, at the start of the window; to point at a
change inside the same answer, you may replace the number after `t=` with any
tick that answer contains, and nothing else.

`info` returns a place (`file` and `time`, no signal and no link). A warning
about a missing signal carries a place too.

Report what the document says. A value is the waveform's, as recorded by the
simulator; WaveCrux adds no interpretation of its own.
