from __future__ import annotations

import asyncio
import base64
import json
import threading
from types import SimpleNamespace

import pytest
from starlette.websockets import WebSocketDisconnect

from nari_qwen3_tts.api.app import create_app
from nari_qwen3_tts.api.http import error_response
from nari_qwen3_tts.api.schemas import SpeechRequestBody
from nari_qwen3_tts.api.wav import SAMPLE_RATE, wav_header
from nari_qwen3_tts.api.websocket import receive_payload
from nari_qwen3_tts.config import DEFAULT_MODEL_ID, ApiConfig
from nari_qwen3_tts.contract.errors import (
    BackpressureExceeded,
    LiveInputClosedError,
    RequestCancelled,
    RequestRejected,
    ServiceCapacityExceeded,
    ServiceUnavailable,
)
from nari_qwen3_tts.contract.stream import PCMStream

HOSTED_MODEL_ID = "qwen3-tts"
STREAM_INPUT_PATH = "/v1/text-to-speech/{voice_id}/stream-input"
TEXT_LIMIT_MESSAGE = "Session text exceeds the input limit"


def _stream_input_endpoint(
    service,
    *,
    config: ApiConfig | None = None,
    served_model_id: str = DEFAULT_MODEL_ID,
):
    app = create_app(service, text_frontend=service.model.text, config=config, model_id=served_model_id)
    return next(route.endpoint for route in app.routes if getattr(route, "path", None) == STREAM_INPUT_PATH)


class _ScriptedWebSocket:
    def __init__(
        self,
        *,
        model_id: str | None = HOSTED_MODEL_ID,
        block_audio: bool = False,
        headers: dict[str, str] | None = None,
    ) -> None:
        self.headers = dict(headers or {})
        self.query_params = {} if model_id is None else {"model_id": model_id}
        self.inputs: asyncio.Queue[object] = asyncio.Queue()
        self.sent: list[dict] = []
        self.accepted = False
        self.accept_headers: dict[str, str] = {}
        self.closed: tuple[int, str] | None = None
        self.block_audio = block_audio
        self.audio_entered = asyncio.Event()
        self.release_audio = asyncio.Event()
        self.concurrent_write = asyncio.Event()
        self._active_writers = 0
        self.max_active_writers = 0

    async def accept(self, subprotocol: str | None = None, headers=None) -> None:
        del subprotocol
        self.accepted = True
        for name, value in headers or ():
            self.accept_headers[name.decode().lower()] = value.decode()

    async def close(self, code: int = 1000, reason: str = "") -> None:
        self.closed = (code, reason)

    async def receive_text(self) -> str:
        item = await self.inputs.get()
        if isinstance(item, BaseException):
            raise item
        if isinstance(item, str):
            return item
        return json.dumps(item)

    async def send_json(self, value) -> None:
        self._active_writers += 1
        self.max_active_writers = max(self.max_active_writers, self._active_writers)
        if self._active_writers > 1:
            self.concurrent_write.set()
        try:
            await asyncio.sleep(0)
            if "audio" in value:
                self.audio_entered.set()
                if self.block_audio:
                    await self.release_audio.wait()
            self.sent.append(value)
        finally:
            self._active_writers -= 1

    def audio(self) -> list[bytes]:
        return [base64.b64decode(value["audio"]) for value in self.sent if "audio" in value]

    def error(self) -> dict:
        return next(value for value in self.sent if "error" in value)


