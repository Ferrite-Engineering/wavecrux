# Remote waveforms <span class="tier tier-pro">Pro</span>

From WaveCrux 2.1 the desktop app can show a waveform that stays on another machine: a simulation farm, a build server, a lab host. WaveCrux starts a small server on that host over your own `ssh`, the server reads the file where it is, and only what the viewer draws or asks about crosses the network. A dump too large to copy opens in a tab on your laptop, and stays where it is.

This page covers opening a remote waveform, what works on it, and what to do when a connection fails. Installing the server on the host, and the remote command WaveCrux runs there, are on [Installing the remote server](remote-server.md).

!!! info "What you need"

    - WaveCrux Pro on macOS, Windows or Linux.
    - An SSH login to the host that works without typing anything: key authentication, or a shared connection you open once in a terminal (below).
    - The WaveCrux server installed on the host. It runs on Linux x86-64 with glibc 2.28 or later: RHEL, Rocky Linux and AlmaLinux 8 and 9, and newer distributions.

## Opening a remote waveform { #open }

1. Choose **File → Open Remote Waveform…**, or run **Open Remote Waveform…** from the command palette.
2. In **Host**, type `user@host` or an alias from your SSH configuration, or pick one from the list: **Recent** holds the hosts and files you opened before, and **Hosts from SSH config** the `Host` entries of `~/.ssh/config`.
3. In **File**, type the waveform's path on that host (`~` is your home there), or press **Browse…** to walk the host's folders. The browser shows folders and waveform files only.
4. Press **Open**.

The dialog connects while you wait and shows **Connecting to** the host. When the file is open it appears in a new tab and the dialog closes. If the connection fails, the dialog stays open and says what happened and what to do about it (see [When a connection fails](#failures)). **Cancel** stops a connection that has not finished.

WaveCrux remembers the hosts and the last file on each, so the next time the dialog opens with them filled in.

### The remote command { #remote-command }

Under **Remote command** the dialog shows the command WaveCrux runs on the host: `wavecrux-server --stdio` unless you change it. It is saved for that host. Change it when the server is not on the host's `PATH`, or needs a module loaded first, for example:

```text
/opt/wavecrux-server/bin/wavecrux-server --stdio
module load wavecrux && wavecrux-server --stdio
```

The command is the only text the host's shell sees. File paths never appear on a command line; WaveCrux sends them to the server inside the connection.

## Working with a remote tab { #working }

A remote tab works like a local one: add and arrange signals, zoom, pan, measure with cursors, search for values and edges, annotate. The server sends each lane as a summary of what every pixel column shows, at the zoom level you are looking at, so what crosses the network to draw a lane depends on the width of the view, not on how many changes the signal holds. While a part of the view is still arriving, its columns show as busy and the value column shows an ellipsis until the exact value is there.

Protocol decoders, waveform diff, X-trace and the AI assistant run on your machine against the remote file: WaveCrux loads the signals each one needs in full, and keeps them in memory only. A signal with more changes than WaveCrux will load whole is not analysed in part; the decoder, the diff or the trace says so instead.

Nothing from a remote file is written to your disk. Closing the tab releases its memory.

### Connections and the status bar { #status }

WaveCrux keeps one connection per host, shared by every tab on it, and closes it a minute after its last tab closes. While any connection is open, the status bar shows a chip with the host's name (or how many hosts). Click it for **Remote connections**: each host's state, its tabs, the bytes received and sent, how much of the tile cache and the analysis set its tabs use, and the **Connection log**, which holds what `ssh` and the server wrote.

### Sessions and Reconnect { #reconnect }

A restored workspace brings a remote tab back as a banner saying the file is on another host, with **Reconnect**. Nothing connects at launch. Press **Reconnect** to open the file again with the tab's view as it was. If a connection ends while you work (the network drops, the host reboots), the tab says so and offers **Reconnect** the same way.

## Logging in without a prompt { #login }

WaveCrux runs your system's `ssh` (`/usr/bin/ssh` on macOS and Linux, the OpenSSH client that ships with Windows) and never asks for, stores or sends a password, a passphrase or a key. Everything about the login comes from your SSH configuration: keys, agents, jump hosts, `ProxyJump`, aliases. Because there is no terminal to type into, the login has to succeed without a prompt.

- **Key authentication** works everywhere: your public key in `~/.ssh/authorized_keys` on the host, and your key loaded in an agent (`ssh-add`; on Windows, start the **OpenSSH Authentication Agent** service first).
- **A password or a one-time code** (macOS and Linux): log in once in a terminal with the command the failure message shows,

    ```bash
    ssh -o ControlMaster=yes -o ControlPath=~/.ssh/wavecrux-%C -o ControlPersist=8h user@host
    ```

    and WaveCrux uses that connection for the next 8 hours without a prompt. Windows' OpenSSH cannot share a connection this way; use key authentication there.
- **The host key** must be known. Connect once from a terminal (`ssh user@host`), check the key and accept it; WaveCrux never accepts a host key for you.

## When a connection fails { #failures }

The dialog, or a remote tab's banner, says what went wrong:

| What it says | What to do |
|---|---|
| The host key is not known yet, or it changed | Connect once from a terminal, check the key, then try again. |
| The host refused the login | Set up key authentication, or on macOS and Linux open a shared connection with the command shown. **Copy command** puts it on the clipboard. |
| The remote command was not found | Install the server on the host ([Installing the remote server](remote-server.md)), or set its full path under **Remote command**. |
| The host printed text before the server started | A login script prints something for non-interactive shells. Make it quiet when the shell is not interactive (for example, test `[[ $- == *i* ]]` before printing in `~/.bashrc`). |
| The server speaks a different protocol version | Install matching versions of WaveCrux and the server. |
| The connection dropped | Check the network and try again; WaveCrux notices a dead link within about 45 seconds. |
| The host could not open the file | The message gives the server's reason: a wrong path, a file you cannot read there, or a format the server does not read. |

The server reads VCD, FST and GHW files. LXT, LXT2 and FSDB, which WaveCrux converts when it opens them locally, are not read remotely; convert them on the host first.

## Security { #security }

- Nothing listens on a port, on either machine. The connection is your `ssh` session, with your authentication and host keys.
- A host name that starts with `-` or contains spaces or control characters is refused before anything runs, wherever it came from (typed, recent, or a restored session), so a host can never become an `ssh` option.
- The server reads only what your login on the host can read, and writes nothing. It sends no telemetry and checks no licence; the Pro check happens in the desktop app.
- Remote tabs keep every byte they receive in memory. `wavecrux://` links open local files only.
