"""Nari's stream-input WebSocket contract and its single-writer helpers.

`WS /v1/text-to-speech/{voice_id}/stream-input?model_id=...` is the contract
Nari Labs' hosted service documents at https://docs.narilabs.com/streaming-text,
so a client can move between the hosted service and this server by changing
only the URL. One connection carries one input stream:

- the first message is exactly `{"text": " "}`;
- later `{"text": "..."}` fragments join with no added spaces;
- `{"text": "...", "flush": true}` completes a segment and keeps the socket open;
- `{"text": ""}` ends the input.

The server answers with `{"audio": "<base64 PCM>", "isFinal": false}` messages
(24 kHz, 16-bit little-endian, mono, no WAV header) and a last
`{"isFinal": true}`, then closes with 1000. Errors are one flat
`{"error", "message", "requestId"}` message followed by a close.
"""

from __future__ import annotations

import asyncio
import base64
import json
import threading
import uuid
from dataclasses import dataclass, replace
from typing import Literal

from fastapi import WebSocket, WebSocketDisconnect

from nari_qwen3_tts.api.schemas import HOSTED_MODEL_ID, SpeechRequestBody, accepted_model_ids
from nari_qwen3_tts.config import ApiConfig
from nari_qwen3_tts.contract.errors import (
    BackpressureExceeded,
    RequestRejected,
    ServiceCapacityExceeded,
    ServiceUnavailable,
    StreamingTextControlTokenError,
)
from nari_qwen3_tts.contract.request import FragmentTokenization, SynthesisRequest, TextFrontend
from nari_qwen3_tts.contract.stream import PCMStream
from nari_qwen3_tts.engine.engine import Engine

STREAM_INPUT_PATH = "/v1/text-to-speech/{voice_id}/stream-input"
TEXT_LIMIT_MESSAGE = "Session text exceeds the input limit"
FRAGMENT_LIMIT_MESSAGE = "Session exceeds the fragment limit"
MESSAGE_LIMIT_MESSAGE = "WebSocket message exceeds the size limit"
_GENERATION_FAILED_MESSAGE = "Speech generation failed"
_REJECTED_OPTIONS = ("generation_config", "generator_config", "try_trigger_generation")
_MESSAGE_FIELDS = frozenset({"text", "flush", "auto_mode"})
_NORMAL_FRAME_CAPACITY = 32


class StreamInputError(Exception):
    """A failure with its public error code and WebSocket close code."""

    def __init__(self, code: str, message: str, *, close_code: int) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.close_code = close_code


def _invalid(message: str) -> StreamInputError:
    return StreamInputError("invalid_request", message, close_code=1008)


def _too_large(message: str) -> StreamInputError:
    return StreamInputError("input_too_large", message, close_code=1009)


class MessageTooLargeError(ValueError):
    pass


def error_event(code: str, message: str, request_id: str) -> dict[str, object]:
    return {"error": code, "message": message or code, "requestId": request_id}


@dataclass(frozen=True, slots=True)
class OutboundFrame:
    kind: Literal["json", "close"]
    value: object
    normal: bool = True
    stream: PCMStream | None = None
    # The PCM item this frame carries, acknowledged to its stream once sent.
    pcm: bytes | None = None


async def send_outbound(
    websocket: WebSocket,
    frames: asyncio.Queue[OutboundFrame],
    normal_slots: asyncio.Semaphore,
) -> None:
    """Be the connection's only ASGI socket writer."""

    while True:
        frame = await frames.get()
        try:
            if frame.kind == "json":
                await websocket.send_json(frame.value)
            else:
                code, reason = frame.value
                await websocket.close(code=code, reason=reason)
                return
        finally:
            if frame.stream is not None:
                frame.stream.acknowledge(frame.pcm)
            if frame.normal:
                normal_slots.release()
            frames.task_done()


async def queue_normal(
    frames: asyncio.Queue[OutboundFrame],
    normal_slots: asyncio.Semaphore,
    frame: OutboundFrame,
    *,
    timeout_s: float,
) -> None:
    await asyncio.wait_for(normal_slots.acquire(), timeout=timeout_s)
    try:
        await frames.put(frame)
    except BaseException:
        normal_slots.release()
        raise