class _LiveProtocolService:
    """A fake engine whose tokens are the UTF-8 bytes of the text."""

    def __init__(self, *, stream_bytes: int = 64) -> None:
        self.model = SimpleNamespace(text=self)
        self.streaming_tokenizer_concurrency = 2
        self.config = SimpleNamespace(
            max_active_requests=8,
            live_input=SimpleNamespace(
                max_pending_text_characters=65_536,
                max_input_append_events=1024,
                max_live_text_tokens=16 * 1024,
                max_update_tokens=4096,
            ),
        )
        self.stream = PCMStream(max_buffered_bytes=stream_bytes)
        self.cancelled: list[str] = []
        self.request_id: str | None = None
        self.requests: list[object] = []
        self.tokenized: list[tuple[str, bool, bool]] = []
        self.begun: list[tuple[tuple[int, ...], bool]] = []
        self.updates: list[tuple[tuple[int, ...], int, bool]] = []

    def committed_text(self) -> str:
        ids = [token for tokens, _finished in self.begun for token in tokens]
        ids += [token for tokens, _sequence, _final in self.updates for token in tokens]
        return bytes(ids).decode()

    def tokenize_streaming_fragment(self, text, *, is_initial, is_final):
        self.tokenized.append((text, is_initial, is_final))
        consumed = len(text) if is_final else max(0, len(text) - 1)
        token_ids = tuple(text[:consumed].encode())
        wrapped_ids = (101, 102, 103, *token_ids, 104) if is_initial and token_ids else ()
        return SimpleNamespace(
            token_ids=token_ids,
            wrapped_ids=wrapped_ids,
            consumed_character_count=consumed,
        )

    def prepare_streaming_tokenizer_pool(self) -> None:
        pass

    def begin_live(
        self,
        request_id,
        request,
        *,
        initial_token_ids,
        initial_wrapped_ids,
        input_finished,
        timeout_s=10.0,
    ):
        del initial_wrapped_ids, timeout_s
        self.request_id = request_id
        self.requests.append(request)
        self.begun.append((tuple(initial_token_ids), input_finished))
        self.stream.publish(b"\x01\x00")
        if input_finished:
            self.stream.close()
        return self.stream

    def append_text(self, request_id, token_ids, *, sequence, is_final, timeout_s=10.0):
        del request_id, timeout_s
        self.updates.append((tuple(token_ids), sequence, is_final))
        if is_final:
            self.stream.close()

    def cancel(self, request_id, *, timeout_s=10.0):
        del timeout_s
        self.cancelled.append(request_id)
        self.stream.fail(RequestCancelled("cancelled"))


def _run(
    service,
    messages: list[object],
    *,
    voice: str = "aiden",
    model_id: str | None = HOSTED_MODEL_ID,
    config: ApiConfig | None = None,
    headers: dict[str, str] | None = None,
    served_model_id: str = DEFAULT_MODEL_ID,
) -> _ScriptedWebSocket:
    async def scenario() -> _ScriptedWebSocket:
        socket = _ScriptedWebSocket(model_id=model_id, headers=headers)
        for message in messages:
            await socket.inputs.put(message)
        await socket.inputs.put(WebSocketDisconnect())
        endpoint = _stream_input_endpoint(service, config=config, served_model_id=served_model_id)
        await asyncio.wait_for(endpoint(socket, voice_id=voice), timeout=2)
        return socket

    return asyncio.run(scenario())


def _assert_error(socket: _ScriptedWebSocket, code: str, close_code: int) -> dict:
    error = socket.error()
    assert set(error) == {"error", "message", "requestId"}
    assert error["error"] == code
    assert error["message"]
    assert error["requestId"]
    assert socket.closed is not None and socket.closed[0] == close_code
    return error


# -- the stream-input contract ----------------------------------------------------


@pytest.mark.parametrize(
    "first",
    [
        {"text": "Hello"},
        {"text": ""},
        {"text": "  "},
        {"flush": False},
        {"text": 7},
    ],
)
def test_first_message_must_be_exactly_one_space(first) -> None:
    """anything but `{"text": " "}` first is invalid_request with close 1008."""

    service = _LiveProtocolService()
    socket = _run(service, [first, {"text": "Hello "}, {"text": ""}])
    _assert_error(socket, "invalid_request", 1008)
    assert service.begun == []


def test_leading_space_is_not_part_of_the_spoken_text() -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " "}, {"text": "Hi."}, {"text": ""}])
    assert socket.sent[-1] == {"isFinal": True}
    assert service.committed_text() == "Hi."
    assert service.requests[0].text == "Hi."


def test_fragments_join_with_no_added_spaces() -> None:
    service = _LiveProtocolService()
    socket = _run(
        service,
        [{"text": " "}, {"text": "Hel"}, {"text": "lo wor"}, {"text": "ld."}, {"text": ""}],
    )
    assert socket.sent[-1] == {"isFinal": True}
    assert service.committed_text() == "Hello world."


