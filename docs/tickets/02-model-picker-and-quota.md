# Select individual Antigravity models and inspect plan quota from `/model`

Users can pick a specific Antigravity model directly from `/model` and inspect their current Antigravity plan quota on demand without leaving Minga.

**Type:** Feature

## What

Expose the `availableModels` list returned by `agy acp --stdio` as selectable model entries under the Antigravity group in Minga's `/model` picker, and add an on-demand quota check backed by `agy usage --json`.

## Why

Right now `/model` only exposes a single `Antigravity` entry, so switching models requires calling `Session.set_model/2` from Elixir or relying on the `agy` default, and users have no way to check remaining plan quota inside the editor.

## Acceptance Criteria

1. Opening `/model` lists the individual models advertised by `agy acp --stdio` (`availableModels`) with their display names under the Antigravity group, and selecting one switches the active ACP session model via `session/set_config_option`.
2. An on-demand command (and optional `/model` action or header status refresh) runs `agy usage --json` once on user request and displays remaining quota cleanly.
3. Quota checking never runs on a background timer or tight polling loop, avoiding automated account flags.
4. Unit tests cover model list projection and `agy usage --json` parsing, including malformed or signed-out CLI output.

## Developer Notes

- On the Minga core side, this requires deciding whether `MingaAgent.Provider` or `Minga.Extension.Providers` should expose dynamic model rows from an extension provider (`get_available_models/1` or an extension provider catalog callback).
- Never schedule periodic `agy usage --json` polling; only invoke it when the user explicitly opens `/model` or runs a quota command.
