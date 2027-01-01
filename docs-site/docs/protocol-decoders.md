# Protocol decoders

A protocol decoder turns raw signal transitions into structured transactions (bytes, frames, packets, and bus cycles) overlaid on the waveform and listed in a sortable table. WaveCrux ships decoders for the buses you actually trace, binds them to your signals automatically, and flags protocol violations where they happen. This page covers how decoders work and the full catalog across Open Core, Pro, and Enterprise.

!!! info "What the tier badges cover"

    The Pro and Enterprise decoders need a matching license key; the decoder picker shows a tier badge on each one. The unbadged Open Core decoders are free. See [Tiers & licensing](licensing.md) for details.

## How decoders work { #how-decoders-work }

Add a decoder from the toolbar or **Tools → Add Protocol Decoder**, or press ++cmd+shift+d++ / ++ctrl+shift+d++, to open the **Add Protocol Decoder** picker. The picker lists every available decoder with the signals it requires and accepts, and shows a tier badge on the Pro and Enterprise entries.

When you choose a decoder, WaveCrux **auto-binds** it to your waveform, working from the strongest evidence to the weakest: a group of signals that share a scope and a name prefix and cover the decoder's roles (`m_axi_awvalid`, `m_axi_awready`, …); then any signal whose leaf name matches a role; then well-known aliases (`aclk` for `clk`, `sdo` for `mosi`) and any names the decoder itself declares for a signal (a PCIe PIPE decoder can accept `rx_active` for `rxvalid`, or any name ending in `_data_k` for `datak`); then a close fuzzy match on the name. A clock that none of these found binds to a one-bit signal named like a clock, one that starts or ends with `clk` or `clock` (`clk_80p0`, `clk_100mhz`, `sys_clk`, `core_clock`): the one in the same scope as the bound bus wins, and the others are listed as alternatives. Any binding it proposes can be overridden, so a decoder still works when your signal names don't follow a common convention.

A clocked decoder reads every signal as it was just before the rising clock edge, which is what a synchronous design captures. A registered output that changes at the edge's own timestamp is read as the value in effect before the edge, not the value the edge launched. Before WaveCrux 1.2 the decoders read the value after the edge, which placed decoded transactions one clock early, lost a beat accepted on the first edge, and read one extra cycle at the end of the trace.

Each decoder exposes its own configurable parameters (for example baud rate, clock polarity and phase, address width, or word size) so you can match the decoder to the exact configuration of the bus you captured.

Decoded transactions render two ways. A **transaction lane** draws the decoded fields directly on the waveform, aligned to the signals they came from. A sortable **transaction table** docks at the bottom of the window, toggle it with ++cmd+shift+t++ / ++ctrl+shift+t++, with a decoder filter, a search box, and **Export CSV**. A transaction the decoder flags as an error shows its reason on a second line when the pointer rests on it in the lane, in a tooltip when it rests on the row's label in the table, and in the **Error reason** column of the CSV. Click any transaction in the table to jump the cursor to its time, or move to it with the arrow keys and press ++enter++: the full key set is in [Keyboard & mouse reference → In the transaction table](keyboard-mouse.md#transaction-table-keys).

In the transaction lane, a label that does not fit its block is cut short with an ellipsis, or replaced by the decoder's short form where it has one (for example `UFC-NP` for `UpdateFC-NP VC0 …`). Rest the mouse on a transaction to read its full label beside the pointer. Transactions that overlap in time, such as AXI bursts still in flight or a decoder notice that spans a packet, are drawn in an upper and a lower sub-row instead of on top of each other, and clicking either one selects it.

Protocol violations and errors are flagged visually where they occur (for example a CRC error, a UART framing error, a USB `NAK`, or an AXI `SLVERR` response) so a bad transaction stands out instead of hiding in the decode.

1. **Open the decoder picker.**

    Press ++cmd+shift+d++ / ++ctrl+shift+d++ and choose the protocol you captured.

2. **Check the auto-bindings.**

    Choosing a decoder opens its configuration dialog. Review the proposed signals in the **Signal Bindings** section and override anything it got wrong; **Auto-bind signals** runs the guess again.

    From WaveCrux 1.2 there is no configuration dialog: the new decoder opens in the **Inspector**, a tab in the right dock, with the same **Signal Bindings** and **Parameters** sections and the keyboard focus on the first of them. On a phone the Inspector opens as a sheet over the waveform.

    From 1.1, a signal the waveform declares under several names (an alias, such as the copies Verilator traces for `assign TxData = src_data;`) is listed under every one of those names, and auto-bind can match any of them. They are one signal, so whichever name you pick decodes the same data.

    From WaveCrux 2.1, each signal in **Signal Bindings** is a field. Click it (or focus it and press ++enter++) to open a list of the signals the binding accepts, and type to filter: the list keeps the signals whose full hierarchical path contains what you typed, ignoring case, so `rx_d`, `u_pcie.rx` and `RX_DATA` all find `tb.u_pcie.rx_data0`. Use ++arrow-up++ and ++arrow-down++ to move, ++enter++ to pick and ++escape++ to keep the old signal. A binding that has a width lists only the signals of that width. The current signal comes first, and an optional binding starts with a **None** row that leaves it unbound.