def audio_event(pcm: bytes) -> dict[str, object]:
    return {"audio": base64.b64encode(pcm).decode("ascii"), "isFinal": False}


async def stream_output(
    stream: PCMStream,
    frames: asyncio.Queue[OutboundFrame],
    normal_slots: asyncio.Semaphore,
    *,
    timeout_s: float,
) -> int:
    """Send each PCM item as one audio message; the item stays budgeted until sent."""

    chunks = 0
    while True:
        value = await asyncio.to_thread(stream.acquire, timeout_s=None)
        if value is None:
            return chunks
        try:
            await queue_normal(
                frames,
                normal_slots,
                OutboundFrame("json", audio_event(value), stream=stream, pcm=value),
                timeout_s=timeout_s,
            )
        except BaseException:
            stream.acknowledge(value)
            raise
        chunks += 1


async def receive_payload(websocket: WebSocket, *, max_characters: int) -> dict[str, object]:
    raw = await websocket.receive_text()
    if len(raw.encode("utf-8")) > max_characters:
        raise MessageTooLargeError("WebSocket JSON message byte limit exceeded")
    value = json.loads(raw)
    if not isinstance(value, dict):
        raise TypeError("WebSocket message must be a JSON object")
    return value


def parse_fragment(payload: dict[str, object]) -> tuple[str, bool]:
    """Return one client message's text and flush flag, or raise invalid_request."""

    for name in _REJECTED_OPTIONS:
        if name in payload:
            raise _invalid(f"{name} is not supported; only automatic generation is")
    if "auto_mode" in payload and payload["auto_mode"] is not True:
        raise _invalid("auto_mode must be omitted or true; only automatic generation is supported")
    unknown = sorted(set(payload) - _MESSAGE_FIELDS)
    if unknown:
        raise _invalid(f"unsupported message fields: {', '.join(unknown)}")
    text = payload.get("text")
    if not isinstance(text, str):
        raise _invalid("text must be a string")
    flush = payload.get("flush", False)
    if not isinstance(flush, bool):
        raise _invalid("flush must be a boolean")
    return text, flush


def resolve_model(model_id: str | None, *, served_model_id: str) -> None:
    """Accept the same model names as POST /v1/audio/speech (`accepted_model_ids`)."""

    if model_id is None:
        raise _invalid("model_id is required")
    if model_id not in accepted_model_ids(served_model_id):
        raise _invalid(f"unsupported model_id: {model_id!r}")


def live_request(voice_id: str, *, served_model_id: str) -> SynthesisRequest:
    """Build the engine request for a voice, with the same checks POST /v1/audio/speech applies."""

    try:
        return SpeechRequestBody(
            input="live input pending",
            voice=voice_id,
            response_format="pcm",
            non_streaming_mode=False,
        ).to_domain(served_model_id=served_model_id)
    except (ValueError, TypeError) as error:
        raise _invalid(str(error)) from error


