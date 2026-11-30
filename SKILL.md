---
name: remote
description: Remote Toolkit — drives remote servers via Mutagen file sync + SSH through the `rt` CLI; multi-server profiles, Slurm submission/monitoring on HPC hosts, tmux-backed background commands. Trigger on any mention of a remote server, SSH target, HPC cluster, GPU box, Google Colab runtimes or compute units (`rt colab`), `rt`, file sync to/from a remote machine, Slurm jobs (submit/queue/logs/cancel), `.sbatch` files, profile setup, or running/moving/deploying something on a remote — even without the words "rt"/"remote toolkit". On the first triggering prompt run `rt status --all` to enumerate profiles before assuming one.
---

# Remote Toolkit — Full Guide for Claude Code

Drive remote servers via the `rt` command. Files sync via Mutagen; commands run via SSH/tmux; HPC clusters get optional Slurm subcommands.

Config directory: `~/.config/remote-toolkit/`

**First action when this skill triggers:** run `rt status --all` to see which profiles are configured. If multiple profiles exist and the user's intent doesn't pin down a target, ask which to use before doing anything else.

## Prerequisites

Installing these tools needs admin rights, so you cannot install them yourself.

Run `rt check` to verify dependencies. If anything is missing, stop and give the user the commands:

Linux (Debian/Ubuntu):
```
sudo apt install -y tmux sshpass
# Mutagen: see https://mutagen.io/documentation/introduction/installation
```

macOS (requires Homebrew):
```
brew install mutagen-io/mutagen/mutagen
brew install tmux
brew install esolitos/ipa/sshpass
```

After install, run `rt check` again.

## First-Time Server Connection

When the user provides server info (e.g., `ssh user@host -p PORT`, password `xxx`):

### 1. Check dependencies
```bash
rt check
```

### 2. Create config

Profiles are namespaced under host groups: `<host-group>/<profile>` (e.g., `fact-cluster/scratch`). Each host group has one shared `host.conf` (login info) plus one `<profile>.conf` per workspace.

Layout under `~/.config/remote-toolkit/`:
```
fact-cluster/
  host.conf       Host-level (REMOTE_HOST, SSH_PORT, SLURM_ENABLED)
  scratch.conf    Profile-level (REMOTE_DIR, optional LOCAL_DIR)
  ako.conf        Another profile under the same host
```

Use Write to create them. Example for a new HPC host:

`~/.config/remote-toolkit/fact-cluster/host.conf`:
```
REMOTE_HOST="user@login.cluster"
SSH_PORT=22
SLURM_ENABLED=1
```

`~/.config/remote-toolkit/fact-cluster/scratch.conf`:
```
REMOTE_DIR="/home/user/scratch"
# LOCAL_DIR defaults to ~/Work/Remote/fact-cluster/scratch — override only if needed
```

Profile names must be in `<host>/<profile>` form (no bare-name fallback). Each segment is alphanumeric with single dashes between alphanumerics (no leading/trailing dash, no `--`, no `_` or `.`), max 32 chars — keeps the name unambiguous when `--` separates segments in the Mutagen session name and `_` separates them in tmux session names.

**A session-less profile cannot create its own `REMOTE_DIR`.** Mutagen creates a synced profile's root on its first sync, but a profile that is never `connect`ed has no such step: every `exec` and `fetch` form starts with `cd REMOTE_DIR`, and `push` creates a parent directory only when asked (`--mkdir`), so a missing root fails before the payload runs. Create it once from another profile on the same host — `rt -p <host>/<other> exec --no-flush 'mkdir -p <REMOTE_DIR>'` — or with a plain `ssh` to `REMOTE_HOST`.

#### One host, several storage backends

A host group is a *login*, not a filesystem. If the same host mounts more than one storage backend (two network filesystems, a fast scratch tier plus bulk storage, two regions of the same cluster), give each backend **its own profile** — one profile is one `REMOTE_DIR`, and that is the whole mechanism. Suggested naming: `<project>` for the default backend and `<project>-<backend>` for the other, e.g.

```
fact-cluster/myproj        REMOTE_DIR="/mnt/fsA/user/myproj"
fact-cluster/myproj-alt    REMOTE_DIR="/mnt/fsB/user/myproj"
```

Two non-obvious rules when a project moves between backends:

- **Editing `REMOTE_DIR` does NOT retarget a live profile.** `connect` is idempotent: it finds the existing session and resumes/flushes it, so the edit silently has no effect and you keep syncing to the old root. Moving = create the new profile, verify it round-trips, then retire the old one (`disconnect`, archive its `.conf`). This also makes the move reversible.
- **Never point two profiles at one `LOCAL_DIR`.** `LOCAL_DIR` is derived from the profile name, so distinct names are safe automatically — do not override it to "share" one replica between two backends. Two sessions reconciling the same directory will fight, and a delete on one side propagates through both.

Which backend a project belongs on is a data-locality question, not a tidiness one: measure it. Bulk sequential reads are what differ between backends; small-file/metadata work often does not. If a run reads only a few hundred MB, moving it buys nothing.

