# Support multiple concurrent Antigravity ACP sessions and idle subprocess cleanup

Users can run multiple Antigravity ACP agent tabs or splits simultaneously without cross-talk, and idle `agy acp` subprocesses are reclaimed cleanly when sessions sit unused or close.

**Type:** Feature

## What

Verify and harden multi-session isolation across concurrent `MingaAntigravity.Provider` processes and add configurable idle timeout cleanup so closed or long-idle ACP subprocesses do not accumulate memory.

## Why

Each Minga conversation spawns its own `agy acp --stdio` OS process. Running several tabs or splits at once needs verification that sessions do not collide on auth state, caches, or shutdown signals, and idle background tabs should not pin unnecessary `agy` processes indefinitely.

## Acceptance Criteria

1. Two or more concurrent Minga sessions using `antigravity` in different buffers or projects run independent `agy acp --stdio` processes and stream responses without cross-session event leakage.
2. Closing an agent session or exceeding a configurable idle timeout stops the underlying `agy acp` subprocess cleanly with zero orphan OS processes left behind.
3. If an idle-reaped session receives a new prompt, `MingaAntigravity.Provider` transparently respawns `agy acp --stdio` (and resumes the ACP session once Ticket 01 lands) before dispatching the prompt.
4. Tests verify concurrent provider isolation and idle timeout teardown/respawn behavior.

## Developer Notes

- Measure per-process RSS of `agy acp --stdio` across 3+ concurrent sessions during local testing to pick a sensible default idle timeout (or disable by default if footprint is small).
- Reuse `ensure_os_pid_exited/1` on idle teardown so subprocess cleanup shares one code path with `terminate/2`.
