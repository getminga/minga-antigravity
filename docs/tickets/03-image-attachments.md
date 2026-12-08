# Send image attachments to Antigravity ACP sessions

Users can attach screenshots or image files in Minga's agent composer and have Antigravity ACP inspect them alongside text prompts.

**Type:** Feature

## What

Translate image content parts in Minga's `MingaAgent.Session.Request` into ACP image content blocks in `session/prompt` whenever `agy acp --stdio` advertises `promptCapabilities.image: true`.

## Why

`MingaAntigravity.Protocol.session_prompt_params/2` currently only encodes a single text block and drops non-text message parts, so screenshots or UI mockups attached in Minga never reach Antigravity.

## Acceptance Criteria

1. `MingaAntigravity.Provider` records `promptCapabilities.image` from the `initialize` response.
2. When `promptCapabilities.image` is `true`, image parts in `request.messages` are encoded as ACP image content blocks (preserving MIME type and base64 data) alongside text parts in `session/prompt`.
3. When `promptCapabilities.image` is `false` or unsupported, sending an image attachment emits a clear non-crashing warning rather than silently dropping it or sending invalid JSON-RPC.
4. Unit tests in `MingaAntigravity.ProtocolTest` and `MingaAntigravity.ProviderTest` verify multi-part prompt encoding and the unsupported capability fallback.

## Developer Notes

- Check the exact ACP `ContentBlock` schema expected by `agy acp --stdio` (`{"type": "image", "mimeType": ..., "data": ...}`) in `initialize` / ACP schema before finalizing the encoder in `MingaAntigravity.Protocol`.
- Keep `MingaAntigravity.Provider.extract_prompt_text/1` replaced by a `build_prompt_blocks/2` helper so text-only prompts remain unchanged.
