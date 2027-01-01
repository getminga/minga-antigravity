# Changelog

## Unreleased

- If `agy` cannot restore a saved chat at startup or after going idle, Antigravity keeps the original conversation linked and does not send your prompt. Fix the reported problem and retry in the same chat. During restore, Antigravity starts a blank session only if `agy` confirms that the saved session is missing.

## 0.6.0

Requires `minga_sdk` 0.2.2 or later in the 0.2 series. No configuration or saved-session migration is needed.

- Antigravity ends the turn when `agy` reports a timeout or stops responding. The partial reply and tool output stay visible, and the interrupted prompt is not replayed. Review unfinished tools before sending a follow-up. [#14](https://github.com/getminga/minga-antigravity/pull/14)
- The new `:prompt_timeout_ms` option defaults to two minutes without progress, excluding time spent waiting for a question or approval. Set it to `0` to disable the local timeout. [#14](https://github.com/getminga/minga-antigravity/pull/14)
- After a timeout, a follow-up waits for the CLI to confirm the previous turn ended. If IDE tools were connected, the CLI must also reconnect them through a fresh endpoint. If either required step fails, Antigravity refuses the follow-up without restarting the CLI or cancelling earlier Minga jobs. [#14](https://github.com/getminga/minga-antigravity/pull/14)
- Minga builds with the [external-provider no-replay guard](https://github.com/getminga/minga/pull/6709) show a timeout without offering Retry. Older hosts, including builds with [the earlier timeout handling](https://github.com/getminga/minga/pull/6703) but not that guard, show a regular chat error instead. [#15](https://github.com/getminga/minga-antigravity/pull/15)
- Concurrent chats in one Minga instance keep their own saved session bindings. If the CLI returns a different session ID while restoring a chat, Antigravity keeps the original binding and does not send the prompt to the other session. [#16](https://github.com/getminga/minga-antigravity/pull/16)

## 0.5.0

Requires `minga_sdk` 0.2.2. Installed Help requires a Minga build that includes [getminga/minga#6415](https://github.com/getminga/minga/pull/6415).

- Antigravity can look up supported Minga operations and complete examples from the installed editor on its first turn. The existing IDE connection provides `minga_help` when IDE tools and HTTP are available, and Minga applies the session's permissions and approvals. Older Minga builds still supply the existing IDE tools.
- The provider declares support for image attachments so Minga can enable image input when Antigravity is selected.

## 0.4.1

Requires `minga_sdk` 0.2.1.

- When an Antigravity turn finishes or fails while a tool call never reported a terminal update, the provider now settles those active tools before ending the turn, preserving any partial output so Minga does not stay stuck on working.
- Tool updates reported by `agy` as `cancelled` or `canceled` are now decoded as cancelled tool ends instead of leaving the tool in flight.
- Denied tool calls now report the expected rejection message to Minga whether or not `agy` sends a follow-up update, and denied tool call ids are cleared between turns so a reused id on a later turn is not misclassified as denied.

## 0.4.0

Requires `minga_sdk` 0.2.1. Native question cards need a Minga build that includes getminga/minga#5998; on older builds the extension behaves as before.

- When `agy` asks a clarifying question (`ask_question`, sent over ACP as an `elicitation/create` form request), Minga shows it in its native question card and sends your answer back, instead of the tool call hanging until you interrupt it. The extension only tells `agy` it can answer questions when the Minga host supports question cards.
- Answers are checked against the question's form before they are sent, and questions are tied to the current session, so an answer to an old or cancelled question can't reach a new one. Aborting a turn, starting a new session, or `agy` exiting cancels any open question.
- A request from `agy` that the extension doesn't understand is logged as a warning and answered with a JSON-RPC "method not found" error, instead of being dropped silently.
- Finished `edit_file` calls show a readable diff instead of `%{}`. Diffs are size-limited so a large full-file edit can't stall the session, and Antigravity's edit arguments are normalized so Minga's diff preview matches them.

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
