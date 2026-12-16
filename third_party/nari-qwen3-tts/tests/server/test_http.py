from __future__ import annotations

import base64
import struct

import pytest
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from nari_qwen3_tts.api.app import create_app
from nari_qwen3_tts.config import DEFAULT_MODEL_ID
from nari_qwen3_tts.contract.errors import RequestRejected
from nari_qwen3_tts.contract.health import ServicePhase
from server.fakes import FakeEngine, FakeEngineBackend, engine_config, request


def _client():
    service = FakeEngine(FakeEngineBackend(), config=engine_config(max_buffered_bytes=128))
    service.start(request("p"), timeout_s=2)
    return service, TestClient(create_app(service, text_frontend=service.model.text))


def test_liveness_is_not_readiness_before_ordinary_tts_probe() -> None:
    service = FakeEngine(FakeEngineBackend(), config=engine_config(max_buffered_bytes=128))
    client = TestClient(create_app(service, text_frontend=service.model.text))
    assert client.get("/health").status_code == 200
    assert client.get("/ready").status_code == 503


def test_health_readiness_models_and_strict_http_pcm() -> None:
    service, client = _client()
    try:
        assert client.get("/health").status_code == 200
        ready = client.get("/ready")
        assert ready.status_code == 200
        assert ready.json()["ready"] is True
        assert client.get("/v1/models").json()["data"][0]["id"] == DEFAULT_MODEL_ID

        response = client.post(
            "/v1/audio/speech",
            json={
                "model": DEFAULT_MODEL_ID,
                "input": "ab",
                "voice": "aiden",
                "language": "english",
                "response_format": "pcm",
                "do_sample": False,
                "max_new_tokens": 2,
            },
        )
        assert response.status_code == 200
        assert response.headers["content-type"].startswith("audio/pcm")
        assert response.headers["x-nari-request-id"].startswith("http-")
        assert response.content == b"abab"
        assert client.post(
            "/v1/audio/speech",
            json={"model": "wrong", "input": "x", "voice": "aiden"},
        ).status_code == 422
        assert client.post(
            "/v1/audio/speech",
            json={"model": DEFAULT_MODEL_ID, "input": "x", "voice": "aiden", "extra": 1},
        ).status_code == 422
    finally:
        service.stop(timeout_s=2)


def test_http_maps_uncaptured_request_shape_to_422_without_losing_readiness() -> None:
    class RejectingPort(FakeEngineBackend):
        def admit(self, request_id, request, *, admitted_at_s, live=False):
            if request.text == "unsupported":
                raise RequestRejected("Codec capture does not cover request")
            return super().admit(
                request_id,
                request,
                admitted_at_s=admitted_at_s,
                live=live,
            )

    service = FakeEngine(
        RejectingPort(),
        config=engine_config(max_buffered_bytes=128),
    )
    service.start(request("probe"), timeout_s=2)
    client = TestClient(create_app(service, text_frontend=service.model.text))
    try:
        rejected = client.post(
            "/v1/audio/speech",
            json={
                "model": DEFAULT_MODEL_ID,
                "input": "unsupported",
                "voice": "aiden",
                "response_format": "pcm",
                "do_sample": False,
                "max_new_tokens": 2,
            },
        )
        assert rejected.status_code == 422
        assert "Codec capture" in rejected.json()["detail"]
        assert client.get("/ready").status_code == 200

        healthy = client.post(
            "/v1/audio/speech",
            json={
                "model": DEFAULT_MODEL_ID,
                "input": "healthy",
                "voice": "aiden",
                "response_format": "pcm",
                "do_sample": False,
                "max_new_tokens": 2,
            },
        )
        assert healthy.status_code == 200
        assert healthy.content == b"healthy\0healthy\0"
    finally:
        service.stop(timeout_s=2)