def test_flush_sends_the_segment_audio_and_keeps_the_socket_open() -> None:
    """a flush tokenizes the whole pending segment; its audio starts before more text."""

    async def scenario() -> tuple[_ScriptedWebSocket, _LiveProtocolService, bool]:
        service = _LiveProtocolService()
        socket = _ScriptedWebSocket()
        task = asyncio.create_task(_stream_input_endpoint(service)(socket, voice_id="aiden"))
        await socket.inputs.put({"text": " "})
        await socket.inputs.put({"text": "Hello", "flush": True})
        await asyncio.wait_for(socket.audio_entered.wait(), timeout=1)
        open_after_flush = socket.closed is None and not task.done()
        await socket.inputs.put({"text": " again."})
        await socket.inputs.put({"text": ""})
        await socket.inputs.put(WebSocketDisconnect())
        await asyncio.wait_for(task, timeout=2)
        return socket, service, open_after_flush

    socket, service, open_after_flush = asyncio.run(scenario())
    assert open_after_flush
    assert ("Hello", True, True) in service.tokenized
    assert service.begun[0] == (tuple(b"Hello"), False)
    assert service.committed_text() == "Hello again."
    assert socket.sent[-1] == {"isFinal": True}
    assert socket.closed is not None and socket.closed[0] == 1000


def test_empty_text_ends_input_and_is_final_comes_last() -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " "}, {"text": "hello "}, {"text": ""}])
    audio_messages = socket.sent[:-1]
    assert audio_messages
    assert all(set(value) == {"audio", "isFinal"} and value["isFinal"] is False for value in audio_messages)
    assert socket.sent[-1] == {"isFinal": True}
    assert service.updates[-1][2] is True
    assert socket.closed is not None and socket.closed[0] == 1000


def test_audio_messages_are_base64_24khz_s16le_mono_pcm() -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " "}, {"text": "hello "}, {"text": ""}])
    assert SAMPLE_RATE == 24_000
    chunks = socket.audio()
    assert chunks == [b"\x01\x00"]
    assert all(len(chunk) % 2 == 0 and not chunk.startswith(b"RIFF") for chunk in chunks)


def test_input_ending_with_no_speakable_text_still_ends_with_is_final() -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " "}, {"text": ""}])
    assert socket.sent == [{"isFinal": True}]
    assert service.begun == []
    assert socket.closed is not None and socket.closed[0] == 1000


@pytest.mark.parametrize(
    "option",
    [
        {"auto_mode": False},
        {"generation_config": {"chunk_length_schedule": [50]}},
        {"generator_config": {}},
        {"try_trigger_generation": True},
    ],
)
@pytest.mark.parametrize("position", ["first", "later"])
def test_manual_generation_options_are_rejected(option, position: str) -> None:
    service = _LiveProtocolService()
    if position == "first":
        messages = [{"text": " ", **option}, {"text": ""}]
    else:
        messages = [{"text": " "}, {"text": "hi ", **option}, {"text": ""}]
    socket = _run(service, messages)
    _assert_error(socket, "invalid_request", 1008)


def test_auto_mode_true_is_accepted() -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " ", "auto_mode": True}, {"text": "hi "}, {"text": ""}])
    assert socket.sent[-1] == {"isFinal": True}


def test_text_over_the_character_ceiling_is_input_too_large() -> None:
    service = _LiveProtocolService()
    service.config.live_input.max_pending_text_characters = 3
    socket = _run(service, [{"text": " "}, {"text": "ab "}, {"text": "c"}, {"text": ""}])
    error = _assert_error(socket, "input_too_large", 1009)
    assert error["message"] == TEXT_LIMIT_MESSAGE


def test_text_over_the_token_ceiling_is_input_too_large() -> None:
    service = _LiveProtocolService()
    service.config.live_input.max_live_text_tokens = 2
    socket = _run(service, [{"text": " "}, {"text": "abcdef "}, {"text": ""}])
    error = _assert_error(socket, "input_too_large", 1009)
    assert error["message"] == TEXT_LIMIT_MESSAGE


def test_too_many_fragments_is_input_too_large() -> None:
    service = _LiveProtocolService()
    service.config.live_input.max_input_append_events = 2
    socket = _run(service, [{"text": " "}, {"text": "a"}, {"text": "b"}, {"text": "c"}, {"text": ""}])
    _assert_error(socket, "input_too_large", 1009)


def test_oversized_websocket_message_is_input_too_large() -> None:
    service = _LiveProtocolService()
    socket = _run(
        service,
        [{"text": " "}, {"text": "x" * 200}],
        config=ApiConfig(max_websocket_json_characters=64),
    )
    _assert_error(socket, "input_too_large", 1009)


@pytest.mark.parametrize("model_id", ["qwen3-tts-fast", "eleven_flash_v2_5", None])
def test_model_id_this_server_does_not_serve_is_invalid_request(model_id) -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " "}, {"text": "hi "}, {"text": ""}], model_id=model_id)
    _assert_error(socket, "invalid_request", 1008)
    assert service.begun == []


