#!/usr/bin/env python3
"""NVIDIA Build latency and responsiveness benchmark server.

Uses the key in .env when the browser does not send one. The key is never
written back in a response. Persists observed endpoint health (live,
decommissioned 404/410, degraded 400, queue timeout) in model_health.json so
the UI can visibly flag or disregard dead endpoints across sessions.
"""

import json
import os
import re
import socket
import socketserver
import ssl
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from http.server import SimpleHTTPRequestHandler
from urllib.parse import urlparse

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
STATIC_DIR = os.path.join(BASE_DIR, "static")
HEALTH_PATH = os.path.join(BASE_DIR, "model_health.json")
PORT = 8585
MODELS_URL = "https://integrate.api.nvidia.com/v1/models"
CHAT_URL = "https://integrate.api.nvidia.com/v1/chat/completions"
MODEL_ID = re.compile(r"^[A-Za-z0-9_./:-]{3,160}$")
MAX_MODELS = 100
MAX_PROMPT = 500
MAX_TOKENS_CAP = 768

NON_CHAT_TOKENS = (
    "embed",
    "rerank",
    "clip",
    "parse",
    "detector",
    "diffusion",
    "deplot",
    "gliner",
    "starcoder2",
)

DECOMMISSIONED_LIFECYCLE_VALUES = {
    "decommissioned",
    "deprecated",
    "retired",
    "sunset",
    "end_of_life",
    "eol",
    "inactive",
    "disabled",
    "removed",
}

CATEGORY_ORDER = {"chat": 0, "reasoning": 1, "code": 2, "other": 3}

MODE_PROFILES = {
    "fast": {"workers": 4, "stagger_s": 0.25, "pacing_s": 0.0, "timeout_s": 20, "retries_429": 1, "retries_5xx": 0},
    "normal": {"workers": 2, "stagger_s": 0.6, "pacing_s": 0.0, "timeout_s": 30, "retries_429": 1, "retries_5xx": 0},
    "slow": {"workers": 1, "stagger_s": 0.0, "pacing_s": 2.2, "timeout_s": 45, "retries_429": 2, "retries_5xx": 1},
}

