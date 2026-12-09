# Changelog

## 0.2.0

Requires `minga_sdk` 0.2.1 and a Minga build that includes #5357.

- `/model` lists the models Antigravity reports, one row each. Choosing one switches the running session in place.
- Antigravity conversations resume after a Minga restart, using the Minga session id and the saved ACP session.
- Branching a conversation forks the ACP session. Minga allows this only from the latest answer, so the fork never holds messages the branch dropped.
- The `:antigravity_usage` command shows remaining Antigravity quota in the editor notice bar.
- Image attachments are sent to `agy`.
- Idle `agy` sessions are cleaned up.
- With `:ide_mcp` enabled, the provider exposes Minga buffers, LSP diagnostics and jobs to `agy` over a local HTTP MCP server.

## 0.1.0

First release.