@pytest.mark.parametrize("model_id", [HOSTED_MODEL_ID, DEFAULT_MODEL_ID])
def test_hosted_and_served_model_ids_are_accepted(model_id: str) -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " "}, {"text": "hi "}, {"text": ""}], model_id=model_id)
    assert socket.sent[-1] == {"isFinal": True}


def test_voice_id_selects_the_speaker() -> None:
    service = _LiveProtocolService()
    _run(service, [{"text": " "}, {"text": "hi "}, {"text": ""}], voice="Ryan")
    assert service.requests[0].voice == "ryan"


OTHER_SERVED_MODEL_ID = "Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice"
_MODEL_CASES = [
    (DEFAULT_MODEL_ID, DEFAULT_MODEL_ID, True),
    (DEFAULT_MODEL_ID, HOSTED_MODEL_ID, True),
    (DEFAULT_MODEL_ID, "qwen3-tts-fast", False),
    (DEFAULT_MODEL_ID, "some-other-model", False),
    (OTHER_SERVED_MODEL_ID, OTHER_SERVED_MODEL_ID, True),
    (OTHER_SERVED_MODEL_ID, HOSTED_MODEL_ID, False),
    (OTHER_SERVED_MODEL_ID, DEFAULT_MODEL_ID, False),
]


def _http_accepts(model: str, *, served_model_id: str) -> bool:
    try:
        SpeechRequestBody(input="hello", model=model).to_domain(served_model_id=served_model_id)
    except ValueError:
        return False
    return True


def _socket_accepts(model: str, *, served_model_id: str) -> bool:
    socket = _run(
        _LiveProtocolService(),
        [{"text": " "}, {"text": "hi "}, {"text": ""}],
        model_id=model,
        served_model_id=served_model_id,
    )
    return socket.sent[-1:] == [{"isFinal": True}]


@pytest.mark.parametrize("served_model_id,model,accepted", _MODEL_CASES)
def test_http_accepts_the_served_id_and_the_hosted_alias_only(
    served_model_id: str, model: str, accepted: bool
) -> None:
    """POST /v1/audio/speech takes qwen3-tts when the default model is served."""

    assert _http_accepts(model, served_model_id=served_model_id) is accepted


@pytest.mark.parametrize("served_model_id,model,accepted", _MODEL_CASES)
def test_socket_and_http_accept_the_same_model_ids(
    served_model_id: str, model: str, accepted: bool
) -> None:
    assert _socket_accepts(model, served_model_id=served_model_id) is accepted
    assert _http_accepts(model, served_model_id=served_model_id) is accepted


# The backend's self_hosted speaker column (saral-backend/app.py, 2026-09-30).
BACKEND_SELF_HOSTED_VOICES = (
    "vivian", "aiden", "uncle_fu", "ono_anna", "sohee", "dylan", "eric", "ryan", "serena",
)


@pytest.mark.parametrize("voice", BACKEND_SELF_HOSTED_VOICES)
def test_every_backend_self_hosted_voice_is_a_speaker_here(voice: str) -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " "}, {"text": "hi "}, {"text": ""}], voice=voice)
    assert socket.sent[-1] == {"isFinal": True}
    assert service.requests[0].voice == voice


def test_unknown_voice_id_is_invalid_request() -> None:
    service = _LiveProtocolService()
    socket = _run(service, [{"text": " "}, {"text": "hi "}, {"text": ""}], voice="nobody")
    _assert_error(socket, "invalid_request", 1008)


def test_authorization_header_is_accepted_and_request_id_is_in_the_handshake() -> None:
    service = _LiveProtocolService()
    socket = _run(
        service,
        [{"text": "wrong"}],
        headers={"authorization": "Bearer anything"},
    )
    error = _assert_error(socket, "invalid_request", 1008)
    assert socket.accept_headers["x-request-id"] == error["requestId"]


def test_silent_client_is_input_timeout() -> None:
    async def scenario() -> _ScriptedWebSocket:
        socket = _ScriptedWebSocket()
        await socket.inputs.put({"text": " "})
        endpoint = _stream_input_endpoint(_LiveProtocolService(), config=ApiConfig(input_event_timeout_s=0.05))
        await asyncio.wait_for(endpoint(socket, voice_id="aiden"), timeout=2)
        return socket

    _assert_error(asyncio.run(scenario()), "input_timeout", 1008)


