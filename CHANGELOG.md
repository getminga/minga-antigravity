# Changelog

## 0.3.0

Requires `minga_sdk` 0.2.1. The thinking-level display needs a Minga build that includes getminga/minga#5453.

- `/model` lists Antigravity's models as soon as Minga starts: the extension runs `agy models` in the background after it loads, so startup and config reloads never wait for it. If `agy` is signed out, slow or lists nothing, Antigravity stays selectable, its `/model` row says why, and the list fills in when a session reports its models.
- Each model is listed once (for example "Gemini 4 Carbon"), with its thinking levels (Low, Medium, High, XHigh) reported to Minga. With a Minga build that includes getminga/minga#5453, the chat header shows the model and level apart, and the thinking menu and `/thinking` offer only that model's levels. Older Minga builds list each model once and ignore the levels.
- The provider takes `thinking_level` at start, and keeps the model and level you picked when an idle `agy` is restarted. A model or level picked before the session is ready is applied once it is.
- A model id saved or configured with a level, such as `gemini-4-neon-high`, starts on that model and level.
- If `agy` refuses the model or level a session should start on, each prompt fails with agy's reason instead of running on another model, until you pick one it accepts. A prompt sent while the session is still applying them waits for them.
- A listing that takes too long is stopped, and its `agy models` process is killed.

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
