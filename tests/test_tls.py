"""V2.5: wss:// — the brain server speaks TLS when given a certificate."""

from __future__ import annotations

import json
import shutil
import ssl
import subprocess
from pathlib import Path

import pytest
from opendive.server import SESSION_PATH, port_of, start_server, tls_context
from websockets.asyncio.client import connect


def _self_signed(tmp_path: Path) -> tuple[Path, Path]:
    cert, key = tmp_path / "cert.pem", tmp_path / "key.pem"
    subprocess.run(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-nodes",
            "-keyout",
            str(key),
            "-out",
            str(cert),
            "-days",
            "1",
            "-subj",
            "/CN=localhost",
        ],
        check=True,
        capture_output=True,
    )
    return cert, key


@pytest.mark.asyncio
async def test_wss_serves_the_session_with_tls(tmp_path: Path) -> None:
    if shutil.which("openssl") is None:
        pytest.skip("openssl is not installed")
    cert, key = _self_signed(tmp_path)
    server = await start_server(
        port=0, provider="fake:script", tls=tls_context(str(cert), str(key))
    )
    try:
        port = port_of(server)
        # The self-signed cert is its own CA here (cafile pins it). Hostname
        # checking is off only because the cert's CN is `localhost` while the
        # test dials 127.0.0.1.
        client_ctx = ssl.create_default_context(cafile=str(cert))
        client_ctx.check_hostname = False
        async with connect(f"wss://127.0.0.1:{port}{SESSION_PATH}", ssl=client_ctx) as ws:
            await ws.send(
                json.dumps(
                    {
                        "v": 1,
                        "type": "session.create",
                        "data": {"app": "test", "version": "0.1.0"},
                    }
                )
            )
            reply = json.loads(await ws.recv())
            assert reply["type"] == "session.created"
    finally:
        server.close()