def test_engine_not_ready_is_service_unavailable() -> None:
    class Unavailable(_LiveProtocolService):
        def begin_live(self, *args, **kwargs):
            raise ServiceUnavailable("Qwen3-TTS service is not ready")

    socket = _run(Unavailable(), [{"text": " "}, {"text": "hello "}, {"text": ""}])
    _assert_error(socket, "service_unavailable", 1013)


def test_generation_ending_before_input_is_generation_failed() -> None:
    class Closed(_LiveProtocolService):
        def begin_live(self, *args, **kwargs):
            raise LiveInputClosedError("generation finished before live input publication")

    socket = _run(Closed(), [{"text": " "}, {"text": "hello "}, {"text": ""}])
    _assert_error(socket, "generation_failed", 1011)


def test_stream_backpressure_is_reported_as_backpressure() -> None:
    class Backpressured(_LiveProtocolService):
        def append_text(self, request_id, token_ids, *, sequence, is_final, timeout_s=10.0):
            del request_id, token_ids, sequence, is_final, timeout_s
            self.stream.fail(BackpressureExceeded("request PCM backpressure budget exceeded"))

    socket = _run(Backpressured(), [{"text": " "}, {"text": "hello "}, {"text": ""}])
    _assert_error(socket, "backpressure", 1011)


def test_client_disconnect_cancels_the_engine_request() -> None:
    service = _LiveProtocolService()
    _run(service, [{"text": " "}, {"text": "hello "}])
    assert service.cancelled == [service.request_id]


# -- machinery shared with the engine's live-input path ---------------------------


def test_tokenizes_off_the_event_loop_and_passes_initial_and_update_tokens() -> None:
    class TokenAwareService(_LiveProtocolService):
        def __init__(self) -> None:
            super().__init__()
            self.pool_prepare_threads: list[int] = []
            self.tokenizer_threads: list[int] = []

        def prepare_streaming_tokenizer_pool(self) -> None:
            self.pool_prepare_threads.append(threading.get_ident())

        def tokenize_streaming_fragment(self, text, *, is_initial, is_final):
            assert self.pool_prepare_threads
            self.tokenizer_threads.append(threading.get_ident())
            return super().tokenize_streaming_fragment(text, is_initial=is_initial, is_final=is_final)

    event_loop_thread: list[int] = []

    async def scenario() -> TokenAwareService:
        event_loop_thread.append(threading.get_ident())
        service = TokenAwareService()
        socket = _ScriptedWebSocket()
        for message in ({"text": " "}, {"text": "hello "}, {"text": ""}, WebSocketDisconnect()):
            await socket.inputs.put(message)
        await asyncio.wait_for(_stream_input_endpoint(service)(socket, voice_id="aiden"), timeout=2)
        return service

    service = asyncio.run(scenario())
    assert service.begun == [(tuple(b"hello"), False)]
    assert service.updates == [(tuple(b" "), 0, True)]
    assert service.pool_prepare_threads and service.tokenizer_threads
    assert all(
        thread_id != event_loop_thread[0]
        for thread_id in (*service.pool_prepare_threads, *service.tokenizer_threads)
    )


def test_splits_large_tokenized_updates_before_engine_queueing() -> None:
    service = _LiveProtocolService()
    service.config.live_input.max_update_tokens = 2
    _run(service, [{"text": " "}, {"text": "hi "}, {"text": "abcde"}, {"text": ""}])
    # "hi" is the initial fragment; " abcd" is split in twos; the tail "e" ends it.
    assert service.begun == [(tuple(b"hi"), False)]
    assert service.updates == [
        (tuple(b" a"), 0, False),
        (tuple(b"bc"), 1, False),
        (tuple(b"d"), 2, False),
        (tuple(b"e"), 3, True),
    ]


def test_nonfinal_tokenization_must_retain_its_mutable_tail() -> None:
    class UnsafeTokenizerService(_LiveProtocolService):
        def tokenize_streaming_fragment(self, text, *, is_initial, is_final):
            del is_final
            token_ids = tuple(text.encode())
            return SimpleNamespace(
                token_ids=token_ids,
                wrapped_ids=(101, 102, 103, *token_ids, 104) if is_initial else (),
                consumed_character_count=len(text),
            )

    socket = _run(UnsafeTokenizerService(), [{"text": " "}, {"text": "unsafe"}])
    error = _assert_error(socket, "generation_failed", 1011)
    assert "unfinished tail" not in error["message"]


