# Installing the remote server <span class="tier tier-pro">Pro</span>

[Remote waveforms](remote-waveforms.md) need the WaveCrux server on the host that holds the files. From WaveCrux 2.1 it is published with each release, beside the desktop downloads and with its checksums in the release's `SHA256SUMS`, as two Linux files carrying the same version as the desktop app:

| File | For |
|---|---|
| `wavecrux-server-<version>-1.x86_64.rpm` | RHEL, Rocky Linux and AlmaLinux 8 and 9 (and other RPM distributions), installed by an administrator. |
| `wavecrux-server-<version>-linux-x64.tar.gz` | Any Linux x86-64 with glibc 2.28 or later, unpacked by an administrator or into your own home directory. |

Both hold the same server: a headless program that reads VCD, FST and GHW files and answers the desktop app over the `ssh` session the app opens. It listens on no port, writes no file, sends no telemetry and checks no license (the Pro check happens in the desktop app). It runs as the user who logged in, so it reads exactly the files that login can read.

Install the same version of the server as the desktop app that uses it. A server of a different protocol version is refused with a message that says so.

## With the RPM { #rpm }

```bash
sudo dnf install ./wavecrux-server-2.1.0-1.x86_64.rpm
```

The package installs the server under `/opt/wavecrux-server` and links `/usr/bin/wavecrux-server` to it, so the desktop app's default remote command, `wavecrux-server --stdio`, works for every user with no further setup. Its dependencies are the C runtime libraries a stock installation already has. Upgrade by installing the next version the same way; remove it with `sudo dnf remove wavecrux-server`.

## With the tar.gz { #tarball }

System-wide:

```bash
sudo mkdir -p /opt/wavecrux-server
sudo tar -xzf wavecrux-server-2.1.0-linux-x64.tar.gz -C /opt/wavecrux-server
sudo ln -s /opt/wavecrux-server/bin/wavecrux-server /usr/local/bin/wavecrux-server
```

The archive unpacks into `bin/`, `libexec/` and `lib/`; keep the three together. `bin/wavecrux-server` finds the rest through links, so a link to it from any directory on the `PATH` is enough.

Without administrator rights, unpack it into your home directory instead, for example `~/opt/wavecrux-server`, and either put its `bin/` on the `PATH` of non-interactive shells or give its full path as the remote command (below).

## Checking the installation { #check }

From the machine that runs the desktop app:

```bash
ssh -T -o BatchMode=yes user@host wavecrux-server --stdio
```

It should print `WCXB` followed by a few unprintable bytes and then wait. Press ++ctrl+c++ to end it. If it prints anything before `WCXB`, or the login is refused, or the command is not found, the desktop app will meet the same problem; [When a connection fails](remote-waveforms.md#failures) says what to do about each.

`wavecrux-server --help` on the host lists its options.

## The remote command { #remote-command }

The desktop app starts the server by running one command on the host through `ssh`. It is `wavecrux-server --stdio` unless you change it under **Remote command** in the **Open Remote Waveform** dialog, where it is saved per host. Set it when:

- the server is not on the `PATH` of a non-interactive login (many sites set up `PATH` only for interactive shells): give the full path, for example `/home/me/opt/wavecrux-server/bin/wavecrux-server --stdio`;
- the host uses environment modules: `module load wavecrux && wavecrux-server --stdio`;
- the server should keep more or less of the file in memory between requests: add `--memory-budget-mb <MiB>` (the default is 1024). The server holds whole signals it has read within that budget, so repeated views and analyses answer sooner.

The command must start the server with `--stdio` and must not print anything else on standard output first; messages on standard error are fine and show in the connection log.

## What the server needs from the host { #requirements }

- Linux on x86-64 with glibc 2.28 or later. The server is built on Rocky Linux 8, and both packages are installed and spoken to on stock Rocky Linux 8 and 9 whenever their build changes.
- No other packages, no running service, no open port, no root access at run time.
- Memory: the budget above, plus what a file's index takes when it opens. For an FST this grows with the length of the simulation; the server's log line at open reports it (`open FST in <time>, resident memory +<size>`), and the desktop app shows that log under **Remote connections**.
- `sshd` as you already run it. The server works with any authentication your site uses, because the desktop app logs in with the user's own `ssh` and its configuration.
