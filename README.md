# Minga Antigravity Extension (`minga-antigravity`)

An extension for [Minga](https://github.com/getminga/minga) that connects Google Antigravity CLI (`agy acp`) as an external agent provider using the Agent Client Protocol (ACP) over stdio.

## Prerequisites

- [Google Antigravity CLI (`agy`)](https://antigravity.google/docs/cli/reference) installed and signed in (`agy`).
- A version of Minga that includes `Minga.Extension.Providers`.
- Installed Help requires a Minga host built from [getminga/minga#6415](https://github.com/getminga/minga/pull/6415) or later, which introduced the provider Help contract in `minga_sdk` 0.2.2.

## Installation

Add the extension to `~/.config/minga/config.exs`:

```elixir
extension :minga_antigravity, hex: "minga_antigravity"
```

Or install from Git:

```elixir
extension :minga_antigravity, git: "https://github.com/getminga/minga-antigravity"
```

Or for local development:

```elixir
extension :minga_antigravity, path: "~/code/self/minga-antigravity"
```

## Usage

1. Restart Minga (or reload extensions).
2. Open `/model` in the agent chat buffer and select **Antigravity**, or one of its models (`/model antigravity:gemini-4-carbon`). The models are listed with `agy models` in the background once the extension loads, one row per model; pick its thinking level from the chat header or with `/thinking`.
3. Chat normally. Tool calls, streaming responses, context usage, and interactive approval prompts run inside Minga's agent panel while `agy acp` manages the underlying session on your local Google account.

If a response times out, Minga keeps the partial reply and tool history. Antigravity never resends the prompt. Review unfinished tool calls before sending a follow-up. A follow-up can use the same CLI session only after `agy` confirms the previous prompt ended. When IDE tools were connected, the CLI must also reconnect them through a fresh endpoint. If those steps do not finish, Antigravity refuses the follow-up without restarting `agy` or cancelling earlier Minga jobs. Minga builds with the [external-provider no-replay guard](https://github.com/getminga/minga/pull/6709) show this failure as a timeout without offering Retry. Builds without that guard, including builds that only have [the earlier timeout handling](https://github.com/getminga/minga/pull/6703), show a regular chat error instead.

## Options

- `:binary` (default `"agy"`): Executable name or path for the Antigravity CLI.
- `:model` (default `nil`): Optional initial model, such as `gemini-4-neon`, or `gemini-4-neon-high` for a model and level.
- `:mode` (default `nil`): Optional initial execution mode (`"default"`, `"accept-edits"`, `"auto"`, `"plan"`).
- `:agent` (default `nil`): Optional custom agent name passed via `--agent`.
- `:sandbox` (default `false`): Pass `--sandbox` to `agy acp`.
- `:idle_timeout_ms` (default `600_000`): Milliseconds of inactivity before reaping the idle `agy acp` subprocess (`0` disables).
- `:prompt_timeout_ms` (default `120_000`): Milliseconds without progress before an active prompt times out (`0` disables). Time spent waiting for your approval or answer does not count.
- `:ide_mcp` (default `true`): Expose installed Help, live Minga buffers, LSP diagnostics, and background jobs to `agy` via a localhost HTTP MCP server.

## IDE MCP Tools

When `:ide_mcp` is enabled and `agy` advertises `mcpCapabilities.http`, the provider starts a per-session localhost HTTP MCP server on `127.0.0.1` with a random bearer token. The endpoint works with Minga's standalone MCP server disabled.

- `minga_help`: Look up supported operations, prerequisites, and examples from installed Minga Help. Minga applies the session's tool permissions and approval settings. Older hosts omit this tool and still expose the seven tools below.

- `minga_list_buffers`: List open Minga buffers and their dirty/read-only state.
- `minga_read_buffer`: Read live line-bounded content (including unsaved edits) from an open buffer.
- `minga_lsp_diagnostics`: Query live LSP and compiler diagnostics for a file or workspace.
- `minga_start_job`: Start a background shell job or named service tracked by Minga's job ledger.
- `minga_list_jobs`: List background jobs and services in the current Minga session.
- `minga_job_output`: Read live or final output for a Minga background job.
- `minga_cancel_job`: Cancel a running Minga background job.

## Commands

- `:antigravity_usage`: Runs `agy usage --json` once on demand and displays remaining quota in the editor notice bar.
