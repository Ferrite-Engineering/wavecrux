# WaveCrux remote backend protocol, version 1.1

The protocol between a waveform viewer and a backend that holds the dump: the
viewer asks for the hierarchy, tiles of what a pixel column shows, exact data
over a window, values and edges, pattern searches; the backend reads the file
where it lives and answers. The dump's bytes never cross the link. This document is normative;
the reference implementation is `lib/services/remote_backend/` (Apache-2.0).

Two transports carry it: a child process's stdio (`wavecrux serve --stdio`,
locally or behind `ssh -T`), and the VS Code webview's message channel with
the extension host relaying to the same process. The wire format is ours and
versioned; it does not depend on the parser library's internal types.

## 1. Conventions

- All integers in binary layouts are little-endian. A *varint* is an unsigned
  LEB128 integer of at most 10 bytes. Times are absolute ticks of the file's
  timescale, unsigned 64-bit.
- A *signal ref* is the opaque string the hierarchy gives each variable.
- *Must*, *must not* and *may* are requirements.

## 2. Framing

### 2.1 Preamble

On stdio the server's first 8 bytes on stdout are
`57 43 58 42 00 01 0D 0A` (`WCXB`, NUL, the protocol major `01`, CR LF). A
client that reads anything else first must not parse it as frames: it keeps up
to 4 KiB of it and reports that the remote shell printed text before the
server started, quoting it (login scripts that print are the usual cause). A
preamble whose sixth byte differs is a different protocol major: the client
reports both majors.

### 2.2 Frames

After the preamble each direction is a sequence of frames:

```
u32 N            length of the rest of the frame
u32 H            length of the header
H bytes          the header, UTF-8 JSON, an object
N - 4 - H bytes  the body (binary, possibly empty)
```

`N` must not exceed 16 MiB (16,777,216). Either end that receives an
oversized or malformed frame closes the connection. A server never sends one:
a reply whose content would not fit is split into parts where its operation
allows (`range`, `search`), marks a ref over the cap (`signal`, `window`, §5),
or fails with `too_large`. The server writes only
frames to stdout; its log goes to stderr, which a client may show but must
not parse.

On a message channel (the VS Code transport) each message carries one frame;
the relay adds and strips the `u32 N` prefix and enforces the size limit.

### 2.3 Compression

A body larger than 1 KiB may be compressed with raw deflate (RFC 1951, no
zlib or gzip wrapper) when both ends agreed on it in `hello`; its header then
carries `"z": "deflate"`. An end that advertised only `none` receives
uncompressed bodies.

### 2.4 The VS Code message channel

The webview and the extension host exchange host-bridge messages
(`lib/services/host_bridge/host_bridge_messages.dart`), all versioned by the
bridge's `protocol` field:

- `{"type": "crux.backend", "protocol": 1, "frame": <bytes>}` carries one
  frame, without its `u32 N`, in either direction.
- `{"type": "crux.backend", "protocol": 1, "close": true}` from the webview
  asks the host to stop the backend.
- `{"type": "crux.backend", "protocol": 1, "ended": true, "detail": "<text>"}`
  from the host says the backend stopped, printed text before its preamble,
  or sent an oversized frame. The webview treats the connection as closed and
  shows `detail`. After the end the host answers every further frame from
  the webview with the same message, so a client that started listening
  after the first one still learns why.

The host consumes the preamble itself. A webview build that speaks this
channel advertises it by setting the page global `cruxWaveCruxCapabilities`
to `{"remoteBackend": <major>}` at startup. The host tells the webview to open
a file through the backend with a host-bridge CXP frame,
`{"type": "crux.cxp", "protocol": 1, "envelope": {...}}`, whose envelope has
the kind `crux.open_waveform_backend` and the payload
`{"path": "<the file's path where the backend runs>", "display_name": "<text>"}`;
the webview answers it with CXP's `request_open_artifact_ack`, as it does the
byte path's open. The host sends it only when the advertised major matches
its own and its backend process has printed the preamble; otherwise it sends
the file's bytes.

The host starts one backend per editor tab, so request ids stay the
webview's own. It answers two requests itself, with the error shape of §3,
and never forwards them: `list` (`unsupported`; an editor tab has no file
browser) and an `open` of any path other than the file the tab holds
(`bad_request`).

## 3. Requests and replies

A request header is `{"id": <int>, "op": "<name>", ...fields}`. Ids are chosen
by the client, unique per connection; requests may be pipelined and replies
may arrive in any order.

A reply header is `{"id": <int>, "ok": true, ...fields}` or
`{"id": <int>, "ok": false, "error": {"code": "<code>", "message": "<text>"}}`.
`message` is English text from the engine; a client localizes by `code`:

