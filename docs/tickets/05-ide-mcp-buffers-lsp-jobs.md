# Connect Antigravity ACP to live Minga buffers, LSP diagnostics, and background jobs

Antigravity ACP can read unsaved Minga buffers, query live LSP diagnostics, and run background shell commands through Minga's job ledger so users can monitor and cancel them directly inside Minga.

**Type:** Feature

## What

Expose a localhost MCP server backed by Minga's buffer, LSP, and `JobOwner`/`JobLedger` runtime, and pass it to `agy acp --stdio` via `session/new`'s `mcpServers` field (or `--ide-mcp-port` if supported).

## Why

Today `agy acp --stdio` reads files from disk and runs shell commands inside its own internal task manager, even when `clientCapabilities: {"terminal": true}` is advertised. As a result, Antigravity cannot see unsaved buffer edits or live LSP errors, and background processes started by `agy` are invisible to Minga's process monitor and cancellation UI.

## Acceptance Criteria

1. `MingaAntigravity` starts an ephemeral localhost MCP server (or reuses Minga's extension MCP bridge) bound to `127.0.0.1` with a per-session bearer token and passes its endpoint in `session/new` `mcpServers`.
2. Exposed MCP tools allow `agy` to read live Minga buffer contents, query current LSP diagnostics for open files, and start, poll, read output from, and kill background commands tracked by Minga's `JobOwner`/`JobLedger`.
3. Background commands started through the MCP tool appear in Minga's job/process UI and can be cancelled from inside Minga.
4. When the Minga session or extension stops, the localhost MCP server and any jobs owned by that session are terminated cleanly.

## Developer Notes

- Keep the MCP bridge strictly scoped to editor context (buffers, LSP, `JobLedger`) and never expose Minga's model inference as an MCP tool, staying well within Antigravity Terms of Service.
- Verified with `agy acp --stdio` (v1.5.26): `initialize` advertises `mcpCapabilities.http: true`, `session/new` `mcpServers` connects to `"type": "http"` endpoints on `127.0.0.1`, and stdio entries in `session/new` `mcpServers` are ignored. Use the HTTP Streamable MCP endpoint in `session/new` `mcpServers` rather than stdio or `--ide-mcp-port`.