def test_http_wav_has_one_exact_header_and_same_pcm_payload() -> None:
    service, client = _client()
    try:
        response = client.post(
            "/v1/audio/speech",
            json={
                "model": DEFAULT_MODEL_ID,
                "input": "ab",
                "voice": "aiden",
                "response_format": "wav",
                "do_sample": False,
                "max_new_tokens": 2,
            },
        )
        assert response.status_code == 200
        assert response.content[:4] == b"RIFF"
        assert response.content[8:12] == b"WAVE"
        assert struct.unpack("<I", response.content[40:44])[0] == 4
        assert response.content[44:] == b"abab"

        streaming = client.post(
            "/v1/audio/speech",
            json={
                "model": DEFAULT_MODEL_ID,
                "input": "ab",
                "voice": "aiden",
                "response_format": "wav",
                "stream": True,
                "do_sample": False,
                "max_new_tokens": 2,
            },
        )
        assert len(streaming.content) == 48
        assert struct.unpack("<I", streaming.content[4:8])[0] == 0xFFFFFFFF
        assert struct.unpack("<I", streaming.content[40:44])[0] == 0xFFFFFFFF
        assert streaming.content[44:] == b"abab"
    finally:
        service.stop(timeout_s=2)


@pytest.mark.parametrize(
    "model,status",
    [
        (DEFAULT_MODEL_ID, 200),
        ("qwen3-tts", 200),
        ("qwen3-tts-fast", 422),
        ("some-other-model", 422),
    ],
)
def test_http_speech_model_ids_match_the_stream_input_socket(model: str, status: int) -> None:
    service, client = _client()
    try:
        response = client.post(
            "/v1/audio/speech",
            json={
                "model": model,
                "input": "ab",
                "voice": "aiden",
                "response_format": "pcm",
                "do_sample": False,
                "max_new_tokens": 2,
            },
        )
        assert response.status_code == status
    finally:
        service.stop(timeout_s=2)


def test_old_speech_websocket_path_is_gone() -> None:
    """`nari.speech.v1` at /v1/audio/speech/ws was removed for stream-input."""

    service, client = _client()
    try:
        assert all(
            getattr(route, "path", None) != "/v1/audio/speech/ws"
            for route in client.app.routes
        )
        with pytest.raises(WebSocketDisconnect):
            with client.websocket_connect(
                "/v1/audio/speech/ws",
                subprotocols=["nari.speech.v1"],
            ) as socket:
                socket.receive_json()
    finally:
        service.stop(timeout_s=2)


def test_stream_input_streams_base64_pcm_then_is_final() -> None:
    service, client = _client()
    try:
        with client.websocket_connect(
            "/v1/text-to-speech/aiden/stream-input?model_id=qwen3-tts",
            headers={"Authorization": "Bearer local"},
        ) as socket:
            socket.send_json({"text": " "})
            socket.send_json({"text": "ab "})
            socket.send_json({"text": ""})
            messages = []
            while not messages or messages[-1].get("isFinal") is not True:
                messages.append(socket.receive_json())
            with pytest.raises(WebSocketDisconnect) as closed:
                socket.receive_json()
            assert closed.value.code == 1000
        audio = [base64.b64decode(item["audio"]) for item in messages[:-1]]
        assert all(item["isFinal"] is False for item in messages[:-1])
        assert audio == [b"ab \x00", b"ab \x00"]
        assert messages[-1] == {"isFinal": True}
        assert service.wait_idle(timeout_s=1)
        assert service.readiness().ready
    finally:
        service.stop(timeout_s=2)


def test_stream_input_disconnect_mid_reply_leaves_the_engine_idle() -> None:
    service, client = _client()
    try:
        with client.websocket_connect(
            f"/v1/text-to-speech/aiden/stream-input?model_id={DEFAULT_MODEL_ID}",
        ) as socket:
            socket.send_json({"text": " "})
            socket.send_json({"text": "cancel me "})
        assert service.wait_idle(timeout_s=1)
        assert service.readiness().ready
    finally:
        service.stop(timeout_s=2)


def test_health_reports_a_failed_owner_as_not_alive() -> None:
    """Liveness must let an orchestrator replace a process that cannot recover."""

    service = FakeEngine(FakeEngineBackend(), config=engine_config(max_buffered_bytes=128))
    service.start(request("probe"), timeout_s=2)
    try:
        with TestClient(create_app(service, text_frontend=service.model.text)) as client:
            alive = client.get("/health")
            assert alive.status_code == 200
            assert alive.json()["alive"] is True

            service._phase = ServicePhase.FAILED
            dead = client.get("/health")
            assert dead.status_code == 503
            assert dead.json() == {"alive": False, "phase": "failed"}
    finally:
        service._phase = ServicePhase.READY
        service.stop(timeout_s=2)