| Code | Meaning |
|---|---|
| `bad_request` | A missing or malformed field |
| `open_failed` | The file could not be opened or parsed (the message says why) |
| `not_found` | No such open file |
| `too_large` | More changes than the request allows (`error.changes` holds the count), or a reply too large for one frame (§2.2; no `changes`) |
| `cancelled` | The client cancelled the request |
| `unsupported` | An operation the server does not serve, or another protocol major |
| `internal` | Anything else |

A reply may come in parts: each part carries `"part": <n>` and `"more":
true` until the last, which carries `"more": false`.

### 3.1 Request order

A server reads each open file one read at a time, and when a read finishes it
starts the most urgent one waiting, in arrival order within a class:

1. small: `values_at`, `transition`;
2. `range`;
3. bulk: `signal`, `window`, `search`.

A request read in chunks queues its next chunk as the previous one finishes,
before the server picks again, so it keeps its place in its class: a cursor
value waits at most for the read in progress, never behind a queue of loads.
Requests that read nothing (`status`, `ping`, `cancel`, `list`) are answered
at once.

## 4. Versions and capabilities

`hello` is the first request. The client sends `{"protocol": 1, "minor": 1,
"product": "...", "caps": [...], "z": ["deflate", "none"]}`; the server
answers `{"protocol": 1, "minor": 1, "product": "...", "caps": [...], "z":
"<chosen>", "budget": <bytes>}`. A different major fails with `unsupported`
naming both. Within a major, fields are additive and a client must not send an
operation the server did not list in `caps`; an unknown operation gets
`unsupported`. An end must ignore header fields it does not know.

Minor 1 adds `search` (listed in `caps`) and `range`'s `magnitude`. A server
of minor 0 ignores `magnitude` and would answer tiles without each column's
min and max, so a client sends `magnitude` only to a server whose `minor` is
at least 1, and otherwise reads an analog lane whole.

## 5. Operations

| Op | Request fields | Reply |
|---|---|---|
| `hello` | see §4 | see §4 |
| `open` | `path` (the server's path; `~` is its home) | `file` (id), `format`, `timescale` (`{factor, unit}` or null), `start`, `end`, `date`, `version`, `scopes`, `vars`, `size`, `mtime` |
| `close` | `file` | empty |
| `hierarchy` | `file` | body: §6.1 |
| `range` | `file`, `refs`, `level`, `tiles`; `magnitude` (1.1, optional) | parts, each a packed list (§6.4) of tile entries |
| `signal` | `file`, `refs`, `max_changes` | `refs` count; body: a packed list of §6.2 bodies, one per ref |
| `window` | `file`, `refs`, `start`, `end`, `max_changes` | as `signal`, over `[start, end]` |
| `values_at` | `file`, `refs`, `time` | `values`: one string or null per ref |
| `transition` | `file`, `ref`, `time`, `dir` (`next` or `prev`) | `found`; with it `time` and `value` |
| `search` (1.1) | `file`, `refs`, `expr`, `start`, `end`, `dir` (`next` or `prev`, default `next`), `limit` | parts, each a §6.5 body; the last carries `complete` |
| `list` | `dir` | `entries`: `{name, dir, size, mtime}` (directories and waveform files) |
| `status` | | `resident`, `budget`, `files` |
| `cancel` | `target` (the id to cancel) | empty; the target answers `cancelled` |
| `ping` | | `pong` |

Notes:

- `hierarchy` answers the whole tree in 1.0. A later minor may accept a scope
  root or a page here; a client sends such a field only to a server whose
  `caps` lists it.
- `signal` and `window` return exact data. Past `max_changes` a ref's body
  carries only the count and the over-cap flag: an analysis then says so
  rather than running on part of a signal. A ref within `max_changes` whose
  body alone does not fit one frame (after compression) is answered the same
  way with the over-frame flag as well (§6.2). When every ref's body fits a
  frame alone but not all of them together, the request fails with
  `too_large` and no `changes`; the client asks again for fewer refs at once.
- `range` and `search` start a new part before a part's body would pass the
  frame. A single tile or match too large for one frame fails the request
  with `too_large`.
- `transition` finds the first change strictly after `time` or the last one
  strictly before it.
- `list` is for a desktop client's file browser; the VS Code relay refuses it.
- The server may answer small requests (`values_at`, `transition`, `status`,
  `ping`) while a long one runs (§3.1).
- `range`'s `magnitude`, when present, is a list parallel to `refs`: null for
  a digital lane, or the reading an analog lane plots, `{"kind": "real"}` (the
  value as a decimal number) or `{"kind": "format", "bits": <width>,
  "format": "<display format>", "q": {"m", "n", "signed"}}` (a bus read as a
  number by a built-in display format, `q` for the fixed-point format only).
  Each column of that lane also keeps its smallest and largest value by the
  reading (§6.3). Anything else fails with `bad_request`.
- `search` finds the regions of `[start, end)` where `expr` holds, as one pass
  of the reference pattern search over the whole range does: adjacent true
  intervals are one match, a region true at `start` opens there and one still
  true at `end` closes there, and each match carries the value of each of
  `refs` at its start. `refs` are exactly the signals `expr` names, each once.
  `limit` is the most matches the search returns; `complete` is false only
  when the limit stopped the scan before `end` (or before `start` for
  `prev`, which returns the matches in reverse time order).

## 6. Bodies

### 6.1 Hierarchy

```
varint 1                 body version
varint S                 strings
S × (varint len, bytes)  UTF-8
varint C                 scopes, depth-first, a parent before its children
C × varint parent+1, name, type, path     (0 = a root; strings by index)
varint V                 variables, in their scope's order
V × varint scope, name, var type, direction, width+1 (0 = none), ref, scope path,
           has range (0 or 1); when 1: msb, lsb (zigzag)
```

Scope types, variable types and directions travel as strings (their names), so
a later build that adds a value still reads an older body. The range is the
declared `[msb:lsb]`; either index may be negative, so each travels as
`2v` for `v >= 0` and `-2v - 1` below it. The root list and
every child list keep the order the engine reports.

### 6.2 Changes

```
varint flags             bit 0: a value before the span follows; bit 1: over the cap;
                         bit 2 (with bit 1): within the cap, too large for one frame
[varint len, bytes]      the value in effect just before the span
varint total             changes in the span, counted past the cap
varint n                 changes carried (0 when over the cap)
n × varint               time deltas (the first from 0)
n × varint               value lengths
bytes                    the values back to back
```

Values are the engine's text: one character per bit for vectors (`0 1 x z`
and the nine-value letters), decimal text for reals, the text of strings. A
value equal to the one before it is not a change.