3. **Set the parameters.**

    In the same dialog, the **Parameters** section matches the decoder to the hardware (set baud rate, clock polarity and phase, address width, or word size) then choose **Add Decoder**. To change the bindings or parameters later, right-click the decoder's lane (long-press on touch) and choose **Configure…**; **Remove Decoder** takes it off.

    From WaveCrux 1.2, **Configure…** (on the lane, in the decoder list, or in the transaction table's decoder menu) opens the decoder in the Inspector. A change takes effect when you choose **Update Decoder**, and **Revert** puts back the values in use. While a change is unapplied, the Inspector stays on that decoder and says so if you select something else. ++esc++ returns the focus to the waveform and keeps the change for later.

4. **Read the transactions.**

    Open the transaction table with ++cmd+shift+t++ / ++ctrl+shift+t++ and click a row to jump the cursor there. Protocol violations are flagged inline.

For a worked example from raw wires to a readable table, follow the cookbook recipe [Decode a bus from raw signals](cookbook-decode-a-bus.md).

### Decoders that read another decoder { #stacked-decoders }

Some decoders read another decoder's output instead of signals: SPI Flash reads the transactions of an SPI decoder, and from WaveCrux 2.1 a plugin decoder can read the records another plugin produces (a TLP decoder reading a PCIe Data Link Layer decoder). The picker lists them under **Stacked Decoders** once a decoder they can read is in the tab, with a badge naming what they read (**Stacks on SPI**, **Reads pcie.tlp**).

From WaveCrux 2.1, each such decoder reads exactly one decoder row, chosen in the Inspector's **Inputs** section, above **Signal Bindings**. With one row that fits it is chosen for you; with two (the TX and RX directions of a link, or two SPI buses) choose the row for each reader, and add a second reader for the other row. **Add Decoder** is refused until every required input has a row. An optional input can be left at **None**.

A reader shows nothing, and its row says why, when its input has no row chosen, its input's decoder stopped with an error, needs a license this seat does not have, is not available in this build, no longer produces a matching stream, or when its inputs form a loop. It never shows a decode of part of its input. Removing a row empties every reader of it at once.

Before WaveCrux 2.1, a stacked decoder read every row of its parent's type merged together, so two SPI buses gave two SPI Flash rows that both showed both buses. A session saved by an earlier version opens with each stacked decoder reading the one row of its parent's type; where there are several, the row says **No input decoder chosen** until you pick one.

!!! tip

    Let auto-binding run first, then check the bindings it was unsure about. A fuzzy name match is the most common reason a decode looks wrong: point the decoder at the right signal in **Signal Bindings**.

### Decoder row colors { #decoder-row-colors }

From WaveCrux 2.1, a decoder row has a color like a signal row. Until you give it one, it takes the color of the signal row bound to the decoder's data input, so a decoder on an orange TX line is orange and one on a blue RX line is blue, and it changes when you recolor that signal. The data input is the one named `data`; failing that, the first bound input whose name ends in `data` (`tdata`, `tlp_data`, `hwdata`); failing that, the only bound input when there is just one (a UART bound only to `tx`, or only to `rx`). A decoder with none of these, such as an SPI decoder on its clock and data lines, keeps its own palette color, as every decoder row did before 2.1.

To choose a color, right-click the decoder row in the signal list (long-press on touch) and choose **Change Color…**: the same picker a signal row uses, titled **Decoder Color**. **Reset Color**, in the same menu once the row has a color of its own, takes it back so the row follows its data signal again. The row, its transaction lane and its blocks all draw the same color, and the session saves it (the decoder entry's `color`). A script sets it over WCP with `set_item_color` (see [Automation & collaboration](automation-and-collaboration.md#wcp-base-commands)).

## Open Core decoders { #open-core-decoders }

These decoders are part of the free Open Core viewer (no badge, no license) on every platform, including the browser. They cover the embedded serial buses and the common SoC interconnect fabrics.

| Decoder | What it decodes |
|---|---|
| <span id="spi"></span>SPI | Serial Peripheral Interface with configurable clock polarity (CPOL) and phase (CPHA), bit order, word size and chip-select polarity. |
| <span id="spi_flash"></span>SPI Flash | JEDEC SPI NOR flash commands, stacked on an SPI decoder, with vendor presets. |
| <span id="i2c"></span>I²C | 7-bit or 10-bit addressing, ACK/NACK, and repeated start. |
| <span id="uart"></span>UART | Configurable bit timing (baud rate, clocks per bit, or auto-detect), data bits (5–9), parity, stop bits and bit order; TX, RX or both. See [UART bit timing](#uart-timing). |
| <span id="axi4_lite"></span>AXI4-Lite | Single-beat reads and writes across the five channels. From 1.1, several writes and reads can be outstanding at once and each response completes the oldest one, as the protocol allows; a write or read still waiting for its response at the end of the trace is listed with the response `no response`. |
| <span id="apb"></span>APB | AMBA APB3 / APB4 read and write cycles. |
| <span id="ahb_lite"></span>AHB-Lite | Two-phase pipelined transfers with every HBURST variant (single, incrementing and wrapping bursts). |
| <span id="wishbone"></span>Wishbone | Wishbone B3 (classic, with registered-feedback bursts) and B4 (pipelined) reads and writes. |
| <span id="riscv"></span>RISC-V Instruction Trace | Disassembles an instruction-fetch trace (RV32I / RV64I, with the M, A, F, D and C extensions selectable in its configuration) into mnemonics and operands, read as text with the cursor synchronized. Its tables are TOML files in the `instruction-decoder` format that Surfer also reads, and you can add your own: see [ISA encoding tables](authoring-custom-decoders.md#isa-tables). |

## Pseudo-instructions <span class="tier tier-pro">Pro</span> { #pseudo-instructions }

An encoding table can tell you that `0x00b50513` is `addi a0, a1, 0`. It cannot tell you that every assembler, every debugger and every engineer calls that `mv a0, a1`, because that is not a property of the encoding. It is a convention layered on top of it, and there is no field in a decoder table that could hold it.

WaveCrux Pro ships a curated pseudo-instruction set for RISC-V, transcribed from Table 25 of the Unprivileged ISA manual. The same fetch trace reads differently:

| Open Core renders | Pro renders |
|---|---|
| `addi a0, a1, 0` | `mv a0, a1` |
| `addi x0, x0, 0` | `nop` |
| `jalr x0, ra, 0` | `ret` |
| `addi a0, x0, 42` | `li a0, 42` |
| `bne a5, x0, -12` | `bnez a5, -12` |
| `sub a0, x0, a1` | `neg a0, a1` |
| `xori a0, a1, -1` | `not a0, a1` |

Nothing about the decode changes and Open Core's rendering is not wrong: it is exactly what the encoding says. What changes is that a scrolling instruction trace reads the way the source was written instead of the way it was assembled.

!!! note "Why this is curated rather than configurable"

    Because precedence is the hard part, not the list. `addi rd, x0, 0` is simultaneously a valid `li`, a valid `mv` and a valid `nop`, and only the specification says which one an assembler prints. Getting that ordering right across a whole instruction set is judgment work, and it is checked here against spec-derived test vectors: instruction words built from the field layouts in the manual rather than from our own decoder's output, so a rule cannot be self-consistently wrong.

**RISC-V's encoding tables themselves stay in Open Core**, and so does the ability to point WaveCrux at your own TOML table for any instruction set you like. Only the curated convention layer is Pro.

## Beyond RISC-V: the ISA pack <span class="tier tier-pro">Pro</span> { #isa-pack }

An FPGA engineer debugging a MicroBlaze fetch bus today reads hex. Vendor tooling shows you a waveform; it does not show you the instruction stream as instructions.

WaveCrux Pro ships curated encoding tables for soft cores that actually get simulated:

| ISA | Instructions | Why it is in the pack |
|---|---|---|
| <span id="microblaze"></span>MicroBlaze | 137 | Xilinx's soft core, in an enormous number of FPGA designs and simulated constantly. |
| <span id="lm32"></span>LatticeMico32 | 57 | Open ISA, still deployed, and the open-source ecosystem around it has no waveform disassembler at all. |

!!! note "What you are actually buying"

    Not "it parses": **"it is verified, and someone is accountable for it."** These tables are not transcribed from a manual by hand. They are *derived from and checked against GNU binutils*, the reference toolchain these architectures already use, then verified across tens of thousands of instruction words: comparing not just the mnemonic but every operand, register for register.

    That distinction is not academic. A table that names each instruction correctly but reads the wrong register field produces disassembly that looks entirely normal and is wrong, and nothing in a waveform will tell you. It is the specific failure this method exists to make impossible.

A handful of instructions in each ISA are **absent rather than approximated**: the control-register accesses (MicroBlaze `mfs` / `mts`, LatticeMico32 `rcsr` / `wcsr`), where an approximate decode would name the *wrong* register, and MicroBlaze's FSL stream family. Leaving an instruction undecoded is correct; decoding it wrongly is not.

Each pack is a **decoder you pick like any other**: *MicroBlaze Instruction Trace* and *LatticeMico32 Instruction Trace* appear in the decoder list alongside RISC-V, SPI and the rest. The signal bindings are identical to the RISC-V decoder's: a fetch clock, a 32-bit instruction word, and optionally a valid strobe and a PC. An instruction fetch has the same shape whatever the core is, and having learned to bind one instruction trace you should not have to learn a second vocabulary for the next.

!!! note "The free half is not a teaser"

    Bring-your-own-ISA stays in Open Core. Point WaveCrux at a TOML encoding table and the RISC-V Instruction Trace decoder picks it up (custom instructions for your own core, or a replacement for a bundled set) with the loader, the schema and the diagnostics all free. RISC-V's tables stay free too. What is Pro is the curated content inside that ecosystem: tables we have verified, keep current, and are accountable for.

## UART bit timing { #uart-timing }

UART is asynchronous: there is no clock on the wire, so the decoder has to be told how long a bit lasts. Which unit is natural depends on where the trace came from, so WaveCrux offers three under **Bit Timing**.

| Mode | Use it when |
|---|---|
| Baud rate | The default. Right for a captured trace with a real time base: a logic-analyzer capture at 9600 or 115200. |
| Clocks per bit | Right for an HDL simulation. Bind your design's clock to the optional `clk` signal and enter **Clocks per Bit**: the same `CLKS_PER_BIT` constant the RTL uses. WaveCrux measures the clock period from the trace itself. |
| Auto-detect from the line | When you do not know either. WaveCrux infers the bit period from the gaps between edges on the data line. A heuristic: accurate on simulation output, less reliable on a captured trace with real jitter. |

!!! note

    **Why this matters more than it looks.** A testbench written as `always #5 clk` with `CLKS_PER_BIT = 8` is running at 12.5 Mbaud. Left at the 9600 default, the decoder finds nothing at all, and a bit period that is wrong by a smaller margin is worse, because it decodes confident, plausible-looking wrong bytes rather than staying silent. If a UART decode looks subtly wrong, check the bit timing first.

## Pro decoders <span class="tier tier-pro">Pro</span> { #pro-decoders }

The Pro catalog adds the full-spec bus protocols and the high-speed and networking decoders used in verification and protocol bring-up. Pro and Enterprise decoders are available in the desktop and mobile apps; the browser build does not include them.

| Decoder | What it decodes |
|---|---|
| <span id="axi4_full"></span>AXI4 Full | The full AXI4 spec: bursts, exclusive access, and ID-tagged transactions. |
| <span id="can"></span>CAN / CAN-FD | CAN 2.0A/B and ISO or non-ISO CAN-FD: data, remote, error and overload frames, payloads up to 64 bytes with CRC-17 / CRC-21, and all five ISO 11898-1 error classes. |
| <span id="usb2"></span>USB 2.0 | Low-Speed (1.5 Mb/s) and Full-Speed (12 Mb/s) tokens, data and handshakes, with CRC validation. |
| <span id="pcie_tlp"></span>PCIe TLP | Transaction Layer Packets (memory, I/O, configuration, completion and message TLPs) on a streaming interface, 32 bits per beat. From 1.1, 64, 128 and 256-bit beats, request and completion pairing, PCIe Base Spec rule checks, bus statistics, and presets for Xilinx and Intel PCIe cores. From 2.1, <span id="pcie_tlp_stream"></span>**PCIe TLP (from Data Link Layer)** runs the same analysis on the TLPs of a PIPE or serial capture. See [PCIe TLP analysis](#pcie-tlp-analysis). |
| <span id="jtag"></span>JTAG | IEEE 1149.1 TAP state machine over TCK/TMS/TDI/TDO, one transaction per IR or DR scan, with the standard opcodes and IDCODE fields. |
| <span id="mdio"></span>MDIO | Clause 22 and Clause 45 Ethernet PHY register access. |
| <span id="axi_stream"></span>AXI-Stream | Standalone TVALID/TREADY/TLAST packets with TKEEP, TSTRB, TUSER, TDEST and TID, without an upper framing protocol. |
| <span id="avalon_mm"></span>Avalon-MM | Intel/Altera memory-mapped: bursts, wait states, pipelined read responses, and byte enables. |
| <span id="avalon_st"></span>Avalon-ST | Intel/Altera streaming: SOP/EOP framing, `empty`, channel multiplexing, and error signaling. |
| <span id="ethernet_axis"></span><span id="ethernet_mii"></span><span id="ethernet_rmii"></span><span id="ethernet_gmii"></span>Ethernet front-ends (AXIS, MII, RMII, GMII) | Frame-layer decode at each physical-layer encoding. |
| <span id="chacha20_poly1305"></span>ChaCha20-Poly1305 (AXI-Stream) | AEAD packets (RFC 8439) on an AXI4-Stream: the plaintext and the Poly1305 tag check for ciphertext + tag packets, or the ciphertext and tag a plaintext packet must produce. Key, nonce and additional data come from bound signals at the first beat, or from hex parameters. See [ChaCha20-Poly1305 and WireGuard](#chacha20-poly1305-and-wireguard). |
| <span id="wireguard_ethernet_axis"></span><span id="wireguard_ethernet_gmii"></span><span id="wireguard_ethernet_mii"></span><span id="wireguard_ethernet_rmii"></span><span id="wireguard_ethernet_rgmii"></span>WireGuard (AXIS, GMII, MII, RMII, RGMII) | WireGuard messages in UDP over IPv4 or IPv6, stacked on the matching Ethernet decoder: message type, indices, counter, and with a key the decrypted payload and tag check. See [ChaCha20-Poly1305 and WireGuard](#chacha20-poly1305-and-wireguard). |

## ChaCha20-Poly1305 and WireGuard <span class="tier tier-pro">Pro</span> { #chacha20-poly1305-and-wireguard }

From WaveCrux 1.2, two Pro decoders show what encryption does to a bus. They share one implementation of ChaCha20-Poly1305 (RFC 8439) and need no setup beyond the keys.

### ChaCha20-Poly1305 on an AXI-Stream { #chacha20-poly1305-axis }

Each AXI-Stream packet is one message. Bind `aclk`, `tvalid`, `tdata` and `tlast` (and `tready` and `tkeep` if the design has them), then tell the decoder what the stream carries with **Stream carries**:

- **Ciphertext + tag (decryptor input)** or **(encryptor output)**: the last 16 bytes of the packet are the Poly1305 tag. Each row shows the plaintext and whether the tag checks. A tag that does not match is an error row that quotes the tag the packet carries and the tag the key, nonce, additional data and ciphertext give; the plaintext is still shown, as a design that releases data before its verdict would.
- **Plaintext (encryptor input)**: each row shows the ciphertext and tag the design should produce.

The key, nonce and additional data are read at the packet's first beat, just before that beat's clock edge, from the `key` (256 bits), `nonce` (96 bits), `aad` and `aad_len` signals. Each is a little-endian integer: byte 0 is bits 7:0. If a signal is not bound, the decoder uses the hex typed into **Key**, **Nonce** or **AAD** instead. When `aad` is bound without `aad_len`, **AAD length** gives the length, and -1 means the whole bus.

**Key, nonce and AAD from** says where each packet's values are read. The default, **This stream, at each packet's first beat**, is the behaviour described above, and is right for an engine's input stream, where the ports belong to the packet being decoded. On an engine's output stream, an engine that keeps several packets in flight may already be presenting a later packet's key, nonce and AAD by the time a packet comes out, which shows up as tag mismatches the design did not make. Choose **The matching engine input packet, by order** and bind `in_tvalid` and `in_tlast` (and `in_tready`, if the input stream has one; unbound, it counts as always ready) to the engine's input stream, on the same `aclk`. The decoder then reads the `key`, `nonce`, `aad` and `aad_len` signals just before the clock edge of each input packet's first accepted beat, and pairs packets in order: the Nth packet out takes the values of the Nth packet in, shown as `input_packet` on each row. A reset (`aresetn` low) drops the input packets accepted before it, as the engine flushes them. An output packet with no unmatched input packet started at or before its first beat is an "inputs unavailable" error row, and it uses up no input packet, so the packets after it still pair correctly. Without `in_tvalid` and `in_tlast` bound, every row reports that the values are unavailable.

!!! warning "Keys typed into a parameter are saved with the session"
    **Key**, **Nonce** and **AAD** are stored in the session file in clear text. Use test keys, not production secrets. Keys are never copied into the transaction table.

### WireGuard { #wireguard }

Add the WireGuard decoder that matches your Ethernet decoder (it is offered in the picker once that Ethernet decoder is active). It reads the UDP datagrams on **UDP port** (51820 by default; 0 reads every UDP datagram that looks like WireGuard), over IPv4 or IPv6, through up to two VLAN tags, and shows for each message:

| Message | Shown |
|---|---|
| Handshake initiation, response, cookie reply | Type, sender and receiver index, and a size check against the fixed message length. |
| Transport data | Receiver index, 64-bit counter and, with a key, the decrypted payload, the tag check, and the inner IP packet's addresses. An empty payload is a keepalive. |

To decrypt transport data, give **Transport keys by receiver index** as `index=key` entries separated by semicolons, for example `0x1a2b3c4d=<64 hex digits>;0x5e6f7081=<64 hex digits>`. The index is the receiver index in the message, and the key is the 32-byte key its sender used. **Default transport key** covers indices that are not listed. Without a key a transport row says the tag was not checked. An entry that cannot be used is reported in an error row at the start of the trace and the others still work.

Keys are stored in the session file in clear text, so use test keys.

## PCIe TLP analysis <span class="tier tier-pro">Pro</span> { #pcie-tlp-analysis }

From 1.1, the PCIe TLP decoder does more than name each packet. Bind both directions of the link and it pairs every completion with the request it answers, measures the latency between them, and checks the traffic against the PCI Express Base Specification. Three presets read the user interface of a Xilinx or Intel PCIe core directly, and a **Bus Statistics** tab sums the decode up. Everything in this section applies to the generic decoder and to its presets alike, and from 2.1 to the decoder that reads [a PIPE or serial capture](#pcie-tlp-stream).

### The generic interface { #pcie-tlp-generic }

The **PCIe TLP** decoder reads a stream of 32-bit DWs: `tlp_valid`, `tlp_sop`, `tlp_eop` and `tlp_data`, sampled on the rising edge of `clk`, with optional `tlp_ready` and `rst_n` (active low). DW 0 of a beat sits in `tlp_data[31:0]`, each DW carries TLP byte 0 in its bits [31:24], and a TLP starts in DW 0 of the beat where `tlp_sop` is high.

From 1.1, **Data Width (bits)** takes 32, 64, 128 or 256 (1, 2, 4 or 8 DWs per beat). On a wide bus, bind `tlp_keep` (the byte enables of the last beat, bit 0 = byte 0) to mark which DWs of that beat are valid; left unbound, the last beat is trimmed to the length the TLP header announces.

To decode the opposite direction as well, bind `peer_valid`, `peer_sop`, `peer_eop` and `peer_data`, with optional `peer_ready` and `peer_keep`. Every TLP then carries a `direction` field, `tlp` or `peer`, and completions are paired with requests as described in [Requests and completions](#pcie-tlp-pairing).

### Vendor presets { #pcie-tlp-presets }

From 1.1, three presets read a vendor PCIe core's own user interface, with no adapter to a one-DW-per-beat stream. Each one binds by the core's own port names, so auto-bind finds them in a design that instantiates the core. Choose them in the **Add Protocol Decoder** picker like any other decoder.

| Preset | What it reads |
|---|---|
| <span id="pcie_tlp_xilinx_7series"></span>PCIe TLP (Xilinx 7 Series AXIS) | The AXI4-Stream interface of the AMD/Xilinx 7 Series Integrated Block for PCI Express (PG054): receive on `m_axis_rx_*`, transmit on `s_axis_tx_*`, 64 or 128 bits, on `user_clk_out` with the active-high `user_reset_out`. The 128-bit receive interface is framed by `rx_is_sof` and `rx_is_eof` in `m_axis_rx_tuser`, including a TLP that starts in the same beat the previous one ends in. The BAR hit is read from `m_axis_rx_tuser` and reported in a `bar_hit` field. Bind the transmit side to pair completions with requests. |
| <span id="pcie_tlp_xilinx_ultrascale"></span>PCIe TLP (Xilinx UltraScale CQ/CC/RQ/RC) | The four descriptor interfaces of the AMD/Xilinx UltraScale (PG156) and UltraScale+ (PG213) PCI Express cores: completer request `m_axis_cq_*`, completer completion `s_axis_cc_*`, requester request `s_axis_rq_*` and requester completion `m_axis_rc_*`, 64, 128 or 256 bits, on `user_clk` with the active-high `user_reset`. Bind any of the four. Each descriptor is rebuilt into its TLP header, so the packet is named, paired and checked like any other, and the `direction` field names its interface (`CQ`, `CC`, `RQ` or `RC`). CC completions pair with CQ requests, and RC completions with RQ requests, when both interfaces of a pair are bound. The CQ BAR and target function, RC descriptor error codes, and packets the source discontinued through `tuser` are reported too. |
| <span id="pcie_tlp_intel_avalon_st"></span>PCIe TLP (Intel Avalon-ST) | The Avalon-ST interface for PCI Express of the Intel Arria 10 and Cyclone 10 GX Hard IP (683647): receive on `rx_st_*`, transmit on `tx_st_*`, 64, 128 or 256 bits, on `pld_clk` with the active-high `reset_status`. The qword-alignment pad is removed, payload bytes are put back in TLP order, `rx_st_empty` and `tx_st_empty` trim the last beat, and the BAR hit is read from `rx_st_bar` into a `bar_hit` field. Bind the transmit side to pair completions with requests. |

Each preset's **Data Width (bits)** parameter defaults to **Auto (from the data bus)**, which reads the width from the bound data signal; choose a width to set it yourself. The UltraScale preset also has **Payload Alignment**, **Dword-aligned** (the default) or **Address-aligned**. It is a core setting the waveform does not show, so set it to match how the core was generated. From 1.2 the Avalon-ST preset also has **Packets per Cycle**: **Auto (from sop / eop)** (the default), **One packet per cycle** or **Up to two packets per cycle**.

!!! note "Two packets in one beat (from 1.2)"

    From 1.2 the Avalon-ST preset decodes two TLPs in one beat on the 256-bit interface (the Hard IP's multiple packets per cycle option). `rx_st_sop[1]` / `rx_st_eop[1]` (and `tx_st_sop[1]` / `tx_st_eop[1]`) mark a TLP in bits [255:128], which starts at DW 4, and each bit of `rx_st_empty` / `tx_st_empty` counts the empty qwords of the half its end-of-packet is in. **Auto** switches to this mode as soon as `sop[1]` or `eop[1]` is seen; choose **Up to two packets per cycle** for a capture that ends packets in the lower half but never shows a second packet. The core leaves `rx_st_bar` undefined in this mode, so no `bar_hit` is reported. With **One packet per cycle** selected, a second packet is flagged once per direction.

    From 1.2 the UltraScale preset decodes the 256-bit requester completion interface with the straddle option enabled (two completions in one beat, with `m_axis_rc_tlast` tied low). It frames completions from `is_sof_0`, `is_sof_1`, `is_eof_0` and `is_eof_1` in `m_axis_rc_tuser`, so bind `m_axis_rc_tuser`; the mode is detected from the trace. The straddle option needs Dword-aligned payload, so **Payload Alignment** is ignored for it. Without `m_axis_rc_tuser` bound, the preset flags the missing framing once instead of decoding nothing.

### From a PIPE or serial capture { #pcie-tlp-stream }

From WaveCrux 2.1, **PCIe TLP (from Data Link Layer)** runs the same analysis on the TLPs a PCIe Data Link Layer decoder frames from a PIPE bus or a serial line, so a capture that holds no TLP interface (a hard macro's, say) still gets TLP names, request and completion pairing and the rule checks. It reads no signals: add a Data Link Layer decoder row for each direction of the link (**PCIe Data Link Layer** on a PIPE bus, **PCIe serial line (Data Link Layer)** on a serial line), then add **PCIe TLP (from Data Link Layer)** from the picker's **Stacked Decoders** section (**Reads pcie.tlp**) and, in the Inspector's **Inputs** section, set **TLPs** to one row and **Opposite direction** to the other (see [Decoders that read another decoder](#stacked-decoders)). Leave **Opposite direction** at **None** to decode one direction without pairing.

Each TLP the receiver accepts gets the row the generic decoder gives it, with the same label, fields and findings, plus its sequence number in `seq`, and spans the TLP on the wire from STP to END. The parameters are the generic decoder's, without **Data Width (bits)**. Two kinds of TLP are shown but never paired, checked or counted as traffic:

- **Discarded**: a TLP whose LCRC did not match, that was nullified (ended with EDB) or that was cut off. The receiver drops it, so its red row names the TLP, the reason in `link_layer` and the bytes that arrived.
- **Replay**: a retransmission of a TLP already received with the same sequence number. Its row says so, and it is never taken for a new request, so a replayed read does not show up as a reused tag.

The completion timeout is measured to the end of the last TLP of the trace, since a Data Link Layer row carries no clock. In **Bus Statistics**, Discarded and Replay are categories of their own.

### Requests and completions { #pcie-tlp-pairing }

With both directions bound, every completion is paired with the non-posted request it answers, by Requester ID and tag:

- The completion carries an `answers` field naming the request, and its label shows the address or register it answers, plus the value for a single-DW read.
- Request and completion both carry a `latency` field, from the start of the request to the start of its first completion.
- The request carries a `completion` field with its outcome: `SC`, the unsuccessful status (`UR`, `CA` or `CRS`), `timeout`, `tag reused`, or `pending` when the capture ends before the completion arrives.

These are flagged as errors on the packet concerned:

- A completion timeout (PCIe Base Spec §2.8). **Completion Timeout (ns)** sets the limit; the default, 50,000 ns, is the low end of the range the specification allows, so a short simulation still reports a stuck request.
- An unexpected completion, with no outstanding request to answer (§2.3.2).
- A tag reused while a request with that tag is still outstanding (§2.2.6.2).
- A byte count or lower address that does not match the request, including across split completions (§2.2.9, §2.3.1.1).
- A successful completion to a read that carries no data, and a completion to a write that carries data (§2.2.9).

From 2.0, AtomicOps (FetchAdd, Swap and CAS) are paired as well. Each is answered by a CplD carrying the original value of its target: one operand, which for CAS is half the request's payload. A successful completion without data, with a different amount of data, with a Byte Count other than the operand size, or with a Lower Address other than 0 is flagged (§2.2.9), and an AtomicOp that gets no completion times out like any other non-posted request.

Configuration requests name the register they address, such as `Device ID` or `BAR0`, in a `register_name` field and in the label, and report the value in register order in a `value` field. The decoder learns each function's header layout from Header Type reads and its capability list from Capabilities Pointer reads, so registers inside the PCI Express Capability read as `Device Control` or `Link Status`. **Configuration Header** overrides the learned layout: **Learn from Header Type reads** (the default), **Type 0 (endpoint)**, or **Type 1 (bridge, switch, root port)**.

**Labels** sets how much each transaction label says. **Full (Requester ID, tag, status)**, the default, appends the Requester ID and tag and shows a successful completion's status; **Compact (one-endpoint link)** drops them, which reads better on a link with a single endpoint. An unsuccessful completion status is always shown.

Every TLP also carries its name (`MRd32`, `CplD` and so on) in a `tlp` field, so the transaction table has a column to sort and filter by packet type.

### Base Spec rule checks { #pcie-tlp-rules }

From 1.1, each TLP is checked against the transaction rules of the PCI Express Base Specification, and a violation is flagged with the section it breaks:

- A memory request that crosses a 4 KB boundary (§2.2.7).
- A payload larger than Max_Payload_Size (§2.2.2).
- A memory read that asks for more than Max_Read_Request_Size (§7.5.3.4).
- First and Last DW Byte Enables that break the byte enable rules (§2.2.5).
- A 64-bit address header used for an address below 4 GB (§2.2.4.1).

**Max_Payload_Size** and **Max_Read_Request_Size** default to **Auto (from the trace)**: the values the trace writes to Device Control. Finding Device Control needs the PCI Express Capability, which the decoder learns from configuration reads and their completions, so Auto needs both directions bound; until it has learned a value, Auto skips the check. Choose a size from 128 to 4096 bytes to set the limit yourself.

**Check Read-After-Write Ordering** flags a memory read whose completion data differs from an earlier posted write to the same address on the same link direction: the read passed the write (§2.4.1). It is off by default, because registers with side effects, such as write-1-to-clear or read-only bits, read back differently by design. It is a best-effort check from one link.

From 1.2, two more checks:

- **The TLP Digest.** A TLP with TD set carries a one-DW digest (ECRC) after its payload (§2.2.3). Some PCIe cores pass the digest to the user interface and some strip it, so a TD=1 TLP one DW longer than its header and Length announce reports that DW in an `ecrc` field and leaves it out of the payload, and a TD=1 TLP of exactly that length is taken as stripped. Neither is flagged. With `tlp_keep` unbound on a wide bus, a core that strips the digest can show an unused lane of the last beat as `ecrc`; bind `tlp_keep` to avoid that.
- **Fmt and Type.** A Type that the Fmt does not define (§2.2.1, Table 2-3) is flagged as a reserved Type: for example an I/O, configuration or completion TLP with a 4 DW header, a Message with a 3 DW header, or an AtomicOp without data. The deprecated TCfgRd and TCfgWr are flagged too. AtomicOps are named by their operand size, which Length gives (§2.2.7), not by the address size: `FetchAdd32`, `FetchAdd64`, `Swap32` or `Swap64` for 1 or 2 DW, and `CAS32`, `CAS64` or `CAS128` for 2, 4 or 8 DW. From 2.0 any other Length is flagged.

### Configuration space checks { #pcie-tlp-config-rules }

From 2.1, with both directions bound, the decoder also judges the configuration space it sees read and written, against the rules that hold for every PCI Express function. A finding sits on the completion that carries the value, and names its PCI Express Base Specification 2.1 section:

- **Vendor ID** 0000h or FFFFh (§7.5.1). FFFFh is accepted once the trace shows an SR-IOV capability, because a Virtual Function reads FFFFh.
- **The header** (§7.5.1.2): Capabilities List in Status is 1, Latency Timer is 00h, the Header Type layout is 0 or 1 and matches the Device/Port Type of the PCI Express Capability (Type 0 for endpoints, Type 1 for ports and bridges), and the Capabilities Pointer is 40h or above.
- **The capability list** (§7.6): every pointer DW-aligned, a Next pointer 00h or 40h to FCh, no loop, and the PCI Express Capability in the list.
- **The PCI Express Capability** (§7.8.2, §7.8.3): version 1h or 2h, a defined Device/Port Type, a defined Max_Payload_Size Supported, and Role-Based Error Reporting set in a version 2 capability.
- **Link Capabilities and Link Status** (§7.8.6, §7.8.8): a defined Max Link Speed and Max Link Width, and, for an endpoint or an upstream port, a current speed and width within them.
- **The extended capability list** (§7.9.1): every Next Capability Offset 000h or a DW-aligned offset from 100h, and no loop.
- **BAR sizing** (§7.5.2.1): a BAR written with all ones and read back has a defined type and a contiguous address mask; an I/O BAR asks for at most 256 bytes, and a 64-bit BAR's two halves form one mask.
- **Read-only registers** (§7.4): Vendor ID, Device ID, Revision ID, Class Code, Header Type, Capabilities Pointer, Interrupt Pin, the capability headers and a BAR's type bits keep their value across a write.
- **Write-1-to-clear bits** (§7.4): an error bit of Status, Device Status or Link Status that reads 1 stays 1 after a write of 0. A Status bit must clear after a write of 1 when the read follows the write directly.
- **A missing function** (§7.3.3): a request to function 1 to 7 of a single-function device completes with Unsupported Request.
- **Detected Parity Error** (§7.5.1.2): Status shows it at the first read after the function received a poisoned write: a configuration write that completed successfully, or a memory write inside one of its memory BARs, whose size and base the trace showed, while Memory Space was enabled. A poisoned memory write the function may not claim is not judged, because an Unsupported Request ranks above a poisoned TLP (§6.2.3.2.3).

A check whose evidence is not in the trace says nothing: a register never read, a read whose byte enables leave out the field, a write with no read after it, or an unsuccessful completion. Expectations that only hold for one device, such as its IDs, its BAR sizes or its role, are not checked. A Type 1 configuration request can reach a conventional PCI or PCI-X device behind a bridge, so the checks that only hold for PCI Express functions (the header fields, the PCI Express Capability's presence, the extended list) wait until a Type 0 request has reached the function or its PCI Express Capability has been read. A Function Level Reset, set in Device Control, makes the decoder forget the register values it has seen; a hot reset or a link that goes down is not visible to the decoder.

### Checker rule IDs { #pcie-rule-ids }

From 1.2, a PCIe finding that matches a rule of the checker in the [openPCIE](https://github.com/chili-chips/openPCIE) Artix-7 Root Complex model by Chili.CHIPS ends in that rule's ID, such as `[TL.REQ-4KB]` or `[DL.ACK-LAT]`, so the findings of both tools on the same capture can be joined on the ID instead of compared as text. The IDs and their PCI Express Base Specification 2.1 sections are that checker's. A PCIe TLP transaction also carries its IDs in a `rule` field, which **Export** *decoder* **as JSON…** writes with the other fields.

| Finding | Rule |
|---|---|
| A reserved Fmt or Type, or a deprecated Type | `TL.FMT-TYPE` |
| A Length that does not match the payload, a payload above Max_Payload_Size, a read above Max_Read_Request_Size, an AtomicOp Length that is no operand size | `TL.LENGTH` |
| A 64-bit address header below 4 GB | `TL.REQ-ADDR` |
| A request that crosses a 4 KB boundary | `TL.REQ-4KB` |
| First or Last DW Byte Enables | `TL.REQ-BE` |
| An unexpected completion | `TL.CPL-MATCH` |
| A reserved completion status, a successful completion to a read or an AtomicOp without data, a completion with data to a write | `TL.CPL-STATUS` |
| A byte count or lower address mismatch, an AtomicOp completion whose data is not one operand | `TL.CPL-FIELDS` |
| A completion timeout, or a completion after it | `TL.CPL-ALL` |
| A read that passed a posted write | `TL.ORDER` |
| Vendor ID 0000h or FFFFh | `CFG.ID` |
| Capabilities List, Latency Timer, Header Type layout, Capabilities Pointer | `CFG.HEADER` |
| A capability pointer, loop or missing PCI Express Capability | `CFG.CAP-LIST` |
| PCI Express Capability version, Device/Port Type, Max_Payload_Size Supported, Role-Based Error Reporting | `CFG.PCIE-CAP` |
| Link Capabilities speed or width, Link Status outside them | `CFG.LINK` |
| An extended capability offset or loop | `CFG.EXT-CAPS` |
| BAR sizing | `CFG.BAR` |
| A read-only register changed by a write | `CFG.RO` |
| A write-1-to-clear bit | `CFG.RW1C` |
| A missing function that did not answer Unsupported Request | `CFG.FN` |
| Detected Parity Error after a poisoned write | `CFG.ERR-STATUS` |
| An Ack above the limit, or no Ack (PCIe Link tab) | `DL.ACK-LAT` |
| A Nak (PCIe Link tab) | `DL.NAK` |
| A replay timer expiry the transmitter ignored, or a replay with no Nak and no timer expiry (PCIe Link tab) | `DL.REPLAY` |
| A replay that does not start at the oldest unacknowledged TLP, goes out of order, or has a new TLP in the middle (PCIe Link tab) | `DL.REPLAY-ORDER` |
| A TLP with a bad LCRC not Naked in time, Naked with the wrong sequence number, or acknowledged before its replay (PCIe Link tab) | `DL.BAD-TLP` |
| A duplicate TLP Naked, or not Acked in time (PCIe Link tab) | `DL.DUPLICATE` |
| Header or data credits exceeded (PCIe Link tab) | `FC.EP-CREDITS` |
| An InitFC sequence finding (PCIe Link tab) | `FC.INIT-ORDER` |
| Credits exhausted with no UpdateFC (PCIe Link tab) | `FC.UPDATE-PERIOD` |
| A TLP or DLLP sent during a training or Recovery, before L0 (PCIe Link tab, from 2.1) | `PL.L0-ONLY` |
| A credit limit that moved back (PCIe Link tab, from 2.1) | `FC.FORWARD` |
| More than 127 header or 2047 data credits outstanding (PCIe Link tab, from 2.1) | `FC.RANGE` |
| An UpdateFC of infinite credits that is not 0 (PCIe Link tab, from 2.1) | `FC.INFINITE` |
| Initial data credits below the minimum (PCIe Link tab, from 2.1) | `FC.INIT-MIN` |
| A TLP before flow control initialization ended (PCIe Link tab, from 2.1) | `FC.TLP-EARLY` |
| A SKP ordered set too early or too late (PCIe Link tab, from 2.1) | `PL.SKP` |
| Too few TS1 in Polling.Active, or too few TS2 sent after one received (PCIe Link tab, from 2.1) | `PL.TS-COUNT` |

A truncated header, a reused tag, an unsuccessful completion status (UR, CRS, CA), a TLP Prefix, a replay without a retrain, too few TS2 received, a missing EIEOS and an L0s exit match no rule of that checker and carry no ID.

### Bus statistics and JSON export { #pcie-tlp-statistics }

From 1.1, the transaction table's **More export options** menu has **Show statistics for** *decoder* for each PCIe TLP decoder. It opens the **Bus Statistics** tab in the bottom dock on that decoder. Choose the **Decoder** at the top of the tab, and the range to measure: **Whole trace**, **Visible range**, or **Between cursors** (place the primary and secondary cursors first). The tab shows:

- **Transactions by type**: a count per TLP type, with the total and how many are flagged.
- **Payload throughput**: payload bytes and the rate over the range, for each link direction.
- **Latency**: the number of answered requests, the minimum, mean and maximum latency, and a histogram. Latency needs requests paired with their completions, so bind both directions.
- **Outstanding requests**: how many requests were waiting for a completion at once, with the peak.

The same menu has **Export** *decoder* **as JSON…** for every decoder, not only PCIe TLP. It writes the decoder's rows as the table currently shows them, with the same filter and order as **Export CSV**: each row's times, label and error, with its decoded fields as a nested object, so a script can read a field without knowing the decoder's column set. Times are in ticks, and the file states the timescale.

## PCIe link analysis <span class="tier tier-pro">Pro</span> { #pcie-link-analysis }

From 1.2, WaveCrux Pro analyzes a PCIe link on top of the open-source PCIe decoders in [wavecrux-decoders](https://github.com/Ferrite-Engineering/wavecrux-decoders): the PIPE, Data Link Layer and serial line decoders. Decoding stays free on every tier. The analysis reads what those decoders report, decodes nothing itself, and adds the link's training states, its Ack/Nak timing, its Flow Control credits, its replay timer and, from 2.1, the rules on its ordered sets. It covers links at 2.5 and 5.0 GT/s: x1 from 1.2, and from 2.1 links of up to 16 lanes on the PIPE decoders, with the limits for the link's width and its lane-to-lane skew. From 2.1 it also follows a link into and out of 8.0 GT/s on the PIPE decoders, with the equalization phases; see [At 8.0 GT/s](#pcie-link-gen3) for what it checks there.

### Setting it up { #pcie-link-setup }

Install the PCIe plugin under **Settings > Extensions > Decoder Plugins**. For each direction of the link, add a symbol decoder (**PCIe serial line (symbols)**, or **PCIe PIPE** on a PIPE interface) and a Data Link Layer decoder (**PCIe serial line (Data Link Layer)**, or **PCIe Data Link Layer**) on the same line or data bus. Decoders that read the same signal are one side of the link.

In the transaction table, **More export options > Analyze PCIe link for** *decoder* opens the **PCIe Link** tab in the bottom dock, with that decoder's side as **Side A**. When the trace has two sides, **Side B** is the other one. Choose either side, **Max payload**, **Rate** and **Link width** at the top of the tab. Choosing the same side for both pairs a loopback testbench's TLPs with its own Acks.

For a link of more than one lane, bind lanes 1 and up next to lane 0 on the PIPE decoder (`data1` and `datak1`, `data2` and `datak2`, and so on, from each receiver's `RxData1`, `RxData2`, …), as the decoders' own documentation describes. The serial line decoders read one lane, so they cover x1 links only.

### Link width { #pcie-link-width }

From WaveCrux 2.1, the analysis takes the link's width from the decoders. On a multi-lane binding, the PIPE decoder reports it (`Link width x4 (4 bound)`, at the end of training, or from the first SKP of a trace that starts in L0) and reports it again when a Recovery narrows the link. A trace can start partway through one lane's first SKP, so that SKP shows fewer lanes than the link has; a width from a SKP is used only once the next SKP shows the same lanes again, or, if the link goes into Recovery first, once its TS2s there carry Link and Lane numbers on exactly those lanes. Until then nothing is judged by it, and a link that goes down or trains again first leaves it unused. On a decoder that reads one lane, a TS2 with a Link number and Lane number 0 shows that lane is lane 0 of a configured link; once a later DLLP or TLP on it passes its CRC, the packets arrive whole on that one lane, so the link is x1 from that TS2. A wider link spreads every packet over all its lanes, so a single lane of it never shows a good packet, and a TS2 with another Lane number or no good packet after it leaves the width unknown. The summary reads, for example, "Link width: x4.", and the **States** table has a **Width** column from Configuration.Complete on. When the two sides give different widths, the summary says so on a line of its own ("Link width: Side A x4, Side B x2. The sides disagree, so nothing is judged by width while they do.").

When nothing in the trace gives the width, for example with a Data Link Layer decoder alone on a trace that starts in L0, the width is unknown, and WaveCrux does not guess it: the summary says so, the Ack latency and the replay timer are not judged, and each Ack row reads "Answered, not judged: link width unknown". Set **Link width** to the link's width (x1 to x32) to judge them. **Link width** also overrides a width the trace gives.

The line rate works the same way. It comes from **Rate**, a serial decoder's symbol lock, the PIPE decoder's rate rows when its `rate` signal is bound, a speed change the trace shows, or a training that starts from Detect, which runs at 2.5 GT/s. A Configuration entered from Recovery keeps the rate the link had. When none of them gives it, for example on a PIPE trace that starts in L0 without `rate` bound, WaveCrux does not assume 2.5 GT/s: the Ack latency and the replay timer are not judged, each Ack row reads "Answered, not judged: line rate unknown; set Rate", and the replay row says the line rate is unknown. Set **Rate** to judge them. A direction in which a side sends no TLP reads "No TLPs in this direction." in the **Replay** table.

### Link training states { #pcie-link-ltssm }

A port's LTSSM state is internal to it, so the analysis reads each side's states from what its transmitter sends: the Link and Lane numbers and Training Control bits of its TS1 and TS2 ordered sets, EIOS, EIEOS, FTS, electrical idle, and its first DLLP or TLP. It names the states of the PCI Express Base Specification: Detect, Polling.Active, Polling.Configuration, Configuration.Linkwidth, Configuration.Lanenum, Configuration.Complete, Configuration.Idle, L0, Recovery.RcvrLock, Recovery.RcvrCfg, Recovery.Speed, Recovery.Idle, L0s, L0s.FTS, L1, L2, Disabled, Loopback and Hot Reset. Each state starts at the first ordered set or packet that shows it.

- A lane per side draws the states over the waveform's visible range. Click a band to put the primary cursor at its start.
- From 2.1, while the **PCIe Link** tab is open, Side A's states also appear as a thin strip between the time ruler and the waveform, on the waveform's own time axis, so a state change lines up with the signals below it. Wide bands carry the state's name, and a click on a band puts the primary cursor at its start. Closing the tab with its × removes the strip, and the waveform takes back its height.
- The **States** table lists every state with its start, its duration, the Link and Lane numbers and N_FTS the side advertised, and the line rate. Select a row and press Enter, or click it, to put the cursor there.
- **Time in state** sums the time each side spent in each state, with how often it entered it.
- The side that proposed the Link number first is labeled the Downstream Port, the other the Upstream Port.

For each speed change, the summary shows the rates before and after, how long the line was in electrical idle, the time from EIOS to symbol lock at the new rate (serial decoders), and whether both sides advertised a faster rate (from 2.1, the highest rate both advertised, 5.0 or 8.0 GT/s) and requested the change. A new rate that is not the highest rate both sides advertised is flagged. From 2.1 a change down to a slower rate than before is not flagged: a port goes back to a lower rate after an equalization or a speed change that did not succeed, or when it is directed to.

### Packets during training and Recovery { #pcie-link-l0-only }

From WaveCrux 2.1, the analysis checks that a side sends no TLP and no DLLP from its first TS1 or TS2 of a training or a Recovery until it can be in L0 (sections 4.2.6.3 and 4.2.6.4 of the PCI Express Base Specification). A port enters L0 only from Configuration.Idle or Recovery.Idle, after it has sent 16 Idle data symbols following the first one it received. So a side can be in L0:

- from its own L0, entered from Configuration.Idle or Recovery.Idle, or
- 16 symbol times after the other side began Configuration.Idle or Recovery.Idle in the same training.

A packet is judged at its first symbol. For a DLLP on an x1 link this is the same boundary as the openPCIE checker's "16 symbol times and a DLLP", which that checker measures at the packet's end.

These are not judged:

- A packet that began before the side's first TS1 or TS2: the transmitter finishes the packet it is sending.
- Time with no training evidence: before a side's first TS1 or TS2, or a side whose decoders report none.
- Hot Reset, Disabled, Loopback and the power states, until the side's next TS1 or TS2.
- Without the trace's timescale, a packet that only the other side's Idle data could allow.

Each training with such a packet gets one flagged row in the **States** table, right after the state the side sent the first packet in: **DLLP sent before L0** or **TLP sent before L0**, the packet, the state, when the training began, and how many packets the side sent before L0. The summary counts the trainings and Recoveries checked and the findings.

### Ack/Nak latency { #pcie-link-ack-nak }

With a Data Link Layer decoder on both sides, the **Ack/Nak** table pairs each TLP with the first Ack or Nak from the other side whose sequence number covers it. Sequence numbers compare modulo 4096, so one Ack can cover several TLPs. The latency runs from the end of the TLP's END symbol to the start of the Ack's SDP, where the trace was taken, and is shown as a time and in symbol times (4 ns at 2.5 GT/s, 2 ns at 5.0 GT/s).

Each latency is compared with the Ack Transmission Latency Limit in section 3.5.3.1 of the PCI Express Base Specification for the link's width, the line rate, and **Max payload**. Max payload defaults to 128 bytes, the Device Control default; at 128 bytes the limit is 237 symbol times at 2.5 GT/s and 288 at 5.0 GT/s on an x1 link, and 73 and 124 on an x4 link. From WaveCrux 2.1 the limits are the specification's tables for every width from x1 to x32. The table marks an Ack above the limit, a TLP that a Nak asked to be replayed, a replay, and a TLP with no Ack. A TLP with a bad LCRC or a sequence error is left out, because the receiver does not acknowledge it. The summary counts TLPs, Acks above the limit, Naks and replays, with the shortest, mean and longest latency.

From WaveCrux 1.2, the symbol times count only time the link was in L0, and an Ack sent straight after a TLP or DLLP that side was already sending when the limit ran out is within the limit.

**Rate** is **Detect** by default: the serial decoders' symbol lock gives it, and so does a speed change. From 2.1 the PIPE decoder's rate rows give it too, when its `rate` signal is bound. Without that, a PIPE interface carries no rate, so choose 2.5, 5.0 or (from 2.1) 8.0 GT/s for a PIPE trace.

### Lane-to-lane skew { #pcie-link-skew }

From WaveCrux 2.1, each time the PIPE decoder lines the lanes up (`Lanes aligned x4 (offsets 0,2,4,1)`), the analysis turns its offsets into a skew: the largest offset minus the smallest, in symbol times, times the symbol time. It compares that with the lane-to-lane skew a receiver must tolerate, from section 4.2.4.7 of the PCI Express Base Specification: 20 ns at 2.5 GT/s and 8 ns at 5.0 GT/s. More than that is a finding, shown in the error colour. The summary shows each side's largest skew, for example "Side B: lane-to-lane skew 24 ns (6 symbol times, offsets 0,6,3,1) at 16 ns, tolerance 20 ns at 2.5 GT/s. Beyond the receiver's skew tolerance."

The offsets count symbols, so the skew needs the line rate. It comes from **Rate**, the PIPE decoder's rate rows when its `rate` signal is bound, or the rate the trace shows; with none of them the skew reads "Not checked: line rate unknown; set Rate to check it", never a guess. At 8.0 GT/s it reads "Not checked at 8.0 GT/s". A side whose decoders report no offsets says its skew is not checked.

### Flow control { #pcie-link-flow-control }

From WaveCrux 1.2, the **Flow control** table counts the credits each side's TLPs consume against the credits the other side advertised, per virtual channel and credit type (P for posted, NP for non-posted, Cpl for completions), following sections 2.6.1 and 3.3 of the PCI Express Base Specification.

- A TLP takes one header credit. A TLP with a payload also takes one data credit for every 4 DW (16 bytes) of its Length field, rounded up. A replay does not take credits again.
- The limit is the receiver's first InitFC1 and then each UpdateFC. A value of zero means infinite credits. InitFC2 values are ignored, as the receiver ignores them, and so is a DLLP with a bad CRC.
- A TLP that goes beyond the limit is flagged, with the header and data counters compared as the specification does: 8 bits for headers and 12 bits for data, so a limit that wraps still works. Only the first overrun of a stretch is listed.
- Credits that run out and get no UpdateFC within 45 microseconds, the specification's UpdateFC interval of 30 microseconds with its tolerance of +50%, are flagged as starvation. This needs the trace's timescale. It marks a stall, not necessarily a violation, because a receiver that has freed nothing has nothing to send.
- Each side's InitFC1 and InitFC2 DLLPs must go P, NP, Cpl and round again for every virtual channel. The table flags an out-of-order DLLP, a first InitFC1 that is not P in a trace that shows the link coming up, and an InitFC1 that follows InitFC2 without the link going down between.

From WaveCrux 2.1, the table also checks the values the receiver advertises and when the transmitter may start, following sections 2.6.1, 2.6.1.2 and 3.3.1:

- A credit limit never moves back. The receiver's allocated credits only grow, so each UpdateFC carries a limit at or past the one before. The counters wrap, so a step of half the counter or more (128 headers or 2048 data credits) is read as a step back: a legal step forward is never that large, because of the next rule.
- The limit is never more than 127 header or 2047 data credits ahead of the credits the TLPs have taken. A TLP counts from its start, before the receiver can have it, so the check never assumes the receiver had fewer credits in use than it could have had. After an overrun, or once a TLP could not be counted, this is no longer judged.
- An UpdateFC of a credit type advertised as infinite carries 0.
- Finite initial posted and completion data credits are at least **Max payload** divided by 16, the size of a data credit. The specification's minimum is the largest payload the component supports, which the trace does not carry; the payload in effect is never larger, so a value below this is below the minimum on any port.
- No TLP goes on a virtual channel before its flow control initialization can have ended: the other side's InitFC1 or InitFC2 for P, NP and Cpl, and then an InitFC2, UpdateFC or TLP from it on that channel, each counted once its last symbol has gone by. This is judged only after a trace shows the link down on either side: Detect, Disabled, Loopback, Hot Reset or L2, or Polling or Configuration reached from one of those or at the start of the trace. A pass from Recovery through Configuration, for a change of link width, keeps the link up, so it does not start a new initialization. A trace that starts with the link already up, or decoders that report no training sets, are not judged. One finding per channel each time the link comes up.

These checks do not depend on which side is the Downstream Port. Three rules of the openPCIE checker are not judged: that InitFC2 repeats the InitFC1 values (not judged in WaveCrux 2.1), that an Endpoint advertises infinite completion credits (a trace cannot tell an Endpoint from a switch's upstream port), and that every credit comes back by the end of the run (that checker's own test expectation, not a specification rule).

The table has a row per direction, virtual channel and credit type with the credits advertised, the credits consumed and the number of UpdateFC DLLPs, followed by a row for each finding. A trace that starts after the link came up has no InitFC1 to count from, so its credits are not checked. A TLP whose type the decoder could not name is left out. When a trace has several virtual channels, only traffic class 0, which is always on VC0, is placed on a channel, because the traffic class to channel map is configuration the trace does not carry.

### Replay timer and REPLAY_NUM { #pcie-link-replay }

From WaveCrux 1.2, the **Replay** table checks each direction's TLPs against the Data Link Layer's replay rules in section 3.5.2.1 of the PCI Express Base Specification, with a Data Link Layer decoder on both sides.

- The REPLAY_TIMER limit is three times the Ack Transmission Latency Limit for the link's width, the line rate and **Max payload**. At 128 bytes on an x1 link that is 711 symbol times at 2.5 GT/s and 864 at 5.0 GT/s; on an x4 link 219 and 372. The table's summary row for each direction states the limit it used, or that the link width or the line rate is unknown and the timer is not checked, or that the direction has no TLPs.
- The timer starts at the end of a TLP when none is running. It restarts when an Ack or Nak acknowledges some but not all outstanding TLPs, and when the transmitter replays. It stops when every TLP is acknowledged. The limit has a tolerance of +100%, so a TLP still unacknowledged past twice the limit, with no replay since, when the next Ack, Nak or new TLP starts or the trace ends, is flagged: the transmitter ignored the timer's expiry. This needs the trace's timescale.
- The specification adds an adjustment for a receiver in L0s. WaveCrux does not apply it. Instead, time that either side spent outside L0 (L0s, Recovery, and the training states) is not counted, so the check can only be more lenient than the specification, never stricter.
- REPLAY_NUM is a two-bit counter. Each replay counts, and a burst of replayed TLPs is one replay. An Ack or Nak that acknowledges a TLP resets the count. The fourth replay without such forward progress rolls the counter over, and the link has to retrain first, so the table flags a fourth replay, and every fourth after it, that no Recovery state of the transmitting side precedes.
- A TLP sent again after every TLP was acknowledged is a duplicate: it does not start the timer and is not counted as a replay. From WaveCrux Pro 2.1, so is a TLP sent again after an Ack or Nak covered it while newer TLPs wait, unless a Nak is still waiting for its replay: then that TLP starts the replay too early (see below).

From WaveCrux Pro 2.1, each replay is also checked for what started it and for its order, following section 3.5.2.1:

- A replay may start only after a Nak that leaves TLPs unacknowledged, one replay for each such Nak, or once the replay timer has counted at least its limit (the tolerance allows nothing earlier). The timer is timed from the end of the oldest unacknowledged TLP, the last Ack that acknowledged something, or the end of the first TLP of the previous replay. When the timer reached its limit before an Ack restarted it for the TLPs still waiting, that expiry still starts the replay. A Nak or an expiry is used up by the replay that follows it, and forgotten once every TLP is acknowledged. An earlier replay is flagged as **Replay with no Nak and no timer expiry**.
- A replay starts at the oldest unacknowledged TLP. After a Nak, that is the TLP after the Nak's sequence number, counting from 4095 back to 0; a replay that starts at the Nak's own number starts one too early. The rest follow in sequence order; a TLP that an Ack covers while the replay is under way may be skipped. No new TLP may come while a TLP that waited when the replay started still has to be sent again. The table flags **Replay not from the oldest TLP**, **Replay out of order** and **New TLP during a replay**. An Ack during a replay does not end it.
- A TLP whose sequence number is still unacknowledged counts as a replay even when the decoder does not mark it one, as happens after a copy with a bad LCRC.

From WaveCrux Pro 2.1, the table also checks how the receiving side answers, following section 3.5.3.1. Both answers are held to the Ack Transmission Latency Limit the way an Ack is, in L0 time and after a TLP or DLLP already being sent:

- For a TLP the Data Link Layer decoder marks with an LCRC mismatch, the other side must send a Nak within the limit, else **Bad TLP not Naked in time**. The Nak must carry the sequence number of the last TLP that arrived good and in order, normally the bad TLP's number less one, else **Nak names the wrong TLP**. No Ack may cover the bad TLP before its replay arrives, else **Bad TLP acknowledged before its replay**. Once that Nak is due, further bad TLPs need no Nak of their own until the replay arrives. Only LCRC mismatches are checked: a TLP ended by EDB with a wrong LCRC and a receiver error on a serial line are not.
- A duplicate must be answered by an Ack that covers it within the limit (an Ack for a later TLP covers it too), else **Duplicate TLP not Acked in time**, and never by a Nak, else **Duplicate TLP Naked**. The specification also says the receiver drops a duplicate rather than delivering it a second time. That cannot be seen on the link, so the PCIe Link tab does not check it.

The table has a summary row for each direction and a row for each finding, and the summary above the table counts replays and findings.

### Link rules on the ordered sets { #pcie-link-rules }

From WaveCrux 2.1, the **Link rules** table checks what each side's transmitter sends against the ordered-set rules of the PCI Express Base Specification at 2.5 and 5.0 GT/s. It needs a symbol decoder (**PCIe serial line (symbols)** or **PCIe PIPE**) on the side; the rules that count what a side received need both sides. "Received" means what the other side sent at the same moment: both lines are read where the trace was taken, with no time of flight between them.

- **SKP interval** (section 4.2.7): SKP ordered sets 1180 to 1538 symbol times apart, measured from the start of one to the start of the next. Closer than 1180 is flagged as too early. Longer than 1538 without a SKP ordered set, from a SKP or from the start of a burst to the next SKP, an EIOS or electrical idle, is flagged as too late, unless a packet or ordered set was in progress when the SKP fell due and the SKP follows its end: a TLP or DLLP's END, or the end of the TS1, TS2, EIEOS or FTS being sent. SKPs that fell due during the same packet go out back to back, and count as one. The next SKP is scheduled from when the last one fell due, not from when it went out, so after a SKP that waited only a gap longer than 1538 is flagged. A stretch that reaches the end of the trace is flagged only once it is already longer than 1538. This needs the trace's timescale.
- **EIEOS** (sections 4.2.4.3, 4.2.6.4.1 and 4.2.6.4.3): at 5.0 GT/s, an EIEOS before the first TS1 of Recovery.RcvrLock, after every 32 TS1 in Recovery.RcvrLock, and after every 32 TS2 in Recovery.RcvrCfg. When a trace starts in Recovery.RcvrLock, its first TS1 is not judged, because the trace cannot show what came before the decoder's first symbol lock. 32 TS1 followed by Recovery.RcvrCfg is not judged either, because the specification does not settle whether the TS2 that follow continue the count. The TS2 count starts again at each EIEOS and when the first TS2 arrives from the other side, so it needs both sides.
- **TS counts** (sections 4.2.6.2.1, 4.2.6.2.3, 4.2.6.3.5 and 4.2.6.4.3): at least 1024 TS1 sent in Polling.Active before Polling.Configuration. Before leaving Polling.Configuration, Configuration.Complete or Recovery.RcvrCfg for the next state of training, at least 8 TS2 received from the other side and 16 TS2 sent after the first one received. A run of identical ordered sets counts every ordered set in it. A state the trace starts or ends in is not judged, so Polling.Active at the very start of a trace is never judged. Recovery.RcvrCfg on the way to a speed change follows other counts and is not judged here.
- **L0s exit** (section 4.2.6.6.1): at least as many FTS as the N_FTS the other side advertised in its last TS1 or TS2, then exactly one SKP ordered set. With one side bound, or no N_FTS seen from the other side, the FTS count is counted as not judged; the SKP still is.
- **Polarity** (section 4.2.4.4): a line whose differential pair is swapped carries its TS1 and TS2 identifiers inverted, and the decoder shows them as unknown ordered sets with the symbol `0xB5` or `0xBA`. The table shows this as a hint, not a finding: turn on **Invert the line** in that line's **PCIe serial line** decoder.

The table has a summary row for each side and rule, with how many cases it judged and how many it saw but could not judge, and under it a row for each finding with its time. Select a finding and press Enter, or click it, to put the cursor there. The summary above the tables counts findings and hints.

### At 8.0 GT/s { #pcie-link-gen3 }

From WaveCrux 2.1, the analysis reads the 8.0 GT/s (128b/130b) output of the PIPE and Data Link Layer decoders. Bind the PIPE decoder's `rate`, `startblock`, `syncheader` and `datavalid` signals as the decoders' own documentation describes; the rate rows then give the line rate, and **Rate** offers 8.0 GT/s for a trace that carries no `rate` signal. A trace decoded with the decoders' "8.0 GT/s (Gen3) throughout" setting has no rate rows: when a decoder's output holds no rate row but something only an 8.0 GT/s link sends (a TS1 or TS2 with its 8.0 GT/s fields, an SDS, a SKP with its scrambler state, or a framing error), that side is analyzed at 8.0 GT/s from its start, never at 2.5 GT/s. A rate row for 16.0 GT/s, which the decoders do not decode, makes the rate unknown until the next rate row. At 8.0 GT/s a symbol is 8 bits of a 130-bit block, so a symbol time is 1 ns.

- **Equalization.** A TS1 at 8.0 GT/s carries the phase of Recovery.Equalization in its EC field, 0 to 3. TS1 with EC 1, 2 or 3 show Recovery.Equalization in that phase, the States table naming the phase number after the state. EC 0 is also what a port sends in Recovery.RcvrLock, so it shows as Recovery.RcvrLock, except on the Upstream Port right before it moves to phase 1: that stretch is Recovery.Equalization in phase 0, because an Upstream Port reaches phase 1 only from phase 0. When the trace does not say which side is which, EC 0 stays Recovery.RcvrLock. The equalization phases are drawn in a deeper orange than the other Recovery states.
- **Speed changes.** The move to 8.0 GT/s through Recovery.Speed is a speed change, as at 5.0 GT/s. So is the way back to a lower rate: an EIOS in Recovery followed straight by a rate row with another rate is Recovery.Speed even without speed_change set, as after an equalization that did not succeed.
- **What is not checked at 8.0 GT/s.** The numbers these checks need at 8.0 GT/s are in the PCI Express Base Specification 3.0 and later: the Ack Transmission Latency Limit and REPLAY_TIMER tables, the SKP interval (counted in blocks at 8.0 GT/s), the EIEOS cadence, the TS2 counts, the L0s exit (which ends in an EIEOS and SDS there), the lane-to-lane skew tolerance, and the Idle data a port sends before L0. WaveCrux does not judge a trace against a value it cannot cite, so each of these says **Not checked at 8.0 GT/s** instead of a verdict: an Ack row reads "Answered, not checked at 8.0 GT/s", the Limit cell "Not checked at 8.0 GT/s", the replay row "The replay timer is not checked at 8.0 GT/s", and each Link rules row adds "Not checked at 8.0 GT/s: n". An unknown ordered set at 8.0 GT/s is no polarity hint.
- **What is still checked.** The pairing of each TLP with its Ack or Nak (a Nak is still flagged), the order of replays, flow control, packets sent during training and Recovery, and the link width.

### Exporting the analysis as JSON { #pcie-link-json }

From 1.2, **More export options > Export PCIe link analysis for** *decoder* **as JSON…** saves the analysis with that decoder's side as **Side A**, under the **Max payload**, **Rate** and **Link width** set in the PCIe Link tab. The file holds the sides (their decoders, role, Link and Lane numbers, N_FTS and speed changes), the settings, the summary, and every row of the tables (from 2.1, the Link rules table too). From 2.1 it also holds `l0Only`: the trainings checked and each packet-before-L0 finding with its side, packet, state, training start and packet count; the link widths (`linkWidths`, the widths the checks used; `linkWidthConflicts`, each pair the two sides disagreed on; each side's `widths`, and a `width` on every state, Ack/Nak row and replay direction, empty or null where the width is unknown); and every lane-to-lane skew measurement (`laneSkew`, with its offsets, skew and tolerance in femtoseconds, and `result` `within`, `beyond`, `rateUnknown` or `notCheckedAtRate`). From 2.1, what is not checked at 8.0 GT/s carries `notCheckedAtRate` (true on an Ack/Nak row, a count in the summary, on a replay direction, in `l0Only` and on a Link rules row), only where it applies; each side carries `advertisesGen3` and each speed change `highestCommonRate`. From 2.1, a line rate nothing gives carries `rateUnknown` (true on an Ack/Nak row and a replay direction, a count in the summary), and a replay direction with no TLPs `noTlps`, only where they apply. Times are in ticks, and the file states the timescale. Each finding has:

- `kind` (or `outcome` for an Ack/Nak row): a fixed machine name such as `headerOverrun`, `starvation`, `timerIgnored`, `packetBeforeL0`, `skpLate` or `noAck`, so a script never matches translated text. The flow control checks added in 2.1 are `headerBackward`, `dataBackward`, `headerRange`, `dataRange`, `infiniteUpdate`, `initMin` and `tlpEarly`. A Link rules hint has `hint: true`.
- Its times, and its side or direction (`A>B` for TLPs Side A sent).
- `message`, and `detail` where the table has one, as the PCIe Link tab shows them, in the language WaveCrux runs in.
- `section`: the PCI Express Base Specification 2.1 section.
- `rule`: the checker rule ID, when the finding matches one (see [Checker rule IDs](#pcie-rule-ids)).
- From WaveCrux Pro 2.1, for a replay finding that names them: `expectedSeq`, the sequence number the rule expects, and `actualSeq`, the sequence number of the Ack or Nak that answered.

## Enterprise decoders <span class="tier tier-enterprise">Enterprise</span> { #enterprise-decoders }

Enterprise extends the Ethernet front-ends to gigabit DDR signaling and adds offline frame synthesis from packet captures.

| Decoder or tool | What it does |
|---|---|
| <span id="ethernet_rgmii"></span>Ethernet (RGMII) | Reduced GMII at 10/100/1000 Mbit with DDR sampling and a configurable clock-to-data phase delay (TX delay, RX delay, none, or auto-detect). Bind one instance per direction. |
| **Tools → Convert PCAP to VCD…** | Reads a libpcap `.pcap` file and synthesizes a VCD of its Ethernet frames at a chosen physical-layer encoding (MII, RMII, GMII, RGMII or AXIS). |

## Export and extensibility { #export-and-extensibility }

Decoders are not a closed set. You can take a decode back out to other tools, drop in your own decoders, and pull in the wider open-source decoder ecosystem.

- **Ethernet PCAP export <span class="tier tier-pro">Pro</span>**, from the transaction table's export menu, write an active Ethernet decoder's transactions as a libpcap `.pcap` file to open in Wireshark or `tcpdump`.
- <span id="plugins"></span>**User-contributed decoders**: the decoder plugin interface is open and stable. Drop a native decoder plugin into a plugin directory (**Settings → Extensions → Decoder Plugins**) and it appears in the picker alongside the built-in decoders. This is free, on every tier, in the desktop apps. See [Authoring custom decoders](authoring-custom-decoders.md) for the full C ABI, the build-and-install walkthrough, and the C and Rust reference implementations. Ready-made open-source plugins, starting with PCIe PIPE and Data Link Layer decoders, are published in [wavecrux-decoders](https://github.com/Ferrite-Engineering/wavecrux-decoders).
- **Sigrok bridge**: the optional bridge adds 130+ libsigrokdecode community decoders. See [Sigrok bridge](sigrok-bridge.md) for installation and use.

!!! note "Related"

    For deeper analysis built on decoded data, see [Analysis & debug](analysis.md). To reach far beyond the built-in catalog, see the [Sigrok bridge](sigrok-bridge.md).