env_path = os.path.join(BASE_DIR, ".env")
if os.path.exists(env_path):
    with open(env_path, encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            os.environ.setdefault(key.strip(), value.strip().strip("'\""))

_catalog_lock = threading.Lock()
_catalog = {"at": 0.0, "models": []}
_health_lock = threading.Lock()


def _load_health_disk() -> dict:
    if not os.path.exists(HEALTH_PATH):
        return {}
    try:
        with open(HEALTH_PATH, encoding="utf-8") as handle:
            data = json.loads(handle.read())
            return data if isinstance(data, dict) else {}
    except Exception:
        return {}


_health = _load_health_disk()


def _record_health(result: dict) -> None:
    model_id = result.get("model")
    if not model_id:
        return
    state = result.get("healthState") or ("live" if result.get("ok") else "error")
    # Do not overwrite a known model state with a local rate-limit or missing-key failure
    if state in ("rate_limited", "auth_error"):
        return
    entry = {
        "state": state,
        "statusCode": result.get("statusCode"),
        "ttft_ms": result.get("ttft_ms"),
        "error": result.get("error") or "",
        "at": int(time.time()),
    }
    with _health_lock:
        _health[model_id] = entry
        snapshot = dict(_health)
    try:
        tmp_path = HEALTH_PATH + ".tmp"
        with open(tmp_path, "w", encoding="utf-8") as handle:
            json.dump(snapshot, handle, indent=2)
        os.replace(tmp_path, HEALTH_PATH)
    except Exception:
        pass


def server_key() -> str:
    return os.environ.get("NVIDIA_API_KEY", "").strip()


def categorise(model_id: str, item: dict) -> str:
    low = model_id.lower()
    if any(bit in low for bit in ("guard", "safety", "translate", "riva", "calibration", "topic-control", "reward")):
        return "other"
    if any(bit in low for bit in ("code", "coder", "starcoder", "codestral")):
        return "code"
    if item.get("supports_thinking") or any(
        bit in low for bit in ("reason", "ultra", "super", "glm", "gemma-4", "kimi", "deepseek", "qwen4", "thinking")
    ):
        return "reasoning"
    return "chat"


def display_name(model_id: str) -> str:
    return model_id.split("/")[-1].replace("-", " ")


def _api_reported_decommissioned(item: dict) -> bool:
    if item.get("decommissioned") is True or item.get("deprecated") is True or item.get("retired") is True:
        return True
    for field in ("status", "state", "lifecycle", "lifecycle_stage"):
        val = str(item.get(field) or "").strip().lower()
        if val in DECOMMISSIONED_LIFECYCLE_VALUES:
            return True
    return False


def _attach_health(models: list) -> list:
    with _health_lock:
        health_map = dict(_health)
    enriched = []
    for m in models:
        copy = dict(m)
        observed = health_map.get(copy["id"])
        if copy.get("api_decommissioned"):
            copy["health"] = {
                "state": "decommissioned",
                "statusCode": 410,
                "error": "Reported as decommissioned in NVIDIA /v1/models metadata",
                "at": int(time.time()),
            }
        elif observed:
            copy["health"] = observed
        else:
            copy["health"] = None
        enriched.append(copy)
    return enriched


def fetch_live_models(api_key: str) -> list:
    headers = {"Authorization": f"Bearer {api_key}"} if api_key else {}
    request = urllib.request.Request(MODELS_URL, headers=headers)
    with urllib.request.urlopen(request, context=ssl.create_default_context(), timeout=15) as response:
        payload = json.loads(response.read().decode("utf-8"))
    models = []
    for item in payload.get("data", []):
        model_id = item.get("id") or ""
        if not model_id or not MODEL_ID.match(model_id):
            continue
        endpoints = item.get("supported_endpoints")
        if isinstance(endpoints, list) and endpoints and "/v1/chat/completions" not in endpoints:
            continue
        low = model_id.lower()
        if any(bit in low for bit in NON_CHAT_TOKENS):
            continue
        provider = model_id.split("/")[0] if "/" in model_id else "nvidia"
        category = categorise(model_id, item)
        models.append({
            "id": model_id,
            "name": display_name(model_id),
            "provider": provider,
            "category": category,
            "supports_thinking": bool(item.get("supports_thinking")),
            "context_window": item.get("context_window"),
            "api_decommissioned": _api_reported_decommissioned(item),
        })
    models.sort(key=lambda model: (CATEGORY_ORDER.get(model["category"], 9), model["id"]))
    return models


def catalog(api_key: str, force: bool = False) -> list:
    now = time.time()
    with _catalog_lock:
        if not force and _catalog["models"] and now - _catalog["at"] < 600:
            return _attach_health(_catalog["models"])
    try:
        models = fetch_live_models(api_key)
    except Exception as exc:
        print("model catalogue error:", type(exc).__name__)
        with _catalog_lock:
            return _attach_health(_catalog["models"])
    with _catalog_lock:
        if models:
            _catalog["models"] = models
            _catalog["at"] = now
        return _attach_health(_catalog["models"] or models)


def _blank(model_id: str, code: int, error: str, health_state: str = "error", retries: int = 0) -> dict:
    return {
        "model": model_id,
        "ok": False,
        "statusCode": code,
        "healthState": health_state,
        "error": error[:200],
        "ttft_ms": None,
        "answer_ms": None,
        "total_ms": None,
        "tokens": None,
        "tokens_estimated": False,
        "tps": None,
        "used_reasoning": False,
        "thinking_only": False,
        "retries": retries,
        "snippet": "",
    }


def _classify_http_error(code: int, raw_detail: str) -> tuple[str, str]:
    """Return (human_error, health_state)."""
    low = (raw_detail or "").lower()
    if code in (401, 403):
        msg = "API key rejected by NVIDIA (401)" if code == 401 else "Account lacks permission for this endpoint (403)"
        return msg, "auth_error"
    if code == 410 or "decommission" in low or "deprecated" in low or "end of life" in low:
        return f"Decommissioned / retired on NVIDIA Build (HTTP {code})", "decommissioned"
    if code == 404:
        if "not found for account" in low or "specified function in account" in low:
            return "Decommissioned / unprovisioned on NVIDIA free tier (404 function not found)", "decommissioned"
        if "404 page not found" in low:
            return "Decommissioned or unsupported /v1/chat/completions route (404)", "decommissioned"
        return f"Model endpoint not found (404). {raw_detail}".strip(), "decommissioned"
    if code == 400 and "degraded" in low:
        return "Upstream NVIDIA function degraded and disabled (400)", "degraded"
    if code == 429:
        return "Rate limited by NVIDIA Build (429 Too Many Requests)", "rate_limited"
    if code in (502, 503, 504):
        return f"Upstream NVIDIA gateway busy or failed (HTTP {code})", "gateway_error"
    cleaned = raw_detail.strip()
    return (f"HTTP {code}: {cleaned}" if cleaned else f"HTTP {code}"), "error"


def _extract_error_detail(exc: urllib.error.HTTPError) -> tuple[str, float | None]:
    retry_after = None
    if exc.headers:
        hdr = exc.headers.get("Retry-After", "")
        if hdr and hdr.strip().isdigit():
            retry_after = min(float(hdr.strip()), 15.0)
    detail = ""
    try:
        raw = exc.read().decode("utf-8", errors="ignore")
        detail = raw.strip()
        parsed = json.loads(raw)
        if isinstance(parsed, dict):
            extracted = parsed.get("detail") or parsed.get("message") or parsed.get("error") or detail
            if isinstance(extracted, dict):
                extracted = extracted.get("message") or extracted.get("detail") or json.dumps(extracted)
            detail = str(extracted)
    except Exception:
        if not detail:
            detail = str(exc.reason or "")
    return detail.replace("\n", " ").strip(), retry_after


def _read_stream(response):
    ttft = None
    first_at = None
    answer_ms = None
    text = ""
    reasoning = ""
    usage_tokens = None
    started = time.perf_counter()
    while True:
        raw = response.readline()
        if not raw:
            break
        line = raw.decode("utf-8", errors="ignore").strip()
        if not line.startswith("data:"):
            continue
        data = line[5:].strip()
        if data == "[DONE]":
            break
        if not data:
            continue
        try:
            chunk = json.loads(data)
        except json.JSONDecodeError:
            continue
        usage = chunk.get("usage") or {}
        if usage.get("completion_tokens"):
            usage_tokens = int(usage["completion_tokens"])
        choices = chunk.get("choices") or []
        delta = choices[0].get("delta", {}) if choices else {}
        piece = delta.get("content") or ""
        thought = delta.get("reasoning_content") or delta.get("reasoning") or ""
        now = time.perf_counter()
        if piece or thought:
            if ttft is None:
                first_at = now
                ttft = (now - started) * 1000
            if piece and answer_ms is None:
                answer_ms = (now - started) * 1000
            text += piece
            reasoning += thought
    finished = time.perf_counter()
    return ttft, answer_ms, first_at, finished, started, text, reasoning, usage_tokens


def _execute_probe(
    model_id: str,
    api_key: str,
    prompt: str,
    max_tokens: int,
    timeout_s: int,
    include_usage: bool = True,
    retries_429: int = 1,
    retries_5xx: int = 0,
    attempt_count: int = 0,
) -> dict:
    if not api_key:
        return _blank(model_id, 401, "No API key configured on scratch-pc or browser", health_state="auth_error")

    body = {
        "model": model_id,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "temperature": 0.2,
        "stream": True,
    }
    if include_usage:
        body["stream_options"] = {"include_usage": True}

    request = urllib.request.Request(
        CHAT_URL,
        data=json.dumps(body).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {api_key}",
            "Accept": "text/event-stream",
        },
    )
    try:
        with urllib.request.urlopen(request, context=ssl.create_default_context(), timeout=timeout_s) as response:
            ttft, answer_ms, first_at, finished, started, text, reasoning, usage_tokens = _read_stream(response)
            status = response.status
    except urllib.error.HTTPError as exc:
        detail, retry_after = _extract_error_detail(exc)
        if include_usage and exc.code in (400, 422) and "stream_options" in detail.lower():
            return _execute_probe(
                model_id,
                api_key,
                prompt,
                max_tokens,
                timeout_s,
                include_usage=False,
                retries_429=retries_429,
                retries_5xx=retries_5xx,
                attempt_count=attempt_count,
            )
        if exc.code == 429 and retries_429 > 0:
            wait_s = retry_after if retry_after is not None else (4.0 if attempt_count == 0 else 8.0)
            time.sleep(wait_s)
            return _execute_probe(
                model_id,
                api_key,
                prompt,
                max_tokens,
                timeout_s,
                include_usage=include_usage,
                retries_429=retries_429 - 1,
                retries_5xx=retries_5xx,
                attempt_count=attempt_count + 1,
            )
        if exc.code in (502, 503, 504) and retries_5xx > 0:
            time.sleep(2.5)
            return _execute_probe(
                model_id,
                api_key,
                prompt,
                max_tokens,
                timeout_s,
                include_usage=include_usage,
                retries_429=retries_429,
                retries_5xx=retries_5xx - 1,
                attempt_count=attempt_count + 1,
            )
        msg, hstate = _classify_http_error(exc.code, detail)
        return _blank(model_id, exc.code, msg, health_state=hstate, retries=attempt_count)
    except (TimeoutError, socket.timeout):
        return _blank(
            model_id,
            0,
            f"NVIDIA free-tier queue timed out (>{timeout_s}s with no tokens)",
            health_state="timeout",
            retries=attempt_count,
        )
    except urllib.error.URLError as exc:
        if isinstance(exc.reason, (TimeoutError, socket.timeout)):
            return _blank(
                model_id,
                0,
                f"NVIDIA free-tier queue timed out (>{timeout_s}s with no tokens)",
                health_state="timeout",
                retries=attempt_count,
            )
        return _blank(model_id, 0, f"Network error: {exc.reason}", health_state="error", retries=attempt_count)
    except Exception as exc:
        return _blank(model_id, 0, f"{type(exc).__name__}: {exc}", health_state="error", retries=attempt_count)

    total_ms = (finished - started) * 1000
    clean_text = text.strip().replace("\n", " ")
    clean_reasoning = reasoning.strip().replace("\n", " ")
    used_reasoning = bool(clean_reasoning)
    thinking_only = bool(clean_reasoning and not clean_text)
    shown = clean_text or clean_reasoning

    estimated = usage_tokens is None
    tokens = usage_tokens
    if tokens is None and (clean_text or clean_reasoning):
        combined_len = len(clean_text) + len(clean_reasoning)
        tokens = max(1, round(combined_len / 4))

    gen_seconds = (finished - first_at) if first_at else total_ms / 1000
    if gen_seconds < 0.05:
        gen_seconds = max(total_ms / 1000, 0.001)
    tps = round(tokens / gen_seconds, 1) if tokens and gen_seconds > 0 else None

    if thinking_only:
        snippet = f"[Thinking only — exhausted {max_tokens}-token budget] {clean_reasoning[:140]}"
    else:
        snippet = shown[:180]

    ok = bool(shown or tokens)
    return {
        "model": model_id,
        "ok": ok,
        "statusCode": status,
        "healthState": "live" if ok else "empty",
        "error": "" if ok else "Empty reply from model",
        "ttft_ms": round(ttft, 1) if ttft is not None else None,
        "answer_ms": round(answer_ms, 1) if answer_ms is not None else None,
        "total_ms": round(total_ms, 1),
        "tokens": tokens,
        "tokens_estimated": estimated and tokens is not None,
        "tps": tps,
        "used_reasoning": used_reasoning,
        "thinking_only": thinking_only,
        "retries": attempt_count,
        "snippet": snippet,
    }