class _StreamInputSession:
    """Own one connection's input stream without leaking it into the Engine."""

    def __init__(
        self,
        websocket: WebSocket,
        *,
        request_id: str,
        engine: Engine,
        api_config: ApiConfig,
        text_frontend: TextFrontend,
        tokenizer_slots: asyncio.Semaphore,
    ) -> None:
        self.websocket = websocket
        self.request_id = request_id
        self.engine = engine
        self.api_config = api_config
        self.text_frontend = text_frontend
        self.tokenizer_slots = tokenizer_slots
        self.frames: asyncio.Queue[OutboundFrame] = asyncio.Queue(
            maxsize=_NORMAL_FRAME_CAPACITY + 2
        )
        self.normal_slots = asyncio.Semaphore(_NORMAL_FRAME_CAPACITY)
        self.send_timeout_s = api_config.websocket_send_timeout_s
        self.sender = asyncio.create_task(
            send_outbound(websocket, self.frames, self.normal_slots)
        )
        self.live_config = engine.config.live_input
        self.closing = False
        self.request: SynthesisRequest | None = None
        self.stream: PCMStream | None = None
        self.admission: asyncio.Future[PCMStream] | None = None
        self.submitted = False
        self.output_task: asyncio.Task[int] | None = None
        self.update_sequence = 0
        self.append_events = 0
        self.total_characters = 0
        self.all_text = ""
        self.pending_text = ""
        self.committed_token_count = 0

    async def _close_with(self, value: dict[str, object] | None, *, close_code: int, reason: str) -> None:
        if self.closing:
            return
        self.closing = True
        if value is not None:
            await self.frames.put(OutboundFrame("json", value, normal=False))
        await self.frames.put(OutboundFrame("close", (close_code, reason), normal=False))

    async def _fail(self, error: StreamInputError) -> None:
        await self._close_with(
            error_event(error.code, error.message, self.request_id),
            close_code=error.close_code,
            reason=error.code,
        )

    async def _receive(self) -> dict[str, object]:
        try:
            return await asyncio.wait_for(
                receive_payload(
                    self.websocket,
                    max_characters=self.api_config.max_websocket_json_characters,
                ),
                timeout=self.api_config.input_event_timeout_s,
            )
        except TimeoutError as error:
            raise StreamInputError(
                "input_timeout",
                f"no input within {self.api_config.input_event_timeout_s:g} s",
                close_code=1008,
            ) from error
        except MessageTooLargeError as error:
            raise _too_large(MESSAGE_LIMIT_MESSAGE) from error
        except (ValueError, TypeError, KeyError) as error:
            raise _invalid("each message must be one JSON object sent as text") from error

    @staticmethod
    def _validated_ids(values: object, *, name: str) -> tuple[int, ...]:
        if hasattr(values, "tolist"):
            values = values.tolist()
        if not isinstance(values, (tuple, list)) or any(
            type(value) is not int or value < 0 for value in values
        ):
            raise RuntimeError(f"streaming tokenizer returned invalid {name}")
        return tuple(values)

    async def _tokenize_pending(self, *, consume_all: bool) -> FragmentTokenization:
        """Tokenize pending text; without `consume_all` the tokenizer keeps a mutable tail."""

        try:
            async with self.tokenizer_slots:
                value = await asyncio.to_thread(
                    self.text_frontend.tokenize_streaming_fragment,
                    self.pending_text,
                    is_initial=not self.submitted,
                    is_final=consume_all,
                )
        except StreamingTextControlTokenError as error:
            raise _invalid(str(error)) from error
        token_ids = self._validated_ids(getattr(value, "token_ids", None), name="token IDs")
        wrapped_ids = self._validated_ids(
            getattr(value, "wrapped_ids", None),
            name="wrapped IDs",
        )
        consumed = getattr(value, "consumed_character_count", None)
        if type(consumed) is not int or not 0 <= consumed <= len(self.pending_text):
            raise RuntimeError("streaming tokenizer returned an invalid consumed character count")
        if consume_all and consumed != len(self.pending_text):
            raise RuntimeError("final streaming tokenization did not flush its mutable tail")
        if not consume_all and consumed == len(self.pending_text):
            raise RuntimeError("non-final streaming tokenization must retain an unfinished tail")
        if consumed == 0 and token_ids:
            raise RuntimeError("streaming tokenizer returned IDs without consuming text")
        if self.submitted and wrapped_ids:
            raise RuntimeError("non-initial streaming fragments cannot include wrapped IDs")
        if not self.submitted and token_ids and len(wrapped_ids) < 4:
            raise RuntimeError("initial streaming fragments require wrapped IDs")
        if self.committed_token_count + len(token_ids) > self.live_config.max_live_text_tokens:
            raise _too_large(TEXT_LIMIT_MESSAGE)
        return FragmentTokenization(token_ids, wrapped_ids, consumed)

    async def _submit_initial(self, fragment: FragmentTokenization, *, finished: bool) -> None:
        if self.request is None:
            raise RuntimeError("cannot admit live input before the request is built")
        # The shield keeps the admission's result reachable if this task is
        # cancelled mid-admission, so `_release` can still cancel the request.
        self.admission = asyncio.ensure_future(
            asyncio.to_thread(
                self.engine.begin_live,
                self.request_id,
                replace(self.request, text=self.all_text),
                initial_token_ids=fragment.token_ids,
                initial_wrapped_ids=fragment.wrapped_ids,
                input_finished=finished,
                timeout_s=self.api_config.command_timeout_s,
            )
        )
        self.stream = await asyncio.shield(self.admission)
        self.submitted = True
        self.output_task = asyncio.create_task(
            stream_output(
                self.stream,
                self.frames,
                self.normal_slots,
                timeout_s=self.send_timeout_s,
            )
        )

    async def _submit_update(self, token_ids: tuple[int, ...], *, finished: bool) -> None:
        chunks = [
            token_ids[offset : offset + self.live_config.max_update_tokens]
            for offset in range(0, len(token_ids), self.live_config.max_update_tokens)
        ] or [()]
        for index, chunk in enumerate(chunks):
            await asyncio.to_thread(
                self.engine.append_text,
                self.request_id,
                tuple(chunk),
                sequence=self.update_sequence,
                is_final=finished and index == len(chunks) - 1,
                timeout_s=self.api_config.command_timeout_s,
            )
            self.update_sequence += 1

    async def _commit(self, fragment: FragmentTokenization, *, finished: bool) -> None:
        self.pending_text = self.pending_text[fragment.consumed_character_count :]
        if self.submitted:
            if fragment.token_ids or finished:
                await self._submit_update(fragment.token_ids, finished=finished)
        elif fragment.token_ids:
            await self._submit_initial(fragment, finished=finished)
        self.committed_token_count += len(fragment.token_ids)

    async def _append(self, text: str, *, flush: bool) -> None:
        self.append_events += 1
        if self.append_events > self.live_config.max_input_append_events:
            raise _too_large(FRAGMENT_LIMIT_MESSAGE)
        self.total_characters += len(text)
        if self.total_characters > self.live_config.max_pending_text_characters:
            raise _too_large(TEXT_LIMIT_MESSAGE)
        self.all_text += text
        self.pending_text += text
        # A flush tokenizes the whole pending segment, so its audio does not wait
        # for the next fragment to settle the last word.
        fragment = await self._tokenize_pending(consume_all=flush)
        await self._commit(fragment, finished=False)

    async def _end_input(self) -> None:
        fragment = await self._tokenize_pending(consume_all=True)
        await self._commit(fragment, finished=True)
        await self._await_output()
        await self._close_with({"isFinal": True}, close_code=1000, reason="isFinal")

    async def _await_output(self) -> None:
        if self.output_task is None:
            return
        try:
            await self.output_task
        except BackpressureExceeded as error:
            raise StreamInputError("backpressure", str(error), close_code=1011) from error
        except TimeoutError as error:
            raise StreamInputError("timeout", "audio could not be sent in time", close_code=1011) from error
        except Exception as error:
            raise StreamInputError(
                "generation_failed", _GENERATION_FAILED_MESSAGE, close_code=1011
            ) from error

    async def _raise_if_output_failed(self) -> None:
        if self.output_task is not None and self.output_task.done():
            await self._await_output()

    async def _receive_events(self, *, voice_id: str, model_id: str | None, served_model_id: str) -> None:
        resolve_model(model_id, served_model_id=served_model_id)
        self.request = live_request(voice_id, served_model_id=served_model_id)
        text, flush = parse_fragment(await self._receive())
        if text != " " or flush:
            raise _invalid('the first message must be exactly {"text": " "}')
        await asyncio.to_thread(self.text_frontend.prepare_streaming_tokenizer_pool)
        while True:
            text, flush = parse_fragment(await self._receive())
            if text == "":
                await self._end_input()
                return
            await self._append(text, flush=flush)
            await self._raise_if_output_failed()

    def _cancel_engine_request(self) -> None:
        try:
            self.engine.cancel(self.request_id, timeout_s=self.api_config.command_timeout_s)
        except Exception:
            pass

    def _cancel_after_admission(self, admission: asyncio.Future[PCMStream]) -> None:
        """Cancel the engine request once an interrupted admission finishes.

        A cancelled handler can be cancelled again at every await (anyio cancel
        scopes do this), so this path registers a callback instead of awaiting.
        """

        def admitted(future: asyncio.Future[PCMStream]) -> None:
            if future.cancelled() or future.exception() is not None:
                return
            if not future.result().terminal:
                threading.Thread(target=self._cancel_engine_request, daemon=True).start()

        admission.add_done_callback(admitted)

    async def _release(self) -> None:
        if self.admission is not None and self.stream is None:
            self._cancel_after_admission(self.admission)
        if self.submitted and self.stream is not None and not self.stream.terminal:
            try:
                await asyncio.to_thread(
                    self.engine.cancel,
                    self.request_id,
                    timeout_s=self.api_config.command_timeout_s,
                )
            except Exception:
                pass
        if self.output_task is not None:
            if not self.output_task.done():
                self.output_task.cancel()
            await asyncio.gather(self.output_task, return_exceptions=True)

    async def _cleanup(self) -> None:
        await self._release()
        if not self.sender.done():
            if self.closing:
                try:
                    await asyncio.wait_for(self.sender, timeout=self.send_timeout_s)
                except TimeoutError:
                    self.sender.cancel()
            else:
                self.sender.cancel()
        await asyncio.gather(self.sender, return_exceptions=True)

    async def run(self, *, voice_id: str, model_id: str | None, served_model_id: str) -> None:
        try:
            await self._receive_events(
                voice_id=voice_id,
                model_id=model_id,
                served_model_id=served_model_id,
            )
        except WebSocketDisconnect:
            pass
        except StreamInputError as error:
            await self._fail(error)
        except RequestRejected as error:
            await self._fail(_invalid(str(error)))
        except (ServiceUnavailable, ServiceCapacityExceeded) as error:
            await self._fail(StreamInputError("service_unavailable", str(error), close_code=1013))
        except BackpressureExceeded as error:
            await self._fail(StreamInputError("backpressure", str(error), close_code=1011))
        except TimeoutError:
            await self._fail(
                StreamInputError("timeout", "the engine did not answer in time", close_code=1011)
            )
        except Exception:
            await self._fail(
                StreamInputError("generation_failed", _GENERATION_FAILED_MESSAGE, close_code=1011)
            )
        finally:
            await self._cleanup()


