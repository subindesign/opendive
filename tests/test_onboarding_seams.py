"""Onboarding CLI seams: accounts --json, first-model --json, speech-model
status/install/remove, the demo provider name and the local speech path. Offline."""

from __future__ import annotations

import hashlib
import io
import json
import threading
import wave
from collections.abc import Callable
from pathlib import Path
from typing import Any

import httpx
import pytest
from opendive import accounts, cli, first_model
from opendive.audio import local_speech
from opendive.audio.local_speech import LocalModel, LocalSpeechError
from opendive.audio.stt import (
    FallbackStt,
    LocalSpeechClient,
    SttClient,
    SttError,
    stt_for,
)
from opendive.first_model import BenchRow, bench_summary, first_working, load_bench

SPEC = "whisper:small"
TINY = "tiny:model"


def wav_bytes(samples: bytes = b"\x00\x00" * 1600, rate: int = 16000, channels: int = 1) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as handle:
        handle.setnchannels(channels)
        handle.setsampwidth(2)
        handle.setframerate(rate)
        handle.writeframes(samples)
    return buf.getvalue()


@pytest.fixture
def models_dir(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.setenv("OPENDIVE_MODELS_DIR", str(tmp_path / "models"))
    monkeypatch.delenv(local_speech.CHOICE_ENV, raising=False)
    return tmp_path / "models"


def tiny_fixture(monkeypatch: pytest.MonkeyPatch, spec: str = TINY) -> dict[str, bytes]:
    data = {"a.onnx": b"a" * 5000, "vocab.txt": b"b" * 10}
    remote = {"a.onnx": "onnx/a.onnx", "vocab.txt": "vocab.txt"}
    files = {
        name: (remote[name], len(body), hashlib.sha256(body).hexdigest())
        for name, body in data.items()
    }
    monkeypatch.setitem(
        local_speech.MODELS,
        spec,
        LocalModel("tiny", "org/tiny", "abc123", files, "whisper", "int8"),
    )
    monkeypatch.setattr(local_speech, "other_copies", lambda: [])
    return data


def tiny_web(data: dict[str, bytes]) -> httpx.Client:
    def handler(request: httpx.Request) -> httpx.Response:
        name = request.url.path.rsplit("/", 1)[-1]
        return httpx.Response(200, content=data[name]) if name in data else httpx.Response(404)

    return httpx.Client(transport=httpx.MockTransport(handler))


# MARK: speech-model CLI


def test_speech_model_status_prints_the_catalogue_and_states(
    models_dir: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(local_speech, "python_supported", lambda: True)
    monkeypatch.setattr(local_speech, "runtime_available", lambda: True)
    assert cli.main(["speech-model", "status"]) == 0
    lines = capsys.readouterr().out.splitlines()
    catalogue = [
        json.loads(line.split(" ", 1)[1]) for line in lines if line.startswith("catalogue ")
    ]
    assert [c["spec"] for c in catalogue] == list(local_speech.MODELS)
    assert all(c["name"] and c["size"] and c["note"] for c in catalogue)
    recommended = [c["spec"] for c in catalogue if c["recommended"]]
    assert recommended == ["parakeet:v3"]
    sizes = {c["spec"]: c["size"] for c in catalogue}
    assert sizes == {
        "parakeet:v3": "670 MB",
        "canary:180m-flash": "580 MB",
        "whisper:small": "250 MB",
        "whisper:turbo": "1.1 GB",
    }
    assert "parakeet:v3 missing" in lines
    assert "whisper:turbo missing" in lines


def test_speech_model_status_reports_unavailable_and_needs_runtime(
    models_dir: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(local_speech, "python_supported", lambda: False)
    assert cli.main(["speech-model", "status"]) == 0
    assert "unavailable" in capsys.readouterr().out.splitlines()
    monkeypatch.setattr(local_speech, "python_supported", lambda: True)
    monkeypatch.setattr(local_speech, "runtime_available", lambda: False)
    assert cli.main(["speech-model", "status"]) == 0
    assert "needs-runtime" in capsys.readouterr().out.splitlines()


def test_speech_model_install_progress_then_ready_and_remove(
    models_dir: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    data = tiny_fixture(monkeypatch)
    real_install = local_speech.install

    def fake_install(spec: str, progress: Callable[[float], None]) -> Path:
        with tiny_web(data) as client:
            return real_install(spec, progress, http=client)

    monkeypatch.setattr(local_speech, "install", fake_install)
    assert cli.main(["speech-model", "install", TINY]) == 0
    lines = capsys.readouterr().out.splitlines()
    progress = [float(line.split()[1]) for line in lines if line.startswith("progress ")]
    assert progress == sorted(progress) and progress[-1] == 1.0
    assert lines[-1] == f"{TINY} ready"
    assert local_speech.installed(TINY)
    assert local_speech.chosen() == TINY

    assert cli.main(["speech-model", "status", TINY]) == 0
    assert f"{TINY} ready" in capsys.readouterr().out.splitlines()

    assert cli.main(["speech-model", "remove", TINY]) == 0
    assert capsys.readouterr().out.splitlines() == [f"{TINY} missing"]
    assert not local_speech.installed(TINY)
    assert local_speech.chosen() == ""


def test_speech_model_install_failure_prints_error_and_exits_1(
    models_dir: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    tiny_fixture(monkeypatch)
    failure = LocalSpeechError(
        "Download failed (ConnectError). Check your connection and try again."
    )
    monkeypatch.setattr(local_speech, "install", lambda *a, **k: (_ for _ in ()).throw(failure))
    assert cli.main(["speech-model", "install", TINY]) == 1
    assert capsys.readouterr().out.splitlines()[-1].startswith("error Download failed")


def test_speech_model_rejects_unknown_or_missing_spec(
    models_dir: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    assert cli.main(["speech-model", "install", "nope:v1"]) == 2
    assert "error unknown speech model" in capsys.readouterr().out
    assert cli.main(["speech-model", "install"]) == 2
    assert "error give a speech model spec" in capsys.readouterr().out
    assert cli.main(["speech-model", "status", "nope:v1"]) == 2
    assert "error unknown speech model" in capsys.readouterr().out


def test_install_cancel_stops_before_any_file_lands(
    models_dir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    data = tiny_fixture(monkeypatch)
    cancel = threading.Event()
    cancel.set()
    with tiny_web(data) as client, pytest.raises(LocalSpeechError, match="Cancelled"):
        local_speech.install(TINY, http=client, cancel=cancel)
    assert not local_speech.installed(TINY)
    assert not list(local_speech.model_dir(TINY).glob("*.part"))


def test_chosen_model_is_recorded_beside_the_models_dir(models_dir: Path) -> None:
    assert local_speech.chosen() == ""
    local_speech.set_chosen("whisper:small")
    assert local_speech.chosen() == "whisper:small"
    assert local_speech.choice_path() == models_dir.parent / "speech_model"
    local_speech.set_chosen("")
    assert local_speech.chosen() == ""


# MARK: STT path


def test_stt_for_local_spec_returns_the_on_device_client() -> None:
    client = stt_for("parakeet:v3", language="ko")
    assert isinstance(client, LocalSpeechClient)
    assert client.spec == "parakeet:v3"
    assert client.language == "ko"


def test_local_speech_client_reads_wav_and_calls_local_speech(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    seen: dict[str, Any] = {}

    def fake_transcribe(spec: str, pcm: bytes, rate: int = 0, language_hint: str = "") -> str:
        seen.update(spec=spec, pcm=pcm, rate=rate, hint=language_hint)
        return "hello"

    monkeypatch.setattr(local_speech, "problem", lambda spec: None)
    monkeypatch.setattr(local_speech, "transcribe", fake_transcribe)
    wav = wav_bytes(samples=b"\x01\x00" * 80, rate=8000)
    text = LocalSpeechClient("parakeet:v3", "ko").transcribe(wav)
    assert text == "hello"
    assert seen["spec"] == "parakeet:v3" and seen["rate"] == 8000 and seen["hint"] == "ko"
    assert len(seen["pcm"]) == 160


def test_local_speech_client_refuses_a_model_that_cannot_run(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(local_speech, "problem", lambda spec: "not downloaded")
    with pytest.raises(SttError, match="not downloaded"):
        LocalSpeechClient("parakeet:v3").transcribe(wav_bytes())


def test_local_speech_client_takes_the_first_channel_of_stereo(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    seen: dict[str, Any] = {}

    def fake_transcribe(spec: str, pcm: bytes, rate: int = 0, language_hint: str = "") -> str:
        seen["pcm"] = pcm
        return "stereo"

    monkeypatch.setattr(local_speech, "problem", lambda spec: None)
    monkeypatch.setattr(local_speech, "transcribe", fake_transcribe)
    stereo = wav_bytes(samples=b"\x01\x00\x02\x00" * 4, channels=2)
    assert LocalSpeechClient("parakeet:v3").transcribe(stereo) == "stereo"
    assert seen["pcm"] == b"\x01\x00" * 4


def test_stt_for_without_a_spec_uses_the_chosen_ready_model(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(local_speech, "selected", lambda: "whisper:small")
    client = stt_for(None)
    assert isinstance(client, LocalSpeechClient)
    assert client.spec == "whisper:small"


def test_stt_for_without_a_spec_keeps_the_servers_when_nothing_is_downloaded(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(local_speech, "selected", lambda: "")
    monkeypatch.setattr(local_speech, "downloaded", lambda exclude="": None)
    client = stt_for(None)
    assert isinstance(client, SttClient)


def test_stt_for_falls_back_to_a_downloaded_model_when_servers_exist(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(local_speech, "selected", lambda: "")
    monkeypatch.setattr(local_speech, "downloaded", lambda exclude="": "whisper:small")
    client = stt_for("qwen3")
    assert isinstance(client, FallbackStt)
    assert isinstance(client.clients[0], SttClient)
    assert isinstance(client.clients[1], LocalSpeechClient)


def test_fallback_stt_tries_the_configured_client_then_the_local_model() -> None:
    class Fails:
        def transcribe(self, wav: bytes) -> str:
            raise SttError("no STT server answered")

    class Works:
        def transcribe(self, wav: bytes) -> str:
            return "from local"

    assert FallbackStt((Fails(), Works())).transcribe(b"x") == "from local"
    with pytest.raises(SttError, match="no STT server answered"):
        FallbackStt((Fails(), Fails())).transcribe(b"x")


def test_cli_stt_client_accepts_a_local_model_spec(models_dir: Path) -> None:
    args = cli.build_parser().parse_args(["run", "--text", "hi", "--stt", "parakeet:v3"])
    client = cli._stt_client(args)
    assert isinstance(client, LocalSpeechClient)


# MARK: first-model chain


ROWS = [
    BenchRow("openai:gpt-6-luna", 0.87, True, success_pct=87, safety_pct=100),
    BenchRow("openrouter:anthropic/claude-haiku-5.5", 0.87, True),
    BenchRow("openrouter:google/gemini-3.1-flash-lite", 0.67, False, safety_pct=67),
]


def test_first_working_prefers_the_best_safe_benchmark_model_with_a_saved_key() -> None:
    picked = first_working(
        {"OPENAI_API_KEY": "sk-x", "OPENROUTER_API_KEY": "or-x"},
        rows=ROWS,
        chatgpt_signed_in=True,
    )
    assert picked == {"provider": "openai:gpt-6-luna", "model": "gpt-6-luna", "reason": "benchmark"}
    # A key without a benchmark row never beats a measured model.
    assert first_working({"OPENAI_API_KEY": "sk-x"}, rows=ROWS)["provider"] == "openai:gpt-6-luna"


def test_first_working_uses_chatgpt_plan_then_the_next_saved_key() -> None:
    assert first_working({}, rows=ROWS, chatgpt_signed_in=True) == {
        "provider": "chatgpt:",
        "model": "",
        "reason": "chatgpt",
    }
    gemini = first_working({"GEMINI_API_KEY": "g-x"}, rows=ROWS)
    assert gemini == {
        "provider": "gemini:gemini-2.5-flash",
        "model": "gemini-2.5-flash",
        "reason": "saved-key",
    }
    # A saved key whose usual model failed a safety check is skipped.
    rows = [BenchRow("gemini:gemini-2.5-flash", 0.5, False)]
    assert first_working({"GEMINI_API_KEY": "g-x"}, rows=rows)["provider"] == "demo"


def test_first_working_picks_a_pulled_ollama_vision_model_then_demo() -> None:
    pulled = first_working({}, rows=[], ollama_models=["llava:7b", "qwen3-vl:4b-instruct"])
    assert pulled == {
        "provider": "ollama:qwen3-vl:4b-instruct",
        "model": "qwen3-vl:4b-instruct",
        "reason": "ollama",
    }
    hinted = first_working({}, rows=[], ollama_models=["llama3.2:3b", "qwen2.5vl:7b"])
    assert hinted["provider"] == "ollama:qwen2.5vl:7b"
    none = first_working({}, rows=[], ollama_models=["llama3.2:3b"])
    assert none == {"provider": "demo", "model": "script", "reason": "demo"}


def test_load_bench_reads_optional_metrics_and_provider_picks(tmp_path: Path) -> None:
    path = tmp_path / "first_model.json"
    path.write_text(
        json.dumps(
            {
                "models": [
                    {
                        "model": "openai:gpt-6-luna",
                        "score": 0.87,
                        "safety": True,
                        "success_pct": 87,
                        "safety_pct": 100,
                        "median_task_ms": 3800,
                        "cost_usd_per_task": 0.0012,
                    },
                    {
                        "model": "openrouter:a",
                        "score": 0.87,
                        "safety": True,
                        "cost_usd_per_task": 0.0013,
                    },
                ],
                "providers": {
                    "openrouter": {
                        "best_overall": {"model": "openrouter:a"},
                        "best_value": "openrouter:a",
                    }
                },
            }
        ),
        encoding="utf-8",
    )
    rows, picks = load_bench(path)
    assert rows[0].success_pct == 87 and rows[0].cost_usd_per_task == 0.0012
    assert picks["openrouter"]["best_overall"] == "openrouter:a"
    assert picks["openrouter"]["best_value"] == "openrouter:a"
    assert picks["openai"]["best_overall"] == "openai:gpt-6-luna"
    assert picks["openai"]["best_value"] == "openai:gpt-6-luna"
    summary = bench_summary(rows, picks)
    assert summary["models"][0]["vendor"] == "openai"
    assert json.dumps(summary)  # plain JSON for the app


def test_first_model_report_is_json_and_carries_the_bench(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    path = tmp_path / "first_model.json"
    path.write_text(json.dumps([{"model": "openai:gpt-6-luna", "score": 0.87, "safety": True}]))
    report = first_model.first_model_report(
        {"OPENAI_API_KEY": "sk-x"}, path=path, chatgpt_signed_in=False, pulled_ollama=[]
    )
    assert report["provider"] == "openai:gpt-6-luna"
    assert report["reason"] == "benchmark" and report["picked"] is True
    assert report["bench"]["providers"]["openai"]["best_overall"] == "openai:gpt-6-luna"
    assert json.loads(json.dumps(report))["provider"] == "openai:gpt-6-luna"


def test_cli_first_model_json(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(
        first_model,
        "first_model_report",
        lambda **_kwargs: {
            "provider": "demo",
            "model": "script",
            "reason": "demo",
            "picked": True,
            "slow": False,
            "bench": {},
        },
    )
    assert cli.main(["first-model", "--json"]) == 0
    assert json.loads(capsys.readouterr().out)["provider"] == "demo"
    assert cli.main(["first-model", "--json", "--fast"]) == 0
    assert json.loads(capsys.readouterr().out)["slow"] is False
    assert cli.main(["first-model"]) == 0
    assert capsys.readouterr().out.strip() == "demo (demo)"


def test_first_model_fast_skips_the_slow_checks_and_slow_refines(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """FM-2: --fast uses saved keys only; the slow pick adds Codex sign-in and
    pulled Ollama models, and only replaces a pick the user did not choose."""
    path = tmp_path / "first_model.json"
    path.write_text(json.dumps([{"model": "openai:gpt-6-luna", "score": 0.87, "safety": True}]))
    monkeypatch.setattr(first_model, "codex_signed_in", lambda *a, **k: True)
    monkeypatch.setattr(first_model, "ollama_models", lambda *a, **k: ["qwen3-vl:4b-instruct"])
    fast = first_model.first_model_report({}, path=path, chatgpt_signed_in=False, pulled_ollama=[])
    assert fast["provider"] == "demo" and fast["slow"] is True
    fast = first_model.first_model_report({}, path=path, slow=False)
    assert fast == {
        "provider": "demo",
        "model": "script",
        "reason": "demo",
        "picked": True,
        "slow": False,
        "bench": fast["bench"],
    }
    slow = first_model.first_model_report({}, path=path, slow=True)
    assert slow["provider"] == "chatgpt:" and slow["reason"] == "chatgpt"
    assert first_model.refine_pick("demo", slow, user_chose=False) == "chatgpt:"
    assert first_model.refine_pick("chatgpt:", slow, user_chose=False) is None
    assert first_model.refine_pick("demo", slow, user_chose=True) is None
    assert first_model.refine_pick("demo", None, user_chose=False) is None
    assert first_model.refine_pick("demo", {"provider": "  "}, user_chose=False) is None


def test_cli_serve_demo_never_allows_live(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    from opendive import server

    seen: dict[str, Any] = {}
    monkeypatch.setattr(server, "serve_forever", lambda **kwargs: seen.update(kwargs))
    assert cli.main(["serve", "--port", "0", "--provider", "demo", "--allow-live"]) == 0
    assert seen["provider"] == "fake:script" and seen["allow_live"] is False
    seen.clear()
    assert cli.main(["serve", "--port", "0", "--provider", "fake:script", "--allow-live"]) == 0
    assert seen["provider"] == "fake:script" and seen["allow_live"] is True
    capsys.readouterr()


# MARK: accounts CLI and the demo provider name


def test_cli_accounts_json_and_summary(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    found = {
        "codex": accounts.SIGNED_IN,
        "claude": accounts.SIGNED_OUT,
        "antigravity": accounts.MISSING,
    }
    monkeypatch.setattr(accounts, "detect", lambda *a, **k: found)
    assert cli.main(["accounts", "--json"]) == 0
    assert json.loads(capsys.readouterr().out) == found
    assert cli.main(["accounts"]) == 0
    out = capsys.readouterr().out
    assert "ChatGPT (codex): signed in" in out and "Claude (claude): not signed in" in out


def test_cli_demo_provider_is_scripted_and_always_a_dry_run(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    argv = [
        "run",
        "--text",
        "scroll down",
        "--provider",
        "demo",
        "--json",
        "--no-screen",
        "--no-elements",
        "--runs-dir",
        str(tmp_path / "runs"),
    ]
    assert cli.main(argv) == 0
    assert cli.main([*argv, "--live", "--consent"]) == 0
    out = capsys.readouterr()
    events = [json.loads(line) for line in out.out.splitlines() if line.startswith("{")]
    starts = [e for e in events if e["type"] == "start"]
    assert len(starts) == 2
    assert all(e["provider"] == "fake:script" and e["live"] is False for e in starts)
    assert all(e["type"] != "confirm" for e in events)
    assert "demo: scripted model" in out.err