def probe_model(model_id: str, api_key: str, prompt: str, max_tokens: int, profile: dict, stagger_delay: float = 0.0) -> dict:
    if stagger_delay > 0:
        time.sleep(stagger_delay)
    res = _execute_probe(
        model_id=model_id,
        api_key=api_key,
        prompt=prompt,
        max_tokens=max_tokens,
        timeout_s=profile["timeout_s"],
        include_usage=True,
        retries_429=profile["retries_429"],
        retries_5xx=profile["retries_5xx"],
    )
    _record_health(res)
    return res


def opencode_fragment(model_ids: list) -> dict:
    return {
        "provider": {
            "nvidia": {
                "npm": "@ai-sdk/openai-compatible",
                "name": "NVIDIA Build",
                "options": {
                    "baseURL": "https://integrate.api.nvidia.com/v1",
                    "apiKey": "nvapi-YOUR_KEY",
                },
                "models": {model_id: {"name": display_name(model_id)} for model_id in model_ids},
            }
        }
    }


class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=STATIC_DIR, **kwargs)

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        super().end_headers()

    def do_GET(self):
        path = urlparse(self.path).path
        if path == "/api/status":
            self._send_json({"key": bool(server_key())})
            return
        if path == "/api/models":
            self._send_json({"models": catalog(server_key())})
            return
        super().do_GET()

    def do_POST(self):
        path = urlparse(self.path).path
        length = int(self.headers.get("Content-Length", 0) or 0)
        if length > 100_000:
            self._send_json({"error": "Request too large"}, 413)
            return
        raw = self.rfile.read(length).decode("utf-8") if length else "{}"
        try:
            data = json.loads(raw or "{}")
        except json.JSONDecodeError:
            data = {}
        if not isinstance(data, dict):
            data = {}

        if path == "/api/models":
            if data.get("clearHealth"):
                with _health_lock:
                    _health.clear()
                try:
                    if os.path.exists(HEALTH_PATH):
                        os.remove(HEALTH_PATH)
                except Exception:
                    pass
            self._send_json({"models": catalog(self._key(data), force=True)})
            return
        if path == "/api/probe":
            self._probe(data)
            return
        if path == "/api/opencode-config":
            models = [model for model in data.get("models", []) if isinstance(model, str) and MODEL_ID.match(model)]
            self._send_json({
                "config": opencode_fragment(models[:MAX_MODELS]),
                "note": "Merge this provider into the existing OpenCode file. Do not replace the whole file.",
            })
            return
        self.send_error(404, "Not found")

    def _key(self, data: dict) -> str:
        sent = data.get("apiKey")
        if isinstance(sent, str) and sent.strip():
            return sent.strip()
        return server_key()

    def _probe(self, data: dict):
        api_key = self._key(data)
        requested = data.get("models") if isinstance(data.get("models"), list) else []
        models = []
        for model in requested:
            if isinstance(model, str) and MODEL_ID.match(model) and model not in models:
                models.append(model)
            if len(models) >= MAX_MODELS:
                break

        mode_name = str(data.get("mode") or "normal").strip().lower()
        if mode_name not in MODE_PROFILES:
            mode_name = "normal"
        profile = MODE_PROFILES[mode_name]

        prompt = data.get("prompt") if isinstance(data.get("prompt"), str) else ""
        prompt = prompt.strip()[:MAX_PROMPT] or "Reply with exactly five words about backups."
        try:
            max_tokens = int(data.get("maxTokens") or 384)
        except (TypeError, ValueError):
            max_tokens = 384
        max_tokens = max(32, min(MAX_TOKENS_CAP, max_tokens))

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()
        self._event({"type": "start", "total": len(models), "mode": mode_name})
        if not models:
            self._event({"type": "end", "timestamp": time.strftime("%H:%M:%S")})
            return

        if profile["workers"] <= 1:
            for idx, model in enumerate(models, 1):
                if not self._event({"type": "testing", "index": idx, "total": len(models), "model": model}):
                    return
                result = probe_model(model, api_key, prompt, max_tokens, profile)
                if not self._event({"type": "result", "done": idx, "total": len(models), "result": result}):
                    return
                if idx < len(models) and profile["pacing_s"] > 0:
                    time.sleep(profile["pacing_s"])
        else:
            done = 0
            workers = min(profile["workers"], len(models))
            stagger = profile["stagger_s"]
            with ThreadPoolExecutor(max_workers=workers) as pool:
                futures = [
                    pool.submit(
                        probe_model,
                        model,
                        api_key,
                        prompt,
                        max_tokens,
                        profile,
                        stagger_delay=(idx % workers) * stagger if idx < workers else 0.0,
                    )
                    for idx, model in enumerate(models)
                ]
                for future in as_completed(futures):
                    done += 1
                    if not self._event({"type": "result", "done": done, "total": len(models), "result": future.result()}):
                        return
        self._event({"type": "end", "timestamp": time.strftime("%H:%M:%S")})

    def _event(self, payload: dict) -> bool:
        try:
            self.wfile.write(f"data: {json.dumps(payload)}\n\n".encode("utf-8"))
            self.wfile.flush()
            return True
        except (BrokenPipeError, ConnectionResetError):
            return False

    def _send_json(self, obj, status=200):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        message = fmt % args
        if "apiKey" in message or "nvapi-" in message:
            return
        super().log_message("%s", message)


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


if __name__ == "__main__":
    os.makedirs(STATIC_DIR, exist_ok=True)
    httpd = None
    for _ in range(20):
        try:
            httpd = Server(("", PORT), Handler)
            break
        except OSError:
            time.sleep(0.3)
    if httpd is None:
        raise SystemExit(f"port {PORT} stayed busy")
    print(f"NVIDIA bench listening on 0.0.0.0:{PORT}")
    try:
        httpd.serve_forever()
    finally:
        httpd.server_close()
