"""The orchestrator waits on a 503 and gives up on a photo after a few 500s."""

import socket
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from io import BytesIO

import instructor
import pytest
from fastapi.testclient import TestClient
from openai import AsyncOpenAI
from PIL import Image

from fineshyt_ai.domain import preference
from fineshyt_ai.models import llm
from fineshyt_ai.transports.http.app import app


def describe(port, monkeypatch) -> int:
    client = AsyncOpenAI(base_url=f"http://127.0.0.1:{port}/v1/", api_key="x", max_retries=0)
    monkeypatch.setattr(
        llm, "client", instructor.from_openai(client, mode=instructor.Mode.JSON)
    )
    buf = BytesIO()
    Image.new("RGB", (8, 8)).save(buf, "JPEG")
    files = {"file": ("a.jpg", buf.getvalue(), "image/jpeg")}
    return TestClient(app).post("/api/v1/curate", files=files).status_code


def test_a_stopped_model_is_unavailable(monkeypatch):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    assert describe(port, monkeypatch) == 503


@pytest.mark.parametrize("loading, status", [(True, 503), (False, 500)])
def test_a_loading_model_is_unavailable_but_a_crashing_one_failed(loading, status, monkeypatch):
    class Model(BaseHTTPRequestHandler):
        def do_POST(self):
            self.rfile.read(int(self.headers["content-length"]))
            if loading:
                self.send_error(503)
            else:
                # Dies on the photo, and refuses connections from then on.
                server.socket.close()
                self.connection.close()

        def log_message(self, *args):
            pass

    server = HTTPServer(("127.0.0.1", 0), Model)
    port = server.server_port
    serve = server.serve_forever if loading else server.handle_request
    threading.Thread(target=serve, daemon=True).start()
    try:
        assert describe(port, monkeypatch) == status
    finally:
        if loading:
            server.shutdown()
        server.server_close()


def test_scoring_before_there_is_a_taste_model_is_quiet(monkeypatch, caplog):
    monkeypatch.setattr(preference.pref_model, "load", lambda: None)
    res = TestClient(app).post("/api/v1/preference/score", json={"embeddings": [[0.0] * 768]})
    assert res.status_code == 400
    assert not [r for r in caplog.records if r.levelname == "ERROR"]