### 6.3 Tiles

A level `k` lays columns of `2^k` ticks from tick 0; a tile is 1024 columns,
so tile `i` covers ticks `[i × 1024 × 2^k, (i + 1) × 1024 × 2^k)`. Its picks are
what one pass of the column decimation keeps in each of its columns: the
first and last change, the first differing value when those two match, the
first change carrying `x`, and for an analog lane (`magnitude`) the first
change with the smallest and the first with the largest value by its reading
(values with no number, such as `x`, skipped). A column is *complete* when it
kept every change it holds.

```
varint index
varint len, §6.2 body    the picks, with the value before the tile's first tick
128 bytes                the complete bitmap, one bit per column, bit 0 of byte 0 first
```

A server reading a wide span in chunks must put every chunk edge on a column
edge of the requested level, so each column's picks equal a single pass's.

A client reducing tile columns to pixel columns takes the min and max of an
analog lane's picks per pixel column; where a pixel edge cuts a tile column
that did not keep every change, both pixel columns it separates also take that
tile column's min and max, so a curve never swings narrower than the local
reduction.

### 6.4 Packed lists

A reply carrying one body per item concatenates them, each preceded by its
length as a varint. A `range` entry is `varint ref index` followed by a §6.3
tile.

### 6.5 Search

`expr` is a JSON tree: a condition `{"ref": "<signal ref>", "op": "<op>",
"value": "<literal>"}` with `op` one of `eq`, `ne`, `gt`, `lt`, `ge`, `le`,
`any` (some bit of the value set) and `all` (every bit of the value set), and
the literal as a viewer takes it (`0x1F`, `0b1010`, `42`); or `{"and": [a,
b]}`, `{"or": [a, b]}`, `{"not": e}`. A tree deeper than 64 fails with
`bad_request`.

A part's body holds its matches:

```
varint n                 matches in this part
n × (varint time, varint length,
     R × (varint len, bytes))   the value of each of refs at the match's start
```

`R` is the number of `refs`, in request order. A part holds at most 4096
matches, and fewer when that many would not fit one frame.

A server may search in chunks (in search order), each over the exact data of
its span with the values at its start; it must then join a match that ends at
a chunk's end with one that starts at the next chunk's start, keeping the
earlier start and its values, so the matches equal a single pass's.

## 7. The server

- Read-only: it writes no file and creates no temporary file.
- It exits on end of input, on a framing error, and on SIGTERM or SIGHUP; on
  stdio it lives exactly as long as the connection.
- It sends no telemetry and checks no licence.
- It may hold signals read over their whole range in memory between requests,
  within its budget.

## 8. Security

Nothing listens on a port. Over SSH, authentication and host keys are the SSH
client's; a client passes file paths only inside `open` and `list` frames,
never on a command line, so no path is ever shell input.