def test_one_socket_writer_while_audio_is_blocked() -> None:
    """the receive path and the audio path never write concurrently."""

    async def scenario() -> _ScriptedWebSocket:
        service = _LiveProtocolService()
        socket = _ScriptedWebSocket(block_audio=True)
        task = asyncio.create_task(_stream_input_endpoint(service)(socket, voice_id="aiden"))
        await socket.inputs.put({"text": " "})
        await socket.inputs.put({"text": "hello "})
        await asyncio.wait_for(socket.audio_entered.wait(), timeout=1)
        await socket.inputs.put({"text": "wrong", "auto_mode": False})
        try:
            await asyncio.wait_for(socket.concurrent_write.wait(), timeout=0.05)
        except TimeoutError:
            pass
        socket.release_audio.set()
        await socket.inputs.put(WebSocketDisconnect())
        await asyncio.wait_for(task, timeout=2)
        return socket

    socket = asyncio.run(scenario())
    assert socket.max_active_writers == 1


def test_blocked_send_stays_in_the_outstanding_byte_budget() -> None:
    """dequeuing an audio message does not free its budget before the send."""

    async def scenario() -> None:
        service = _LiveProtocolService(stream_bytes=2)
        socket = _ScriptedWebSocket(block_audio=True)
        task = asyncio.create_task(_stream_input_endpoint(service)(socket, voice_id="aiden"))
        await socket.inputs.put({"text": " "})
        await socket.inputs.put({"text": "hello "})
        await asyncio.wait_for(socket.audio_entered.wait(), timeout=1)
        with pytest.raises(BackpressureExceeded):
            service.stream.publish(b"\x02\x00")
        socket.release_audio.set()
        await socket.inputs.put(WebSocketDisconnect())
        await asyncio.wait_for(task, timeout=2)

    asyncio.run(scenario())


def test_websocket_message_limit_counts_utf8_bytes() -> None:
    """a multibyte client frame cannot bypass the byte limit."""

    class Socket:
        @staticmethod
        async def receive_text() -> str:
            return json.dumps({"text": "é" * 16}, ensure_ascii=False)

    with pytest.raises(ValueError, match="byte|capacity|large|limit"):
        asyncio.run(receive_payload(Socket(), max_characters=32))


# -- HTTP ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "field,value",
    [
        ("max_new_tokens", 32_769),
        ("stream_chunk_frames", 129),
        ("stream_first_chunk_frames", 129),
        ("stream_steady_chunk_frames", 129),
        ("stream_chunk_schedule", [1] * 33),
    ],
)
def test_http_generation_controls_bound_collected_response_ownership(
    field: str,
    value,
) -> None:
    """collected responses have explicit generation bounds."""

    with pytest.raises((ValueError,), match="maximum|less than|32|128|output|chunk"):
        SpeechRequestBody.model_validate({"input": "hello", field: value}).to_domain()


@pytest.mark.parametrize("pcm_bytes", [1, 3, 2**32, 2**32 - 1])
def test_wav_header_rejects_unaligned_or_unrepresentable_pcm(pcm_bytes: int) -> None:
    """RIFF lengths and PCM16 sample alignment fail closed."""

    with pytest.raises(ValueError, match="PCM|even|RIFF|represent"):
        wav_header(pcm_bytes=pcm_bytes)


@pytest.mark.parametrize(
    "error,status",
    [
        (ServiceUnavailable("x"), 503),
        (ServiceCapacityExceeded("x"), 429),
        (RequestRejected("x"), 422),
        (ValueError("secret"), 500),
        (TypeError("secret"), 500),
        (RequestCancelled("x"), 499),
        (BackpressureExceeded("x"), 503),
        (RuntimeError("secret"), 500),
    ],
)
def test_http_error_mapping_is_complete_and_internal_safe(error, status: int) -> None:
    """all typed failures have deterministic public status."""

    response = error_response(error)
    assert response.status_code == status
    if status == 500:
        assert "secret" not in str(response.detail)


def test_http_instruction_aliases_have_one_domain_value() -> None:
    """equal aliases agree; conflicting aliases fail before admission."""

    body = SpeechRequestBody(input="hello", instruct="clear", instructions="clear")
    assert body.to_domain().instruct == "clear"

    with pytest.raises(ValueError, match="disagree"):
        SpeechRequestBody(input="hello", instruct="one", instructions="two").to_domain()
