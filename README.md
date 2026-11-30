# Remote Toolkit

Let Claude Code drive remote servers from any working directory. Mutagen sync for files; SSH/tmux for commands; opt-in Slurm subcommands for HPC clusters.

## How It Works

Local replica directories sync to remote via Mutagen, so CC can use Read/Edit/Write at local-disk speed. Commands run over SSH, with tmux keeping long-running tasks alive. For HPC clusters, opt-in Slurm subcommands wrap `sbatch`/`squeue`/`scancel`.

```
Local Claude Code
  ├── Read/Edit/Write  →  ~/Work/Remote/<host>/<profile>/  ⇄ Mutagen ⇄  <host>:<remote-dir>
  ├── rt exec          →  SSH + tmux                       →  remote shell                ┐ shared FS
  └── rt slurm submit  →  flush; sbatch                    →  Slurm ──────────────────→  compute (H100/H20/...)
```

Profiles are namespaced as `<host-group>/<profile-name>`. One host group can hold multiple profiles (e.g. `fact-cluster/scratch`, `fact-cluster/ako`) sharing a `host.conf`.

## Install

```bash
# 1. Install system dependencies (CC can't sudo — you need to do this)

# Linux (Debian/Ubuntu)
sudo apt install -y tmux sshpass
# Plus Mutagen: https://mutagen.io/documentation/introduction/installation

# macOS (requires Homebrew)
brew install mutagen-io/mutagen/mutagen
brew install tmux
brew install esolitos/ipa/sshpass

# 2. Clone and install
git clone <repo-url>
cd remote-toolkit
./install.sh
```

`install.sh` does the following:
- Symlinks `~/.local/bin/rt` → makes the `rt` command available globally
- Adds `~/.local/bin` to PATH in `~/.bashrc` (or `~/.zshrc`) if not already present
- Creates config directory `~/.config/remote-toolkit/` (configs are user-managed; `rt -p <host>/<profile> init` seeds skeletons on demand)
- Symlinks the repo to `~/.claude/skills/remote/` → installs as a Claude Code SKILL. CC discovers it from the skill list and triggers it whenever the user mentions a remote server, SSH, Slurm, etc.
- Symlinks `commands/remote.md` to `~/.claude/commands/remote.md` → typing `/remote` invokes the SKILL explicitly.

Pass `--copy` instead of the default `--symlink` if you want the install to copy files (so the original clone can be deleted afterward).

Re-running `install.sh` is idempotent. If you previously installed an older version that injected a fragment into `~/.claude/CLAUDE.md`, the installer removes the `<!-- remote-toolkit -->` block automatically.

## Usage

After installing, just tell CC your server info:

> **You:** Connect to root@192.168.1.100 port 22, password xxx, and edit /root/app/config.yaml

CC handles everything: create config → push SSH key → connect → edit the file.

On first connection, CC copies your local SSH public key (`~/.ssh/id_ed25519.pub` or `~/.ssh/id_rsa.pub`) to the remote server's `~/.ssh/authorized_keys` using the password you provide. After that, all connections are passwordless. The password is only used once and is not stored.

**Multiple servers / multiple workspaces:** profiles are `<host-group>/<profile-name>`. Same host group → shared `host.conf` (login info); each profile has its own `<profile>.conf` (remote workspace).

> **You:** Connect to this HPC login node, call the host group `hpc`, profile `train`: user@login.cluster, password xxx, working directory /home/user/train, this cluster uses Slurm

Then refer to it as `hpc/train`:

> **You:** Submit train.sbatch to the queue on hpc/train

> **You:** Disconnect hpc/train

Disconnecting only terminates the sync session. Your local replica at `~/Work/Remote/hpc/train/` is preserved — say "connect hpc/train" to reconnect. To add another workspace on the same cluster (e.g. `hpc/eval`), CC just creates a new `<profile>.conf` under `~/.config/remote-toolkit/hpc/`; the existing `host.conf` is reused.