For non-default SSH_PORT or SSH_KEY, **also add a Host entry to `~/.ssh/config`** so Mutagen finds the right SSH parameters (Mutagen reads ssh config, not host.conf):
```
Host login.cluster
    Port 2222
    IdentityFile ~/.ssh/cluster_key
```

### 3. Push SSH key (one-time)
```bash
rt -p fact-cluster/scratch setup-key --password 'password'
```
(Once pushed for one profile in a host group, all profiles in that group share the key.)

### 4. Connect
```bash
rt -p fact-cluster/scratch connect
```

`connect` starts the Mutagen daemon (if needed) and creates a sync session named `rt-<host>--<profile>` (e.g., `rt-fact-cluster--scratch`). Initial scan happens in the background; `rt status` shows progress.

## Daily Usage

`rt <command> --help` (or `rt help <command>`) prints that command's options; `-p HOST/PROFILE` may
come before or after the command, and `rt flush` is `rt sync flush`.

### Connection Management

```bash
rt status              # Sync + SSH state for current profile
rt status --all        # All profiles
rt connect             # Idempotent — resumes if paused, flushes if already connected
rt disconnect          # Terminates sync; preserves local files AND leaves background jobs running
rt disconnect --kill-jobs   # ... and stop them too (flushes first, so their output comes back)
```

### File Operations

The local replica directory defaults to `~/Work/Remote/<host>/<profile>/` (override via `LOCAL_DIR` in the profile config). Above that, host-group dirs `~/Work/Remote/<host>/` may carry a git-tracked `CLAUDE.md` and shared `templates/` (selectively un-ignored in `.gitignore`).

These are **regular local directories**, not network mounts. Read / Edit / Write at full local-disk speed:
- `Read ~/Work/Remote/fact-cluster/scratch/src/main.py`
- `Edit ~/Work/Remote/fact-cluster/ako/train.py`

Mutagen syncs changes to and from the remote in the background (typically < 1s for small files). Use `rt sync flush` to force reconciliation; `rt sync status` for diagnostics.

#### Before you launch anything from a file you just edited: `rt verify`

**A returned flush does NOT mean the two sides are equal, and nothing about a flush ever claimed it did.** `mutagen sync flush` forces a synchronization *cycle*; it does not compare content. Confirmed against the real engine: a session with an unresolved conflict, and a path under an ignore rule, **both flush with exit 0 while the endpoints differ**. `rt sync flush` returning 0 therefore means "a cycle completed", not "the remote has your file".

This is not academic. A patched launcher was staged, waited on with a fixed `sleep 10`, and the still-stale remote copy was copied into place; `bash -n` passed because the *old* file is also valid shell, so the run started, died instantly on an unknown case, and held 8 GPUs idle for ~25 minutes.

`rt verify` is the assertion that a flush is not:

```bash
rt -p fact-cluster/train verify train.py configs/run.yaml     # waits (default 60s) until they match
rt -p fact-cluster/train verify --timeout 5 --interval 1 launch.sh
rt -p fact-cluster/train flush --timeout 60 train.py configs/run.yaml
```

Both commands hash each path on both sides and recheck the local hashes to catch edits during the check. `flush` with paths requests a sync cycle before verifying. The path checks use these exit codes:

| rc | meaning |
|---|---|
| 0 | equality **observed**, and stable across the check |
| 2 | **blocked or unverifiable** — bad/absent/ignored path, a symlink or directory, no sync session, sync not propagating, or no sha256 tool on either side. Waiting cannot help. |
| 3 | the deadline elapsed and the sides still differ. **Non-arrival — not evidence that sync is still working on it.** |

Rules it enforces, each because the alternative is a false "arrived":
- Paths are **relative to the profile root**, regular files only. Directories and symlinks are refused rather than guessed at.
- A path matching the **live session's ignore rules** is refused immediately: it can never arrive by syncing, so waiting for it waits forever. The matcher covers the pattern shapes `rt` itself generates — `dir/`, `*.ext`, and a bare name — not Mutagen's full grammar, so a **non-match claims nothing** (an unexplained difference is reported as "not equal by the deadline", never as "still converging"), and it **declines to answer at all** if the live rules contain a negation (`!pattern`), whose resolution needs Mutagen's real ordering. It also does not know about root-relative patterns or the separate VCS-ignore setting, so `.git/config` is not recognised as blocked.
- A path is refused if **any component** of it passes through a symlink, not just the last one — an intermediate symlink can leave the profile root entirely, and certifying a file neither endpoint syncs is worse than refusing to answer.
- A missing hashing tool is **unverifiable**, never a mismatch and never an arrival.

Use it before `cp`-ing a staged file into place, before `rt slurm submit`, and before any `exec --bg` that launches code you just edited.

#### What does NOT sync — read this before looking for a result that never arrived

**Sync is not the whole directory.** Every profile is created with this default ignore set, and a file under any of these paths never becomes part of the local replica in either direction:

