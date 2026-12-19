"""On-device speech-to-text: catalog, install, availability and fallback, offline."""

from __future__ import annotations

import asyncio
import hashlib
import importlib.metadata
import sys
import threading
from pathlib import Path

import httpx
import pytest
from opendive.audio import local_speech
from opendive.audio.local_speech import LocalModel, LocalSpeechError, LocalTranscription

SPEC = "whisper:small"


@pytest.fixture
def tiny_model(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> dict[str, bytes]:
    data = {"a.onnx": b"a" * 5000, "vocab.txt": b"b" * 10}
    remote = {"a.onnx": "onnx/a.onnx", "vocab.txt": "vocab.txt"}
    files = {
        name: (remote[name], len(body), hashlib.sha256(body).hexdigest())
        for name, body in data.items()
    }
    monkeypatch.setitem(
        local_speech.MODELS,
        SPEC,
        LocalModel("tiny", "org/tiny", "abc123", files, "whisper", "int8"),
    )
    monkeypatch.setattr(local_speech, "other_copies", lambda: [])
    monkeypatch.setenv("OPENDIVE_MODELS_DIR", str(tmp_path / "models"))
    return data


def web(data: dict[str, bytes], seen: list[str] | None = None) -> httpx.Client:
    def handler(request: httpx.Request) -> httpx.Response:
        name = request.url.path.rsplit("/", 1)[-1]
        if seen is not None:
            seen.append(str(request.url))
        return httpx.Response(200, content=data[name]) if name in data else httpx.Response(404)

    return httpx.Client(transport=httpx.MockTransport(handler))


def test_the_catalog_is_pinned_and_every_spec_is_local() -> None:
    assert local_speech.DEFAULT in local_speech.MODELS
    for spec, model in local_speech.MODELS.items():
        assert local_speech.is_local(spec)
        assert len(model.revision) == 40 and all(c in "0123456789abcdef" for c in model.revision)
        assert all(len(sha) == 64 and size > 0 for _, size, sha in model.files.values())
    assert not local_speech.is_local("openai-stt")
    assert not local_speech.is_local("")
    assert len({m.folder for m in local_speech.MODELS.values()}) == len(local_speech.MODELS)


def test_models_root_honours_the_env_and_defaults_under_dot_opendive(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setenv("OPENDIVE_MODELS_DIR", str(tmp_path / "models"))
    assert local_speech.models_root() == tmp_path / "models"
    monkeypatch.delenv("OPENDIVE_MODELS_DIR")
    assert local_speech.models_root() == Path.home() / ".opendive" / "models"


def test_install_downloads_a_pinned_revision_and_reports_progress(
    tiny_model: dict[str, bytes],
) -> None:
    seen: list[str] = []
    steps: list[float] = []
    assert not local_speech.installed(SPEC)
    folder = local_speech.install(SPEC, steps.append, http=web(tiny_model, seen))
    assert local_speech.installed(SPEC)
    assert (folder / "a.onnx").read_bytes() == tiny_model["a.onnx"]
    assert all(u.startswith("https://huggingface.co/org/tiny/resolve/abc123/") for u in seen)
    assert steps == sorted(steps) and steps[-1] == 1.0
    local_speech.remove(SPEC)
    assert not local_speech.installed(SPEC)
    local_speech.remove(SPEC)  # already absent is a no-op


def test_overlapping_speech_installs_keep_each_download_intact(
    tiny_model: dict[str, bytes],
) -> None:
    second_folder: Path | None = None

    def progress(_: float) -> None:
        nonlocal second_folder
        if second_folder is None:
            # Pause the first write while the other installer completes.
            with web(tiny_model) as other_client:
                second_folder = local_speech.install(SPEC, http=other_client)

    with web(tiny_model) as client:
        folder = local_speech.install(SPEC, progress, http=client)

    assert folder == second_folder
    assert all((folder / name).read_bytes() == body for name, body in tiny_model.items())
    assert not list(folder.glob("*.part"))


def test_a_wrong_or_failed_download_never_looks_installed(
    tiny_model: dict[str, bytes],
) -> None:
    with pytest.raises(LocalSpeechError, match="not the expected"):
        local_speech.install(SPEC, http=web({**tiny_model, "a.onnx": b"x" * 5000}))
    with pytest.raises(LocalSpeechError, match="Download failed"):
        local_speech.install(SPEC, http=web({"a.onnx": tiny_model["a.onnx"]}))
    assert not local_speech.installed(SPEC)
    assert not list(local_speech.model_dir(SPEC).glob("*.part"))


def test_install_reuses_a_verified_copy(
    tiny_model: dict[str, bytes], tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    other = tmp_path / "other"
    (other / "tiny/onnx").mkdir(parents=True)
    (other / "tiny/onnx/a.onnx").write_bytes(tiny_model["a.onnx"])
    (other / "tiny/vocab.txt").write_bytes(b"z" * 10)  # right size, wrong content
    monkeypatch.setattr(local_speech, "other_copies", lambda: [other])
    seen: list[str] = []
    local_speech.install(SPEC, http=web(tiny_model, seen))
    assert local_speech.installed(SPEC)
    assert [u.rsplit("/", 1)[-1] for u in seen] == ["vocab.txt"]


def test_install_refuses_a_folder_it_cannot_create(
    tiny_model: dict[str, bytes], tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    blocked = tmp_path / "blocked"
    blocked.write_bytes(b"occupied")
    monkeypatch.setenv("OPENDIVE_MODELS_DIR", str(blocked))
    with pytest.raises(LocalSpeechError, match="Cannot create"):
        local_speech.install(SPEC)
    assert blocked.read_bytes() == b"occupied"


def test_runtime_available_needs_the_whole_extra(monkeypatch: pytest.MonkeyPatch) -> None:
    real_distribution = importlib.metadata.distribution

    def missing_onnx_asr(name: str) -> importlib.metadata.Distribution:
        if name == "onnx-asr":
            raise importlib.metadata.PackageNotFoundError(name)
        return real_distribution(name)

    monkeypatch.setattr(importlib.metadata, "distribution", missing_onnx_asr)
    assert local_speech.runtime_available() is False

    class Installed:
        def read_text(self, name: str) -> str:
            assert name == "INSTALLER"
            return "pip\n"

    monkeypatch.setattr(importlib.metadata, "distribution", lambda name: Installed(), raising=True)
    assert local_speech.runtime_available() is True


def test_problem_explains_what_is_missing(
    tiny_model: dict[str, bytes], monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(local_speech, "python_supported", lambda: False)
    assert local_speech.problem(SPEC) == local_speech.UNSUPPORTED
    monkeypatch.setattr(local_speech, "python_supported", lambda: True)
    monkeypatch.setattr(local_speech, "runtime_available", lambda: False)
    assert local_speech.problem(SPEC) == local_speech.NO_RUNTIME
    monkeypatch.setattr(local_speech, "runtime_available", lambda: True)
    message = local_speech.problem(SPEC)
    assert message is not None
    assert "is not downloaded" in message
    assert f"opendive speech-model install {SPEC}" in message
    folder = local_speech.model_dir(SPEC)
    folder.mkdir(parents=True)
    for name, body in tiny_model.items():
        (folder / name).write_bytes(body)
    assert local_speech.problem(SPEC) is None


def test_downloaded_picks_a_ready_model_other_than_the_configured_one(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    ready = {"canary:180m-flash", "whisper:small"}
    monkeypatch.setattr(
        local_speech, "problem", lambda spec: None if spec in ready else "not downloaded"
    )
    assert local_speech.downloaded() == "canary:180m-flash"
    assert local_speech.downloaded(exclude="canary:180m-flash") == "whisper:small"
    monkeypatch.setattr(local_speech, "problem", lambda spec: "not downloaded")
    assert local_speech.downloaded() is None


def test_preload_loads_only_a_ready_model(monkeypatch: pytest.MonkeyPatch) -> None:
    started: list[tuple[object, ...]] = []

    class FakeThread:
        def __init__(
            self, *, target: object, args: tuple[object, ...], name: str, daemon: bool
        ) -> None:
            started.append((target, args, name, daemon))

        def start(self) -> None:
            started.append(("started",))

    monkeypatch.setattr(threading, "Thread", FakeThread)
    monkeypatch.setattr(local_speech, "problem", lambda spec: "not downloaded")
    local_speech.preload("parakeet:v3")
    assert started == []
    monkeypatch.setattr(local_speech, "problem", lambda spec: None)
    local_speech.preload("parakeet:v3")
    assert started == [
        (local_speech._run, ("parakeet:v3", None), "speech-model", True),
        ("started",),
    ]


def test_run_without_the_runtime_explains_the_missing_extra(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(local_speech, "_model", None)
    monkeypatch.setattr(local_speech, "python_supported", lambda: True)
    monkeypatch.setattr(local_speech, "runtime_available", lambda: False)
    with pytest.raises(LocalSpeechError) as caught:
        local_speech._run("parakeet:v3", b"")
    assert str(caught.value) == local_speech.NO_RUNTIME
    assert caught.value.detail == local_speech.NO_RUNTIME


def test_nothing_installs_python_packages_at_runtime() -> None:
    for name in ("install_runtime", "runtime_pins", "_installer"):
        assert not hasattr(local_speech, name), name


def test_local_transcription_runs_the_model_off_the_event_loop(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    calls: list[tuple[str, bytes | None, int, str]] = []

    def fake_run(
        spec: str, pcm: bytes | None, rate: int = local_speech.RATE, language_hint: str = ""
    ) -> str:
        calls.append((spec, pcm, rate, language_hint))
        return "open safari" if pcm is not None else ""

    monkeypatch.setattr(local_speech, "_run", fake_run)
    transcription = LocalTranscription("parakeet:v3", "ko")
    asyncio.run(transcription.warm())
    text = asyncio.run(transcription.transcribe(b"\x00\x01", 16_000))
    assert text == "open safari"
    assert calls == [
        ("parakeet:v3", None, local_speech.RATE, ""),
        ("parakeet:v3", b"\x00\x01", 16_000, "ko"),
    ]
    assert transcription.last_ms >= 0.0


def test_language_follows_the_user(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(sys, "platform", "linux")
    monkeypatch.setenv("OPENDIVE_SPEECH_LANGUAGE", "fr-FR")
    assert local_speech.language(("en", "de", "es", "fr")) == "fr"
    monkeypatch.delenv("OPENDIVE_SPEECH_LANGUAGE")
    monkeypatch.setenv("LANG", "de_DE.UTF-8")
    assert local_speech.language(("en", "de")) == "de"
    assert local_speech.language(("xx",)) == "xx"
