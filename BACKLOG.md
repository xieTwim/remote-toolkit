# remote-toolkit — open problems

One line per real open problem: `- <problem> → <fix idea> (<date>, <where seen>)`. Delete the line when it
is fixed; git keeps the history. Incidents go to `~/Work/Harness/FRICTION.md` first.

- Mutagen intermittently fails to apply small remote files with a missing staged file → reproduce the small-file failure and capture beta transition data. `rt verify` now reports the affected path and any exceeded live staging limit. A low cap reproduced the same error in an isolated session, while the intermittent small-file cause is still open (2026-10-11 through 2026-11-16).
- Colab CLI 0.8.0 writes session-selection text to a bare proxy's stdout and lacks `--force` → validate the public proxy's byte stream and the released stale-slot recovery on upgrade. The guarded named proxy has a regression test for clean stdout and zero allocation (upstream PR #254).
- While this Mac sleeps with its lid closed, or is offline, nothing keeps a runtime connected, and Colab takes it back about 20 min after the last connection on a T4 and about 3 h on CPU (2026-11-24/25) → run the keeper from a machine that stays on, or checkpoint long jobs to Google Drive (2026-11-25, keep-alive tests)
