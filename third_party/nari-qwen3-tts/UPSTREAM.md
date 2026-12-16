# Upstream

Vendored copy of https://github.com/nari-labs/nari-qwen3-tts at commit
`e8c5b2bf6d65a965037f161d713bfa3e8856feb3`, taken 2026-09-19. Apache-2.0; see `LICENSE`.

The files are committed here rather than linked as a submodule so the source
stays available if the upstream repository is removed or made private.

To update, replace the directory contents with a newer upstream checkout
(without its `.git`) and change the commit above, then re-apply the local
changes below.

## Local changes

### 2026-09-30 — stream-input replaces `nari.speech.v1`

The Saral backend uses one input-streaming contract, Nari Labs' hosted
stream-input WebSocket (<https://docs.narilabs.com/streaming-text>), so this
server serves the same contract at
`WS /v1/text-to-speech/{voice_id}/stream-input` and the upstream
`nari.speech.v1` socket at `WS /v1/audio/speech/ws` is removed, with its
`request.start`, `input_text.append`, `input_text.end` and `response.cancel`
schemas. The new session reuses upstream's live-input path unchanged:
streaming tokenization, `begin_live`/`append_text`, the `live_input` ceilings
and the single socket writer. `docs/websocket.md` describes the contract.

This replaces the 2026-09-20 local change that let one `nari.speech.v1` socket
carry many replies; `ApiConfig.websocket_idle_timeout_s` went with it, so
`config.py` matches upstream again.

Touched `src/nari_qwen3_tts/api/app.py`, `src/nari_qwen3_tts/api/schemas.py`,
`src/nari_qwen3_tts/api/websocket.py`, `README.md`, `docs/websocket.md`,
`tests/server/test_transport_contracts.py` and `tests/server/test_http.py`;
removed `tests/server/test_multi_reply.py`. `scripts/start-patched-nari-pod.sh`
at the repository root overlays the three `api/` files on Nari's published
image.
