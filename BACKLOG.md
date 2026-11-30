# remote-toolkit — open problems

One line per real open problem: `- <problem> → <fix idea> (<date>, <where seen>)`. Delete the line when it
is fixed; git keeps the history. Incidents go to `~/Work/Harness/FRICTION.md` first.

- The first apply of a small changed file can fail on the remote with `unable to set staged file permissions … no such file or directory` and stay stuck in staging (four times on one profile, four more on another on 2026-11-14..16, where `mutagen sync flush` did land it; pause/resume did not clear it) → find what removes the beta staging file between stage and apply; until then, compare the remote digest before launching (2026-10-11; twice more 2026-10-24 and 10-29 on one profile, where `mutagen sync flush` landed the file at once).
- Launchers outside `rt` can start before synced files arrive or read edits made mid-run → adopt `rt flush <paths>` before launch and run against a frozen copy (2026-10-19, two incidents in one research project).
- Colab CLI 0.8.0 remains the latest packaged release and its SSH help has no `--force` (checked 2026-11-30) → after a new release, validate the documented resolve-only proxy and stale-slot recovery with a single recorded runtime before replacing the guarded bridge (upstream PR #254).
- While this Mac sleeps with its lid closed, or is offline, nothing keeps a runtime connected, and Colab takes it back about 20 min after the last connection on a T4 and about 3 h on CPU (2026-11-24/25) → run the keeper from a machine that stays on, or checkpoint long jobs to Google Drive (2026-11-25, keep-alive tests)
