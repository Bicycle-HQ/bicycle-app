# Stream-input WebSocket

`WS /v1/text-to-speech/{voice_id}/stream-input?model_id=...` takes text as it
is written and returns audio while text is still arriving. It follows the
contract of Nari Labs' hosted service
(<https://docs.narilabs.com/streaming-text>, errors at
<https://docs.narilabs.com/errors>), so a client moves between the hosted
service and this server by changing only the base URL.

This server has only automatic generation and no API key setting. It is the
only WebSocket this server exposes; the earlier `nari.speech.v1` socket at
`/v1/audio/speech/ws` was removed.

## Connecting

- `voice_id` in the path is the speaker, checked the same way as `voice` on
  `POST /v1/audio/speech` (case-insensitive; for example `aiden`, `ryan`,
  `vivian`). An unknown speaker is `invalid_request`.
- `model_id` in the query is required. Accepted values are the served model ID
  (`GET /v1/models`) and, when that is the default
  `Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice`, Nari's hosted name `qwen3-tts`. Any
  other value, including `qwen3-tts-fast`, is `invalid_request`. Other query
  parameters are ignored. `model` on `POST /v1/audio/speech` accepts the same
  set (`accepted_model_ids` in `api/schemas.py`).
- `Authorization: Bearer <key>` is accepted and not checked.
- The handshake response carries `x-request-id`, the same ID every error
  message reports as `requestId`.

## Client messages

Every message is one JSON object sent as text:

```json
{"text": "string", "flush": false}
```

1. The first message is exactly `{"text": " "}`. Anything else is
   `invalid_request`. The space is not spoken.
2. Later fragments are joined with no added spaces: `"Hel"`, `"lo wor"`,
   `"ld."` is spoken as `Hello world.`. Audio may start before any flush once
   enough text is available.
3. `{"text": "...", "flush": true}` completes a segment and keeps the socket
   open. The segment's text is tokenized in full and its audio starts without
   waiting for more text. A flush has no completion event.
4. `{"text": ""}` ends the input.

`auto_mode` may be omitted or `true`. `auto_mode: false`, `generation_config`,
`generator_config` and `try_trigger_generation` are rejected with
`invalid_request`, as are any other fields.

## Server messages

```json
{"audio": "<base64 PCM>", "isFinal": false}
```

Each `audio` value is base64 of 24 kHz, 16-bit little-endian, mono PCM with no
WAV header, in order. After the input ends and the last audio is sent the server
sends

```json
{"isFinal": true}
```

and closes with 1000. An input with no speakable text gets `{"isFinal": true}`
alone.

## Errors

An error is one flat message followed by a close:

```json
{"error": "invalid_request", "message": "...", "requestId": "ws-..."}
```

| Close | `error` | When |
|-------|---------|------|
| 1008 | `invalid_request` | wrong first message, bad JSON or fields, rejected options, unknown `model_id` or voice |
| 1008 | `input_timeout` | no message for `input_event_timeout_s` (30 s) |
| 1009 | `input_too_large` | a ceiling below is exceeded |
| 1011 | `timeout` | the engine or the socket did not answer in time |
| 1011 | `backpressure` | the client did not read audio fast enough |
| 1011 | `generation_failed` | generation failed or ended before the input |
| 1013 | `service_unavailable` | the engine is not ready or is at capacity |

The ceilings come from the engine's `live_input` settings and `ApiConfig`:

| Setting | Default | Message |
|---------|---------|---------|
| `max_pending_text_characters` (all text in the session) | 65,536 | `Session text exceeds the input limit` |
| `max_live_text_tokens` (all tokens in the session) | 16,384 | `Session text exceeds the input limit` |
| `max_input_append_events` (text messages after the first) | 1,024 | `Session exceeds the fragment limit` |
| `max_websocket_json_characters` (UTF-8 bytes of one message) | 65,536 | `WebSocket message exceeds the size limit` |

## Example

```javascript
const socket = new WebSocket(
  "ws://127.0.0.1:8000/v1/text-to-speech/ryan/stream-input?model_id=qwen3-tts",
);

socket.addEventListener("open", () => {
  socket.send(JSON.stringify({ text: " " }));
  socket.send(JSON.stringify({ text: "Hello from " }));
  socket.send(JSON.stringify({ text: "Nari Labs.", flush: true }));
  socket.send(JSON.stringify({ text: "" }));
});

socket.addEventListener("message", ({ data }) => {
  const event = JSON.parse(data);
  if (event.error) {
    console.error(event.error, event.message, event.requestId);
  } else if (event.audio) {
    const pcm = Uint8Array.from(atob(event.audio), (c) => c.charCodeAt(0));
    console.log(`received ${pcm.byteLength} bytes of PCM`);
  } else if (event.isFinal) {
    console.log("done");
  }
});
```
