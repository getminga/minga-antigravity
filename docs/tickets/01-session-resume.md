# Resume Antigravity ACP conversations across Minga restarts

Users can reopen a previous Antigravity ACP conversation after restarting Minga and continue from its existing ACP session context without re-explaining the task.

**Type:** Feature

## What

Persist the ACP `sessionId` alongside Minga's session metadata and use ACP `session/load`, `session/resume`, or `session/fork` when restoring or forking a conversation instead of always calling `session/new`.

## Why

Today every Minga restart or session restore starts a fresh `session/new`, so the user loses the remote ACP conversation state and cached prefix even when `agy` still has the session stored on disk.

## Acceptance Criteria

1. When `MingaAntigravity.Provider` starts for a restored Minga session that has a recorded `acp_session_id`, it loads or resumes that ACP session instead of creating a new empty session.
2. If the stored `acp_session_id` no longer exists or `session/load` / `session/resume` returns a not-found error, the provider falls back cleanly to `session/new` and records a clear notice in `*Messages*`.
3. Branching or forking an Antigravity conversation in Minga maps to ACP `session/fork` when supported by the `agy` capabilities advertised during `initialize`.
4. Unit tests in `MingaAntigravity.ProviderTest` cover successful resume, fallback to `session/new` on missing remote session, and `session/fork`.

## Developer Notes

- Check `agentCapabilities.loadSession` and `agentCapabilities.sessionCapabilities` returned by `agy acp --stdio` during `initialize` before calling `session/load`, `session/resume`, or `session/fork`.
- Coordinate with Minga's `MingaAgent.SessionStore` or extension-scoped metadata so the mapping between `minga_session_id` and `acp_session_id` survives restarts cleanly without leaking ACP-specific fields into core provider-agnostic state.