async def handle_stream_input(
    websocket: WebSocket,
    *,
    voice_id: str,
    engine: Engine,
    api_config: ApiConfig,
    model_id: str,
    tokenizer: TextFrontend,
    tokenizer_slots: asyncio.Semaphore,
) -> None:
    """Serve one stream-input connection.

    The `Authorization` header is accepted and not checked: this server has no
    API key setting, so access control belongs to whatever fronts it.
    """

    request_id = f"ws-{uuid.uuid4().hex}"
    await websocket.accept(headers=[(b"x-request-id", request_id.encode("ascii"))])
    await _StreamInputSession(
        websocket,
        request_id=request_id,
        engine=engine,
        api_config=api_config,
        text_frontend=tokenizer,
        tokenizer_slots=tokenizer_slots,
    ).run(
        voice_id=voice_id,
        model_id=websocket.query_params.get("model_id"),
        served_model_id=model_id,
    )


__all__ = [
    "FRAGMENT_LIMIT_MESSAGE",
    "HOSTED_MODEL_ID",
    "MESSAGE_LIMIT_MESSAGE",
    "OutboundFrame",
    "STREAM_INPUT_PATH",
    "StreamInputError",
    "TEXT_LIMIT_MESSAGE",
    "audio_event",
    "error_event",
    "handle_stream_input",
    "parse_fragment",
    "queue_normal",
    "receive_payload",
    "resolve_model",
    "send_outbound",
    "stream_output",
]