```
__pycache__/  *.pyc  .venv/  venv/  node_modules/
wandb/  outputs/  checkpoints/  .ipynb_checkpoints/
.triton_cache/  .DS_Store  *.swp
.claude/  CLAUDE.md  HANDOFF.md  HINTS.md  ITERATIONS.md  .local/  *.local.md
```

Plus `.git/` when `MUTAGEN_IGNORE_VCS=1` (the default), plus whatever the profile adds in `MUTAGEN_IGNORE`.

**`MUTAGEN_IGNORE` is a Bash array with one pattern per element**. For example, `MUTAGEN_IGNORE=("data/" "*.pt")`. A
space-separated string (`MUTAGEN_IGNORE="data/ jobs/"`) is split on whitespace when a session is created. A session
created from the string form by an older `rt` can still carry it as one pattern containing spaces and leave the
intended paths included. `rt sync status` names a legacy combined rule when its parts match the current config.
Recreate that session during a quiet period with `rt disconnect && rt connect`.

If another user on the remote needs access, set profile options such as
`MUTAGEN_REMOTE_FILE_MODE=0640` and `MUTAGEN_REMOTE_DIRECTORY_MODE=0750`.
These octal defaults apply on the remote when the sync session is created.
Mutagen carries executable permissions from the source file.

Three consequences that have each cost time:

1. **A training run writing to `outputs/` or `checkpoints/` produces nothing locally.** That is by design — those are large — but it means the local replica is *not* a copy of the remote, and "it did not sync" is usually "it was never in scope". Write results you want back to a path outside the ignore set, or fetch them explicitly with `rt exec 'cat …'`.
2. **Ignores are frozen when the session is created.** Editing `MUTAGEN_IGNORE` does nothing to a running session. Run `rt disconnect && rt connect` during a quiet period to apply the new rules. New sessions default to **`two-way-safe`**, so conflicting versions stay on their respective endpoints. `rt sync status` shows the live ignores and conflicts. An explicit `MUTAGEN_SYNC_MODE=two-way-resolved` gives the local replica precedence, including during recreation. Use `rt verify` to confirm the files a job needs before launch.
3. **A growing ignore list is a smell.** It usually means a sync bucket is being used as storage. Prune the bucket instead; see *Sync timing & the flush wedge* below.

### Remote Command Execution

Short commands (< 30 seconds) — auto-flushes sync first:
```bash
rt -p fact-cluster/scratch exec "pwd"
rt -p fact-cluster/scratch exec "nvidia-smi"
rt -p fact-cluster/scratch exec --no-flush "ls"          # skip flush for fast iteration
rt -p fact-cluster/scratch exec --timeout 30 "cat big.log"   # bound the wait
rt -p fact-cluster/scratch exec --argv bash -c 'printf "%s\n" "$1"' bash 'two words'
```

Use `--argv` for exact program arguments, including empty ones or strings containing spaces.
The remote needs `base64` to decode `--argv`. Foreground shell strings also travel encoded and
can use POSIX `printf` on hosts without `base64`. This keeps the text of a literal `pgrep -f`
search out of the wrapper process.

For a local script that can run from stdin, stream it to the remote interpreter. This works
with session-less profiles and read-only project directories.

```bash
rt -p host/work exec --no-flush --argv python3 - --input 'runs/trial A' < ./analyze.py
rt -p host/work exec --no-flush --argv sh -s -- 'runs/trial A' < ./analyze.sh
```

If the script needs a file path or its own stdin, stage a verified copy with `--script`. The
copy lives outside the project directory and is removed when the remote shell finishes. Only
the named script is copied. The interpreter runs from the profile's working directory.

```bash
rt -p host/work exec --no-flush --script ./analyze.py -- python3 'runs/trial A' < input.json
rt -p host/work exec --no-flush --bg --name analyze --script ./analyze.py -- python3 'runs/trial A'
```

