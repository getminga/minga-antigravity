# Minga Antigravity Extension (`minga-antigravity`)

An extension for [Minga](https://github.com/getminga/minga) that connects Google Antigravity CLI (`agy acp`) as an external agent provider using the Agent Client Protocol (ACP) over stdio.

## Prerequisites

- [Google Antigravity CLI (`agy`)](https://antigravity.google/docs/cli/reference) installed and signed in (`agy`).
- A version of Minga that includes `Minga.Extension.Providers`.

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
2. Open `/model` in the agent chat buffer and select **Antigravity**.
3. Chat normally. Tool calls, streaming responses, context usage, and interactive approval prompts run inside Minga's agent panel while `agy acp` manages the underlying session on your local Google account.

## Options

- `:binary` (default `"agy"`): Executable name or path for the Antigravity CLI.
- `:model` (default `nil`): Optional initial model slug.
- `:mode` (default `nil`): Optional initial execution mode (`"default"`, `"accept-edits"`, `"auto"`, `"plan"`).
- `:agent` (default `nil`): Optional custom agent name passed via `--agent`.
- `:sandbox` (default `false`): Pass `--sandbox` to `agy acp`.
- `:idle_timeout_ms` (default `600_000`): Milliseconds of inactivity before reaping the idle `agy acp` subprocess (`0` disables).

## Commands

- `:antigravity_usage`: Runs `agy usage --json` once on demand and displays remaining quota in the editor notice bar.