Use `exec --argv` to pass exact arguments to a program, including arguments with spaces
and empty arguments. The wrapper keeps those arguments out of its process command line,
so `pgrep -f` can search for a literal pattern without matching the wrapper. The remote
needs `base64` to decode the arguments.

```bash
rt -p hpc/train exec --argv bash -c 'printf "%s\n" "$1"' bash 'two words'
```

`rt exec --script` uploads and verifies a local script in a private temporary directory before
running it. The interpreter runs from the configured remote working directory. The script can
read stdin in the foreground. Use `--bg` for a tmux job that returns control after launch.

```bash
rt -p hpc/train exec --no-flush --script ./analyze.py -- python3 'runs/trial A' < input.json
rt -p hpc/train exec --bg --name analyze --script ./analyze.py -- python3 'runs/trial A'
```

Shell strings also travel encoded, which keeps their literal text out of the remote wrapper's
command line. Remotes without `base64` decode via `printf`.

### Verify that files arrived

`rt sync flush` forces a synchronization **cycle**. It does not compare content, and it does not
prove the two sides are equal — confirmed against the real engine, a session with an unresolved
conflict and a session with an ignored path **both flush with exit 0 while the endpoints differ**.
So "flush returned 0" means a cycle completed, not "the remote has my file", and `sleep N` means
even less.

When it matters that a specific file has actually landed — you are about to launch it, submit it,
or copy it into place — assert it:

```bash
rt -p hpc/train verify train.py configs/run.yaml
rt -p hpc/train flush --timeout 60 train.py configs/run.yaml
```

Both commands hash those paths on both sides and wait until they match (default 60s).
`flush` with paths also requests a sync cycle before checking. `0` = equal and
stable, `2` = blocked or unverifiable (bad/ignored path, sync not propagating, no hashing tool),
`3` = still different at the deadline. A `3` means non-arrival; it is **not** a promise that sync
is still working on it.

On non-arrival, `verify` also reports any live Mutagen apply error for the requested file. If
a staging error shows the file exceeds the session's configured cap, `verify` prints both sizes.
For a launch that needs an independent copy, use `rt exec --script` or a digest-verified `rt push`.

### Transfer a file directly

`rt push` uploads a local file; `rt fetch` saves a remote command's output. Both verify SHA-256
before installing the destination atomically; a failed transfer leaves the destination unchanged.
`push` sets modes as `cp` does: a replaced file keeps its mode, a new file takes the local mode
under the remote umask.

```bash
rt -p hpc/train push ./patched.py scripts/patched.py
rt -p hpc/train push --mkdir ./patched.py runs/new/patched.py   # create runs/new/ on the remote
rt -p hpc/train fetch one.csv 'cat /data/runs/one.csv'          # local path first, then a remote command
rt -p hpc/train fetch --detached n.txt 'find runs -name "*.json" | wc -l'   # a slow command, or a link that drops
rt -p hpc/train fetch --no-flush one.csv 'cat /data/runs/one.csv'
rt -p hpc/train fetch --mkdir new/dir/one.csv 'cat /data/runs/one.csv'   # create the local directory too
```

`push` bypasses Mutagen. `fetch` flushes sync first by default; `--no-flush` skips the Mutagen
preflight even when sync is paused or unknown, and runs against the remote files as they stand.
SSH reachability and digest checks still apply. Use this when the remote inputs are already
correct; it does not establish that local edits have arrived. `fetch --timeout N` bounds the wait.
For `fetch --detached`, the timer starts after the job launches and covers status checks, retries,
and downloads. On timeout, a running job can finish and its staged output remains on the remote.

If the remote command fails, `fetch` reports its exit status. Detached fetches also show the
available end of the job log on stderr and give the command to read the full log.

Use `--require-file` to check a producer's completion marker before fetching a run archive.
A missing marker exits 66 before the archive command runs. Repeat the flag for multiple
markers. Use markers that the producer writes after it finishes writing the archived files.

```bash
rt -p hpc/train fetch --require-file runs/trial/done.json trial.tar 'tar -cf - runs/trial'
```