**To bound a read, use `--timeout`, never `timeout(1)`.** macOS has no `timeout` — it is `gtimeout`, from coreutils, and usually not installed — so `timeout 30 rt … exec …` dies with `command not found: timeout` **without running the command at all**. Written as `timeout 30 rt … exec … | head -3` it is worse: the pipeline still exits 0 because `head` succeeded, so a read that never happened is indistinguishable from a successful read that returned nothing. `rt exec --timeout SECS` implements the bound inside `rt` in pure Bash, needs no GNU binary, and exits **124** (timeout(1)'s conventional code) when it elapses.

The bound is on the **wait**, not on the work: `rt` kills the local `ssh`, which does not reliably kill the remote process. It says so when it fires. If you need the remote side to stop too, run it with `--bg` and kill the tmux session.

To capture machine-readable output, write stdout to the data file and stderr to a separate log.
SSH host-key notices and `rt` diagnostics go to stderr.

**A large `exec` payload can be cut, and `rt` can report only the half it can see.** A stream carries no statement about its own completeness (a multi-file pull through one `exec` once returned 1 of 7 files with exit 0). Two things make that checkable:

- The remote command is followed by a **trailer** the remote shell writes after it exits. If the stream ends without it, `exec` prints `output is TRUNCATED` and exits **125** — "no outcome established", beside the 124 already used for the bound. A real transport status is never replaced by 125; a genuine `ssh` failure keeps its own.
- A complete payload at or above **64 KiB** reports its size (`exec delivered N bytes of stdout, complete`). Below that, nothing is printed. Tune with `RT_EXEC_REPORT_BYTES`.

**That size line is the part you have to act on.** `rt` does not cap the payload and neither does `ssh`, so a cut at ~100 KB happens in whatever *captures* rt's stdout — an agent's tool-output limit, a harness buffer — which `rt` cannot detect and cannot prevent. Compare the reported number against what you actually hold. And note that piping `rt exec` into anything discards `rt`'s exit status entirely — the pipeline reports the last command's — so a `TRUNCATED` exit is invisible to `rt … exec 'cat f' | grep …`.

## Moving a payload: `rt fetch` and `rt push`, never a pipe

**For anything you would be upset to receive half of, do not use `exec` at all.** Use these:

```bash
rt -p host/proj fetch runs.tar 'cd /data/runs && tar cf - *.csv'   # generated payload
rt -p host/proj fetch one.csv  'cat /data/runs/one.csv'            # an existing file
rt -p host/proj fetch --no-flush one.csv 'cat /data/runs/one.csv'  # use remote files as they stand
rt -p host/proj push ./patched.py scripts/patched.py               # local -> remote
rt -p host/proj push --mkdir ./patched.py runs/new/patched.py      # ... creating runs/new/ there
rt -p host/proj fetch --mkdir new/dir/one.csv 'cat /data/one.csv'  # ... creating new/dir/ here
rt -p host/proj fetch --detached counts.txt 'find runs -name done.json | wc -l'   # slow command, or a link that drops
```

`fetch` takes the local path to write first and a remote *command* second (`'cat <file>'`, never a
bare remote path), and its own options go before both. `push` sends one file per call: its second
argument is the remote destination, a directory travels as a tarball, and a missing remote parent
needs `--mkdir`.

`fetch` flushes sync before running its remote command by default. Use `--no-flush` when the
remote files are already the intended inputs: it skips the Mutagen preflight, including paused
or unknown sync state, while retaining SSH reachability and SHA-256 verification. It does not
establish that local edits have arrived. `push` already bypasses Mutagen and needs no flag.
`push` sets modes as `cp` does: a replaced file keeps its own mode, and a new file takes the
local file's mode under the remote umask, so an executable stays executable.

**A read that outlasts the connection: `fetch --detached`.** A foreground `exec` or `fetch` is one
ssh session. When the command walks thousands of files on a slow filesystem, or the host closes
sessions after a minute, the session ends first: 0 bytes, "Connection closed by remote host", exit
125 or 255. `fetch --detached` runs the command as a background job on the remote (it shows in
`rt logs`), asks in short calls whether it has finished, and copies its output back in pieces,
asking again for a piece that was cut. `--timeout` starts after launch and bounds polling,
retries, and downloads. On timeout, the job can finish and its staged output stays on the remote.
A stop from this side asks the remote to kill the job.

The remote stages the payload, digests it **there**, streams it, and reports the digest in the
trailer; `rt` digests what actually arrived and renames into place **only on a match**. So a cut
anywhere — remote, transport, or rt's own stdout — is a digest mismatch, and the destination is
never a partial file. `push` is the same discipline in the other direction and exists because
`base64 < local | rt exec 'base64 -d > remote'` delivered an **empty** stdin stream 2 of 3 times:
`base64 -d` succeeded on zero bytes, a 0-byte script "deployed" cleanly, and a GPU evaluation was
consumed running `python3 <empty file>` at rc=0.

| exit | meaning |
|---|---|
| **0** | delivered and verified; the digest is printed |
| **2** | **unverifiable** — no `sha256sum`/`shasum` on one side. Not a mismatch; investigate the host |
| **3** | **digest mismatch** — the payload was cut or altered. Investigate the transfer |
| **124** | the `--timeout` bound fired |
| **125** | no outcome established — the stream ended before the remote reported finishing |
| other | the remote command's own status |

**On every non-zero path the destination is not written and the incoming file is removed**, so a
partial payload can never be picked up later by a glob and read as an artifact. A payload from a
command that exited non-zero is not installed either, whatever its digest says.

Two bounds worth knowing: the payload is staged on the **remote**, so it needs free space there
for one copy — that is the price of digesting before sending, which is the only ordering in which
the digest describes what the remote meant to send. And `fetch`'s destination temp is a **sibling**
of the destination, so the final rename stays within one filesystem.

Long commands (builds, training daemons, services):
```bash
rt -p fact-cluster/scratch exec --bg --name build "make all"
rt -p fact-cluster/ako exec --bg --name train "python3 train.py"
```

A `--name` is a launch id: if a job of that name is running or already ran, nothing starts and
`rt` exits 3 saying which. So a retry, or a fresh session that lost track, can re-issue the same
launch safely; record the name in the project's notes, and use a new name to run it again.

`--bg` checks the session before reporting it: after `tmux new-session` it confirms that the
session or its log exists, and exits non-zero naming the job when neither is there, so a
"Background job started" line has been checked. The payload travels base64-encoded into
`~/.rt_logs/<session>.sh` and runs exactly as written — variables, `$(...)` and nested quotes
arrive unexpanded. What the check still catches is a payload that does not parse (`bash -n` it)
or a failed decode/tmux step on the host.

Check background tasks:
```bash
rt -p fact-cluster/scratch logs                                   # list bg jobs for this profile
rt -p fact-cluster/ako logs rt_fact-cluster_ako_bg_train          # show specific output
rt -p fact-cluster/ako logs rt_fact-cluster_ako_bg_train -f       # follow (tail -f)
```

The working directory for `rt exec` is `REMOTE_DIR`, which mirrors the local `~/Work/Remote/<host>/<profile>/` replica.

## Slurm (HPC) Workflows

Available when `SLURM_ENABLED=1` is set in `host.conf` or the profile config. Sync flush is automatic before submit.

`SLURM_SBATCH_ARGS` (host.conf for cluster-wide policy, profile config to override) injects standing sbatch args before every submit — e.g. fact-cluster carries `"--no-requeue --exclude=ultimate-law,einstein"`. The submit line echoes the merged args, and explicit `-- ...` args come after the defaults, so they override (sbatch last-wins).

```bash
rt -p fact-cluster/scratch slurm submit train.sbatch                       # cd && sbatch train.sbatch
rt -p fact-cluster/scratch slurm submit train.sbatch -- --time=04:00:00    # extra args after `--`
rt -p fact-cluster/scratch slurm queue                                      # squeue -u $USER
rt -p fact-cluster/scratch slurm queue --all                                # squeue (whole cluster)
rt -p fact-cluster/scratch slurm logs                                       # list recent submissions
rt -p fact-cluster/scratch slurm logs 12345                                 # cat slurm-12345.out
rt -p fact-cluster/scratch slurm logs 12345 -f                              # tail -f
rt -p fact-cluster/scratch slurm logs 12345 --err                           # show .err instead
rt -p fact-cluster/scratch slurm cancel 12345                               # scancel 12345
```

`rt` does not generate sbatch scripts — write your own `*.sbatch` under the profile's local replica and submit by path.

## Google Colab runtimes (`rt colab`)

A Colab runtime is a disposable VM billed in compute units (CU) from the account's balance. `rt colab up` creates one and makes it an ordinary profile, `colab-<name>/work`, so `exec`, `exec --bg`, `logs`, `push` and `fetch` work on it as on any host. Good for CPU work that fits a throwaway machine: data processing, builds, evaluations that are not timed, several workers in parallel. Not for benchmarks that need stable timing (shared VMs, the CPU model varies) and not for anything that must outlive the runtime's disk.

Measured 2026-11-23/24 (google-colab-cli 0.8.0):

| shape | flag | CPU | RAM | accelerator | disk | CU/hour |
|---|---|---|---|---|---|---|
| standard | (none) | 2 vCPU | 12 GB | — | 226 GB | 0.08 |
| high-RAM | `--high-mem` | 8 vCPU | 50 GB | — | 226 GB | 0.26 |
| T4 | `--gpu T4` | 2 vCPU | 12 GB | Tesla T4, 15 GB | 236 GB | 1.15 |
| L4 | `--gpu L4` | 12 vCPU | 52 GB | L4, 22 GB | 236 GB | 1.94 |
| TPU v5e | `--tpu v5e1` | 24 vCPU | 47 GB | one v5e chip | 226 GB | 3.09 |

All run Ubuntu 24.04 and Python 3.13 with gcc, git, tmux, rsync and curl. Over rt's ssh, CUDA works on T4 and L4 (PyTorch 2.14, CUDA 13.0), and JAX on the TPU: rt hands every command the TPU settings Colab gives its notebook kernel. The TPU serves one process at a time, so while a notebook kernel (or `colab exec`) holds it, an rt job gets "The TPU is already in use", and the other way round. A100, G4, H100 and v6e1 were refused through the CLI on 2026-11-24 (HTTP 503; v6e1 timed out), as others had reported the day before (google-colab-cli#273), and the same three again on 11-30. **A refusal is per accelerator, not an account that is out of GPUs**: on 11-30, with two L4s held by other sessions, every L4 request came back 412 (Google says only "that's an error") while a T4 came up at once as the account's third GPU runtime. So when one card is refused, ask for another before concluding there is no GPU — and name your own runtime instead of adding to someone's set. Accelerators cost many times a CPU runtime, so never start one without the user's go-ahead.

**Late allocations.** After a timeout, `up` queries the same request for up to 10 minutes and installs the normal watchdog if it finds the runtime (google-colab-cli#263). A refusal gets one check. If a timed-out request is still unconfirmed, rt keeps its request id locally. For 48 hours, `rt colab ls` uses recent requests to identify an otherwise unknown runtime as a `late allocation`. Release that runtime in Colab's Manage sessions panel.

**Setup (once per machine).** Install the official CLI pinned — `uv tool install --python 3.12 'google-colab-cli==0.8.0'` — and have the **user** sign in by running `colab usage` in a terminal (it prints a link; they approve every scope and paste back the code; the token goes to the OS keychain). Then `rt colab setup` creates `~/.ssh/rt_colab_ed25519`, puts `Include ~/.ssh/rt-colab.d/*.conf` at the top of `~/.ssh/config`, and runs the canary below.

```bash
rt colab up etl1 --high-mem --hours 6        # create; prints the profile and when it releases itself
rt -p colab-etl1/work push --mkdir ./job.tar.gz in/job.tar.gz
rt -p colab-etl1/work exec --bg --name prep 'cd in && tar xzf job.tar.gz && python3 prep.py'
rt -p colab-etl1/work logs rt_colab-etl1_work_bg_prep
rt -p colab-etl1/work fetch ./out.parquet 'cat in/out/out.parquet'
rt colab down etl1                           # release now; the disk goes with it
rt colab ls                                  # rt's runtimes, then any other on the account
rt colab usage                               # balance and the account's hourly rate
```

**Several runtimes at once (a set).** `rt colab up etl --count 5 --high-mem` makes etl-1 to etl-5 one after another, each with its own watchdog. If one cannot be made, those already up are released, so a set is all or nothing. `rt colab exec etl [--bg --name JOB] 'COMMAND'` runs COMMAND on each in turn with `RT_SHARD` (1-5, the runtime's number) and `RT_SHARDS` (5) exported, so the job takes its own share of the input (`files[shard-1::shards]` in Python). `rt colab down --set etl` releases them all. The members share no disk unless Drive is mounted (below): each fetches its own input, and results come back per member. How many runtimes the account allows at once is not known; four CPU runtimes ran together when measured, and three with accelerators (two L4s of other sessions beside our T4) on 2026-11-30. A set is for work that needs all N at once: when another session already holds runtimes, give yours its own name and start it alone, so one refusal does not take down the ones already up.

```bash
rt colab up etl --count 5 --high-mem --hours 6
rt colab exec etl --bg --name prep 'python3 prep.py --shard "$RT_SHARD" --of "$RT_SHARDS"'
rt -p colab-etl-3/work logs rt_colab-etl-3_work_bg_prep
rt colab down --set etl
```

**Google Drive shared between runtimes, only when the user asks for it (rule 7).** `rt colab up ... --drive`, or `rt colab drive NAME ...` / `--set SET` on runtimes already up, mounts the account's Drive at `/content/drive` through the official `colab drivemount`. Measured 2026-11-24:
- Google wants one approval in a browser **per runtime**. rt opens the pages still needed; the user approves each with the account the colab CLI signed in with, and the same `rt colab drive` command run again mounts them in 15-20 s each. A runtime that has mounted once needs no new approval.
- A file written on one runtime was visible on another 12 s later.
- Until `rt colab drive` reports a runtime mounted, `/content/drive` there is an ordinary directory on the VM's disk and goes with it at release: never write results there on the assumption.
- Before a runtime goes, its queued Drive writes are pushed: by `rt colab down`, which keeps the runtime when the push does not confirm (`--no-flush` releases it anyway), and by the watchdog, which releases even if the push fails, so that billing stops.

Rules:

1. **Never run `colab ssh` yourself, in any form.** Bare `colab ssh` creates a runtime when none is recorded, and `colab ssh --proxy-mode -s NAME` — the form the CLI documents for `~/.ssh/config` — creates one whenever NAME is missing from its local record. That is by design, and the CLI drops the record once it notices the runtime is gone, so a later reconnect silently opens a new billable runtime. The aliases `rt colab up` writes bridge with `--colab-internal-mode cmd`, which only connects to an existing runtime (a released one answers 404). That option is hidden and could change in any release, so `rt colab setup` and every `rt colab up` first check offline, with the network cut, that the installed CLI still refuses to create; `up` refuses to run if it does not.
2. **One ssh connection per runtime.** A second one was refused with HTTP 429 (the CLI says the limit depends on the Colab plan). The alias multiplexes every rt call over one ControlMaster connection, which the keeper (below) keeps open. When this Mac sleeps or its network drops while that connection is open, the runtime keeps the dead session and refuses new ones; the keeper or rt's next command notices, ends that session through the Colab kernel (which needs no ssh) and connects once the slot frees, about 30-50 s later (measured twice on 2026-11-23). `rt colab reconnect NAME` does the same on demand.
3. **The runtime releases itself.** `up` starts a watchdog on the VM that calls Colab's own release endpoint when the deadline passes (`--hours`, default 4, at most 24 — Colab ends every runtime at 24 h) or after `--idle-minutes` with nothing busy (default 20; 10 with an accelerator). Busy means an rt background job (tmux), a command running over ssh, a `push` or `fetch` transfer, or at least half a core of CPU. On runtimes created with the updated watchdog, `push` and `fetch` count as activity while they run and restart the idle timer when they finish. A process you detach any other way and that mostly waits on the network looks idle, so launch work with `exec --bg`. Move the deadline with `rt colab extend NAME --hours H`. Releasing ends every process on the VM.
4. **Move data on the VM's side.** A runtime downloads from the internet at 140-180 MB/s; this Mac reaches it at about 4 MB/s through the proxy. Push code and small inputs; let the VM fetch datasets and models itself.
5. **No Mutagen sync** (`rt connect`): the runtime and its disk are temporary. Use `push`/`fetch`, and fetch results before `down` or the deadline.
6. **Other runtimes on the account are not yours.** `rt colab ls` lists them as `not ours`: another machine signed in to the same account, the web UI, or a lost record. Leave them alone and never run `colab stop --all`.
7. **Keep the account out of the VM unless the user asks.** Mount Google Drive (`--drive`, `rt colab drive`) only when the user asked for it in this task: the mount gives everything that runs on the VM the whole My Drive of an account other people may share, to read, change and delete, and a deletion there reaches every runtime and the account itself. Never run `colab drivemount` or `colab auth` yourself, and do not copy API keys to the VM.

**Colab takes back a runtime that nothing connects to, so this Mac keeps it connected.** Measured 2026-11-24 on standard CPU runtimes, each running an rt background job: the four left with no connection were gone about 3 h after their last one, and neither a kernel cell left running nor the VM calling its own kernel counted; the two that this Mac reached every 30 min, by a new ssh connection or by a statement run through the kernel, were still up at 4.5 h. The CLI's contributors say the same (Colab "mostly depends on checking for live connections to the VM", google-colab-cli#160). A GPU gets far less: on 2026-11-25 a T4 running a GPU job was gone 20-22 minutes after its last connection, while one the keeper kept connected ran on until it was released 51 minutes later (a G4 elsewhere, its traffic going around Colab's proxy, went after 23 minutes: its discussion #219). `rt colab up` therefore leaves a keeper running on this Mac until the runtime goes: every 5 minutes it runs the ssh `true` that every rt call starts with, which keeps the one connection open or opens a new one, and it holds off this Mac's idle sleep (`caffeinate -i`). With it, a CPU runtime running a job was still up at 3 h 50 min, on the connection it opened at creation, when the test ended. It stops by itself after `down`, at the deadline, and once the runtime has left the account. `rt colab ls` shows it (KEEPER), and after this Mac restarts, any rt command on the runtime or `rt colab reconnect NAME` starts it again. What it cannot do: a closed lid still sleeps the Mac, and it needs the network, so a GPU runtime goes after about 20 minutes of either, a CPU one after about 3 hours. A job must survive the runtime going away: fetch results as they appear. An open connection is not busy to the watchdog, so an idle runtime is still released after its idle minutes. Two traps found on the way: a failed `colab sessions` (no network, or a sign-in that needs a person) exits 1 with a traceback that quotes the source line printing "No active sessions found on server.", so read its exit status and never grep its output; and after a release the old connection can still answer for up to a minute, then gets 404.

## Important Rules

1. **Long-running commands** — use `rt exec --bg` (any host) or `rt slurm submit` (Slurm hosts). SSH timeouts will kill foreground commands over a few minutes. **A stop from your side — Ctrl-C, a task stop, a closed terminal — kills only the local `ssh`; the remote command keeps running as an orphan.** `rt exec` says so at that moment (exit 128+signal, output marked as a PREFIX) and has no kill plumbing by design: anything you may need to stop goes through `--bg`, where `rt logs` names the tmux session to kill; otherwise `pgrep`/`kill` it on the host. For process selection, use a specific program name with `pgrep -x` or check `ps` and use the PID. A nested shell started by your own command can still expose its literal arguments to `pgrep -f`.

2. **A failed flush is two different states, and the callers differ on purpose.** `_sync_flush` returns **2** (paused session or a mutagen error — *nothing* was synchronised) or **3** (the `RT_FLUSH_TIMEOUT` bound elapsed; the daemon keeps syncing). `rt exec` REFUSES on 2 and continues with a warning on 3 — refusing on a routine timeout would just make `--no-flush` habitual. `rt slurm submit` refuses on BOTH, because a queued job outlives the shell that queued it, and it also refuses when there is **no sync session at all** (`--assume-staged` if the script was placed there by other means). `rt sync flush` exits non-zero when it could not flush.

3. **Sync timing & the flush wedge** — Mutagen syncs in the background. `rt exec` (and `slurm submit`) auto-flush FIRST so the remote sees the latest edits. That flush is **bounded by `RT_FLUSH_TIMEOUT` (default 10s)**: without the cap, a large or backlogged sync blocks until a full cycle completes, which **wedges every command — even `echo` hangs for minutes**. If exec is slow or wedging:
   - `--no-flush` skips the flush entirely (fast, but beware stale code).
   - The real cause is usually a **bloated sync set** — a heavy dir missing from the profile's `MUTAGEN_IGNORE`. Check `mutagen sync list`; a multi-GB or many-thousand-file working set is the tell. Add the dir to `MUTAGEN_IGNORE` and recreate the session (`rt disconnect && rt connect` — ignores only apply at create time).
   - **The wedge is cross-project.** All profiles share ONE Mutagen daemon (and, per host, one mount), so a runaway sync in *one* profile stalls *every* profile's flush, not just its own. `rt` caps each session with `--max-entry-count` (default 50000, override `MUTAGEN_MAX_ENTRY_COUNT`, empty disables) so a runaway **halts itself** instead of taking the daemon down — a *halted* session with a huge entry count in `mutagen sync list` is the tell; fix its `MUTAGEN_IGNORE` and recreate. The cap backstops ignore hygiene, it doesn't replace it (on ceph-fuse even a few-thousand-file dir hurts below the cap).
   - **Bridging a source TREE to the remote: send one archive, not the tree.** A shared `scratch` profile is usually already a few thousand entries, so dropping a repo working copy into it trips the breaker and halts the session for every user of that profile — the entries are legitimate, so there is no `MUTAGEN_IGNORE` fix. `tar -czf` it, copy the single file into the replica, and extract on the remote **outside** the synced directory. Measured: a 27 MB / 1522-file tree pushed a shared profile from 2724 entries to over its 5000 cap; removing the directory did not clear the halt, `rt disconnect && rt connect` did.
   - When the sync itself is wedged, a **direct `ssh <host>` bypasses `rt` entirely** (and skips the flush) — the fastest escape for read-only/inspection work.

4. **Connection issues — `rt status` reports one of seven sync states, and they need different responses.** A flush fails fast (rc 2, nothing synchronised) on `paused`, `halted`, `erroring` and `unknown`; `exec` refuses on rc 2 and on `unknown`, and `slurm submit` refuses on rc 2 and 3.

   | `sync=` | means | what fixes it |
   |---|---|---|
   | `active` | connected, and the status verb is one this tool recognises as healthy | — |
   | `offline` | an endpoint is disconnected, or still connecting | check network; `rt sync flush` to retry |
   | `paused` | someone paused it | **`rt connect` resumes it** |
   | `erroring` | connected, but Mutagen has a live error and is synchronising **nothing** | usually the entry-count breaker — see below |
   | `halted` | Mutagen hit a **safety brake**: a root was emptied, deleted, or changed type | needs a human decision — see below |
   | `none` | no session for this profile | `rt connect` |
   | `unknown` | the daemon could not be asked, answered ambiguously, or reported a status verb this tool does not recognise — **no claim is made either way** | `mutagen daemon start`; if it persists, `rt` may be older than your Mutagen |

   **Read the ⚠ on a `status --all` row before trusting any state word.** A row that is not synchronising is marked `⚠ synchronising nothing`, and one whose session has never completed a single cycle adds `— has NEVER completed a cycle`; the summary line counts those separately from the live sessions. That distinction is the one the state word cannot make: `erroring` is a statement about NOW, so a breaker that clears on the next rescan and one that can never clear (the tree is simply larger than the configured limit) print the same word. A row also carries `⚠ LOCAL sync root ABSENT (<dir>)` / `⚠ REMOTE sync root ABSENT (<dir>)` when the directory a session synchronises no longer exists on that endpoint — one stat per endpoint, the remote one only while Mutagen reports that endpoint connected, and `(remote root not established)` when the host did not answer, which is never read as absent. An absent root is the precondition for a wholesale propagation in either direction; rt reports it and changes nothing about what Mutagen does next, so establish which side is authoritative before the next cycle.

   `rt connect` does **not** recover `erroring` or `halted` — neither is paused, so there is nothing to resume — and flushing them does not fail, it **hangs** (measured). The remedies differ, which is why they are separate states:

   - **`erroring`** — fix the cause (usually a heavy dir missing from `MUTAGEN_IGNORE`, or raise `MUTAGEN_MAX_ENTRY_COUNT`), then **recreate**: `rt disconnect && rt connect`. Editing `MUTAGEN_IGNORE` alone does nothing, because ignores are applied only at session-create time. `rt status` prints the live error beside the state, plus a `Sync cause:` line when the error shape matches a limit `rt` itself set (`MUTAGEN_MAX_STAGING_FILE_SIZE`, `MUTAGEN_MAX_ENTRY_COUNT`) — Mutagen reports what broke, only `rt` knows which of its own settings made it inevitable. That line is a shape match, not a measurement, and says so.
   - **`halted`** — do **not** recreate the session to clear it. The brake fired because one root's contents vanished or changed type, and clearing it decides which side wins. Inspect with `rt sync status`, then recover deliberately with `mutagen sync reset --label-selector="rt-host=<host>,rt-profile=<profile>"` or by reconciling the two roots by hand.

5. **Help** — `rt help` for command reference.