### What does not sync

The local replica is **not** a full copy of the remote directory. Every profile is created with this default ignore set, and files under these paths never cross in either direction:

```
__pycache__/  *.pyc  .venv/  venv/  node_modules/
wandb/  outputs/  checkpoints/  .ipynb_checkpoints/
.triton_cache/  .DS_Store  *.swp
.claude/  CLAUDE.md  HANDOFF.md  HINTS.md  ITERATIONS.md  .local/  *.local.md
```

…plus `.git/` when `MUTAGEN_IGNORE_VCS=1` (the default), plus anything the profile adds via `MUTAGEN_IGNORE`. So a run that writes results into `outputs/` or `checkpoints/` produces **nothing** locally — that is deliberate (those are large), but it means "it didn't sync" is usually "it was never in scope".

**Ignores are frozen when the session is created.** Editing `MUTAGEN_IGNORE` does not change a running session; `rt disconnect && rt connect` applies it. `rt sync status` prints the **live** session's effective ignores and warns when they no longer match what the config would create — read that, not the config file.

### Google Colab runtimes

`rt colab` turns a Google Colab runtime — a disposable VM paid for in compute units — into an
ordinary profile. It drives the official [google-colab-cli](https://github.com/googlecolab/google-colab-cli),
whose `colab ssh --proxy-mode` carries ssh over a WebSocket.

```bash
uv tool install --python 3.12 'google-colab-cli==0.8.0'
colab usage            # once, in a terminal: sign in (prints a link, you paste back a code)
rt colab setup         # ssh key, Include line in ~/.ssh/config, safety canary
rt colab up etl1 --high-mem --hours 6
rt -p colab-etl1/work exec 'nproc'
rt colab down etl1
```

What `rt colab` adds over writing the ssh alias by hand:

- **No runtime is ever created by a reconnect.** The CLI's documented alias form,
  `colab ssh --proxy-mode -s NAME`, creates a billable runtime whenever NAME is missing from its
  local record (by design, so a host works on first connect). Once the CLI notices a runtime is
  gone it drops that record, and the next automatic reconnect opens a new one. rt's alias uses the
  bridge that only connects to an existing runtime, and checks offline before every create that
  the installed CLI still behaves that way.
- **One connection.** A runtime accepted a single ssh connection on the plan measured here (the
  limit depends on the plan), so the alias multiplexes every call over one ControlMaster
  connection. A connection that vanished (sleep, a network drop) leaves the runtime holding the
  slot; rt's next command ends that session through the Colab kernel and reconnects, and
  `rt colab reconnect NAME` does the same on demand.
- **Kept connected while it runs.** Colab takes back a runtime that nothing connects to: four CPU
  runtimes running an rt job were gone about 3 h after their last connection (2026-11-24), and a
  T4 running a GPU job after 20-22 minutes, while one kept connected ran on (2026-11-25). rt leaves
  a keeper on this Mac that keeps the runtime's connection open (an ssh `true` every 5 minutes)
  and holds off the Mac's idle sleep until the runtime goes: a CPU runtime kept this way was still
  up at 3 h 50 min. A closed lid or a network outage of that length still ends it.
- **The runtime releases itself.** A watchdog on the VM calls Colab's release endpoint at the
  deadline (`--hours`, default 4) or after `--idle-minutes` (default 20, and 10 with an
  accelerator) with no rt job, SSH command, or transfer and under half a core of CPU. For newly
  created runtimes, `rt push` and `rt fetch` count as activity during the transfer and restart
  the idle timer when they finish. `rt colab down NAME` releases the runtime at once and confirms
  it has left the account.
- **Other runtimes on the account are left alone.** `rt colab ls` lists them as `not ours`.
- **Always-on host.** Install `rt` and the pinned `colab` CLI on that host under a dedicated
  system account. Sign in to Colab there, run `rt colab setup`, and create and manage new runtimes
  from that account. The keeper runs on the host that created the runtime and survives logout
  from an SSH terminal. Use the host's own credential store and SSH key.
- **Late allocations.** When `colab new` times out, rt checks that request for up to 10 minutes
  and installs a watchdog if it finds the runtime. For the following 48 hours,
  `rt colab ls` can match an otherwise unknown runtime to the earlier request and show it as
  `late allocation`. Release it in Colab's Manage sessions panel.
- **Several runtimes as one set.** `rt colab up etl --count 5` makes etl-1 to etl-5, all or
  nothing; `rt colab exec etl --bg --name JOB 'COMMAND'` runs a command on each with `RT_SHARD`
  and `RT_SHARDS` set; `rt colab down --set etl` releases them all.
- **Google Drive, when asked for.** `--drive`, or `rt colab drive NAME`, mounts the account's
  Drive at `/content/drive`, shared between the runtimes that mount it (a file written on one was
  visible on another 12 s later). Google wants one browser approval per runtime, and the mount
  gives the VM the whole My Drive. rt pushes Drive's queued writes before every release.

Measured with 0.8.0 (CU per hour): standard 2 vCPU, 12 GB, 0.08; `--high-mem` 8 vCPU, 50 GB, 0.26;
`--gpu T4` 1.15; `--gpu L4` (12 vCPU, 52 GB) 1.94; `--tpu v5e1` (24 vCPU, 47 GB; JAX works through rt) 3.09. A100, G4,
H100 and v6e1 were refused through the CLI when tried (2026-11-24, and the three GPUs again on 11-30).
A refusal is per accelerator: on 11-30, with two L4s held by other sessions, an L4 came back 412 (Google
gives no reason) while a T4 came up at once as the account's third GPU runtime — so ask for another card
before concluding the account has no GPU. Each runtime's disk (226-236 GB)
is gone on release, so move results out with `rt fetch` first.

## Things You May Need to Do Manually

| Scenario | Action |
|----------|--------|
| CC reports missing dependencies (Linux) | `sudo apt install -y tmux sshpass` + install Mutagen from mutagen.io |
| CC reports missing dependencies (macOS) | `brew install mutagen-io/mutagen/mutagen tmux esolitos/ipa/sshpass` |
| First time connecting to a server | Tell CC the address, port, and password |
| Non-default SSH port / key | Add a `Host` entry to `~/.ssh/config` so Mutagen sees the same SSH params |
| Sync stuck or out of sync | Tell CC to run `rt sync flush` or `rt disconnect && rt connect` |

Everything else (config creation, SSH key setup, file editing, command execution, background task management, Slurm submission) is handled by CC through the `rt` command.

## Configuration

Config directory: `~/.config/remote-toolkit/`. Two-tier layout grouped by host:

```
~/.config/remote-toolkit/
└── <host-group>/
    ├── host.conf            # shared by all profiles in this host group
    └── <profile>.conf       # one per workspace on that host
```

Profile names must be in `<host>/<profile>` form. Each segment is alphanumeric with single dashes between alphanumerics (no leading/trailing dash, no `--`, no `_` or `.`), max 32 chars — keeps the name unambiguous in Mutagen labels and tmux/Mutagen session names.

Example layout:

| File | Purpose | Local replica |
|------|---------|---------------|
| `fact-cluster/host.conf` | Login + SSH params for fact-cluster | — |
| `fact-cluster/scratch.conf` | Workspace `scratch` on fact-cluster | `~/Work/Remote/fact-cluster/scratch/` |
| `fact-cluster/ako.conf` | Workspace `ako` on fact-cluster | `~/Work/Remote/fact-cluster/ako/` |
| `another-host/host.conf` | Login + SSH for another host | — |

`host.conf` (sourced first):
```bash
REMOTE_HOST="user@hostname"     # or ~/.ssh/config alias — required
SSH_PORT=22                     # optional, default 22
SSH_KEY="$HOME/.ssh/id_ed25519" # optional, default agent
SLURM_ENABLED=1                 # optional, enables `rt slurm *`
```

`<profile>.conf` (sourced second; values override host-level ones):
```bash
REMOTE_DIR="/home/user/project"               # required
# LOCAL_DIR="$HOME/Work/Remote/<host>/<profile>" # default; override only if needed
# MUTAGEN_SYNC_MODE="two-way-safe"
# MUTAGEN_IGNORE_VCS=1
# MUTAGEN_IGNORE=("data/" "*.bin")
#   ^ a Bash array with one pattern per element. Scalar values split on whitespace.
# SLURM_LOG_DIR="$REMOTE_DIR"                  # where slurm-<id>.out lands
```

Reference templates: `host.conf.example` and `profile.conf.example` in the repo. `rt -p <host>/<profile> init` seeds both skeletons in the right place if they don't exist yet.

New and recreated sessions default to `two-way-safe`. Mutagen preserves conflicting files on
both sides and reports them in `rt sync status`. Profiles that set `two-way-resolved` give
the local replica precedence. Mode and ignore changes take effect when the session is created.

## Troubleshooting

| Problem | Solution |
|---------|----------|
| `rt check` says `mutagen: command not found` | Install Mutagen (see Install section) |
| `command not found: timeout` when bounding a remote read | macOS has no `timeout(1)` (it is `gtimeout`, from coreutils). Do not wrap `rt` in it — use `rt exec --timeout SECS`, which implements the bound in pure Bash and exits 124. Piping a failed `timeout` into `head` is especially bad: the pipeline exits 0, so a read that never ran looks like a read that found nothing. |
| `rt exec` says `output is TRUNCATED` (exit **125**, or the transport's own status such as **255**) | The stream ended before the remote command reported finishing, so what arrived is a **prefix**, not the answer. 125 means "no outcome was established"; a transport that failed on its own keeps its own status instead. **Do NOT read this as "the command failed", and do not re-run it blind — the remote process usually SURVIVES the local `ssh` dying** (see the SKILL's `--timeout` note: killing the local `ssh` does not reliably kill the remote side). First establish the remote's actual state — `ps -eo pid,etime,cmd \| grep '[y]our-command'` for the process, and a count of what it produces or consumes for progress — then decide. Re-running blind double-executes, which for anything destructive or non-idempotent is the expensive mistake. For large payloads redirect to a file rather than capturing the stream. |
| A long remote read keeps ending with 0 bytes or `Connection closed by remote host` | The command needs longer than one ssh session lasts on that host. **`rt fetch --detached <local-file> '<command>'`** runs it as a background job on the remote, polls in short calls and copies the output back in pieces, each retried if cut. |
| I stopped a foreground `rt exec` (Ctrl-C, task stop, closed terminal) — is the remote command dead? | **No.** The stop kills only the local `ssh`; the remote command keeps running as an orphan. `rt exec` now says so at that moment (exit 128+signal, the received output marked as a PREFIX) and has no kill plumbing by design — `--bg` is the one stoppable lane (`rt logs` names the tmux session to kill); otherwise `pgrep`/`kill` it on the host. |
| `rt status --all` shows `⚠ LOCAL/REMOTE sync root ABSENT (<dir>)` | The directory that session synchronises no longer exists on that endpoint — the precondition for a wholesale propagation in either direction (the deletion onto the replica, or the replica back onto the remote). rt reports it and changes nothing about what Mutagen does next; establish which side is authoritative before the next cycle (`disconnect` keeps the local replica; `mutagen sync reset` reconciles). `(remote root not established)` means the host did not answer, which is not evidence of absence. |
| A long remote command's progress "stopped" | Check the RIGHT signal before concluding anything. Coarse counters lie: `rm -rf` is depth-first, so a top-level entry disappears only when its whole subtree is gone and the entry count can sit unchanged for hours while the delete runs fine. Count leaves (`find <path> \| wc -l`) twice, minutes apart. And do not read mtimes through `ls --time-style=...` in an `awk`-parsed pipeline — the flag moves the columns, so a positional `$6`/`$7` silently reports a different field. |
| A large `rt exec` payload came back cut off, and the call exited 0 | **Use `rt fetch`, not `exec`.** Neither `rt` nor `ssh` caps the payload, so a cut at ~100 KB is in whatever *captures* rt's stdout, and a pipeline throws rt's exit status away — which is why every one of the four measured callers was deaf to the 125. `rt fetch <local> '<remote-command>'` digests the payload on the remote, verifies what arrived, and renames into place only on a match; on any failure the destination is **not written**. `exec`'s size line and 125 remain as diagnostics. |
| A file "deployed" to the remote but is 0 bytes / truncated | **Use `rt push <local> <remote>`, never `base64 \| rt exec 'base64 -d > f'`** — that pipeline delivered an empty stdin stream 2 of 3 times, `base64 -d` exited 0 on zero bytes, and a GPU evaluation was consumed running an empty script. `push` digests locally, has the remote digest what it received, and installs atomically only on a match. |
| A remote file went EMPTY right after reading it | **Never redirect into a path inside the synced tree**: `rt exec -- 'cat results/X.csv' > results/X.csv` destroys the remote original — the shell truncates the LOCAL target first, and the bidirectional sync propagates the empty file to the remote before the `cat` reads it. Redirect to a scratch path outside the tree, or just let the sync bring the file down (there is no `rt pull`; the sync is continuous). |
| A cleanup keeps un-doing itself / GBs reappear locally | **Data that is not part of the working tree does not belong inside `LOCAL_DIR`.** An ignore list protects the paths you named, and a rename creates a path you did not name (a corpus parked as `results/.X_OLD` matched no ignore and synced 1.78 GB back). Park fallbacks/archives OUTSIDE the synced root; when removing a synced dir, remove on the remote first — the sync is bidirectional, and deleting locally first propagates INTO the copy you were trying to keep. |
| `rt fetch`/`rt push` exits **3** | **Digest mismatch** — the payload was cut or altered in transit. The destination was not written and the incoming file was removed. Distinct from exit **2**, `unverifiable`, which means one side has no `sha256sum`/`shasum` and nothing was established either way. |
| SSH connection failed | Check network: `ssh -p PORT user@host "echo ok"` |
| `rt status` shows `sync=offline` | `rt sync flush` to retry; check network; verify `~/.ssh/config` matches the `host.conf`'s SSH params |
| `rt status` shows `sync=erroring` | Mutagen has a live error and is syncing **nothing** (the error is printed beside the state). `rt connect` cannot recover it — it is not paused, so there is nothing to resume. Fix the cause (usually a heavy dir missing from `MUTAGEN_IGNORE`, or raise `MUTAGEN_MAX_ENTRY_COUNT`), then **recreate**: `rt disconnect && rt connect`. Editing `MUTAGEN_IGNORE` alone does nothing — ignores apply only at session-create time. |
| `rt status` shows `sync=halted` | A Mutagen **safety brake**: a root was emptied, deleted, or changed type. Do *not* recreate the session to clear it — that decides which side's contents win. See the one-sided-root-emptying row below. |
| `rt status` shows `sync=unknown` | The daemon could not be asked, answered ambiguously (two sessions on one profile's labels), or reported a status verb this `rt` does not recognise. Nothing is claimed about the session either way. `mutagen daemon start`; if it persists, `rt` may be older than your Mutagen. |
| Mutagen connects but files don't sync | `rt sync status` for details; check `MUTAGEN_IGNORE` patterns |
| Slurm subcommands say "not enabled" | Set `SLURM_ENABLED=1` in `host.conf` (or override in the profile config) |
| `rt slurm submit` ran old code | Sync may not have flushed; check `rt sync status` and re-run |
| Mutagen halts with "one-sided root emptying" after you bulk-deleted files on one side | Safety feature: prevents accidental wipe via deletion propagation. Recover with `mutagen sync reset --label-selector="rt-host=<host>,rt-profile=<profile>"`, or `rm` the corresponding files on the other side too. |
