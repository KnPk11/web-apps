#!/usr/bin/env python3
"""
Shared NVIDIA Build LLM client for StoryCards (review worker + story fetcher).

Self-healing behaviour:
  * A model that errors (400 DEGRADED / 404 / 429 / 5xx / timeout) is put into a
    cooldown that doubles on each consecutive failure (60s -> 15min cap), or
    honours Retry-After. Nothing is sent to it while it is cooling down.
  * Requests fail over immediately to the next candidate model, so a single
    outage no longer causes a retry storm.
  * When every candidate is cooling, chat() returns None instantly without any
    network call; callers can use all_unavailable()/seconds_until_available()
    to sleep instead of spinning.
  * A cooled-down model is re-tested by the next real request (preferred
    models are always tried first, so the primary is picked up again as soon as
    it recovers). probe() runs a tiny live test of every candidate.

Config (env / .env):
  NVIDIA_BASE_URL, NVIDIA_API_KEY, NVIDIA_MODEL            primary (existing)
  NVIDIA_FALLBACK_MODELS   comma-separated, in preference order (optional)

Run `python3 llm_client.py` to probe all candidates and print their status.
"""

import json
import os
import random
import time
import urllib.error
import urllib.request

DEFAULT_PRIMARY = 'nvidia/nemotron-3-ultra-550b-a55b'
DEFAULT_FALLBACKS = (
    'nvidia/nemotron-3.5-lightning-30b-a3b,'
    'z-ai/glm-5.3-flash,'
    'minimaxai/minimax-m3.1-flash'
)
MIN_COOLDOWN = 60.0
MAX_COOLDOWN = 900.0

_state = {}        # model -> {'fails': int, 'until': float, 'error': str}
_last_used = [None]


def _cfg():
    base = os.environ.get('NVIDIA_BASE_URL', 'https://integrate.api.nvidia.com/v1')
    key = os.environ.get('NVIDIA_API_KEY', '')
    primary = os.environ.get('NVIDIA_MODEL', DEFAULT_PRIMARY)
    fallbacks = os.environ.get('NVIDIA_FALLBACK_MODELS', DEFAULT_FALLBACKS)
    models = []
    for m in [primary] + [x.strip() for x in fallbacks.split(',')]:
        if m and m not in models:
            models.append(m)
    return base, key, models


def _log(msg):
    print(f'[LLM] {msg}', flush=True)


def _mark_bad(model, reason, retry_after=None):
    st = _state.setdefault(model, {'fails': 0, 'until': 0.0, 'error': ''})
    st['fails'] += 1
    cooldown = retry_after if retry_after else min(MIN_COOLDOWN * (2 ** (st['fails'] - 1)), MAX_COOLDOWN)
    cooldown = min(cooldown, MAX_COOLDOWN) * random.uniform(1.0, 1.15)
    st['until'] = time.time() + cooldown
    st['error'] = reason
    _log(f'{model} unavailable ({reason}); cooling down {cooldown:.0f}s (failure #{st["fails"]})')


def _mark_ok(model):
    st = _state.get(model)
    if st and st['fails']:
        _log(f'{model} recovered')
    _state[model] = {'fails': 0, 'until': 0.0, 'error': ''}


def available_models():
    now = time.time()
    return [m for m in _cfg()[2] if _state.get(m, {}).get('until', 0.0) <= now]


def all_unavailable():
    return not available_models()


def seconds_until_available():
    now = time.time()
    untils = [_state.get(m, {}).get('until', 0.0) for m in _cfg()[2]]
    return max(0.0, min(untils) - now) if untils else 0.0


def _call(model, messages, max_tokens, temperature, timeout):
    """Return (text, error). error is None on success; empty text is a soft failure."""
    base, key, _ = _cfg()
    payload = json.dumps({
        'model': model,
        'messages': messages,
        'max_tokens': max_tokens,
        'temperature': temperature,
    }).encode('utf-8')
    req = urllib.request.Request(
        f'{base}/chat/completions',
        data=payload,
        headers={
            'Content-Type': 'application/json',
            'Authorization': f'Bearer {key}',
            'User-Agent': 'StoryCardsLLM/2.0',
        },
        method='POST',
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            data = json.loads(resp.read().decode('utf-8'))
        content = (data['choices'][0]['message'].get('content') or '').strip()
        return content, None
    except urllib.error.HTTPError as e:
        detail = ''
        try:
            detail = e.read().decode('utf-8', 'replace')[:160].replace('\n', ' ')
        except Exception:
            pass
        retry_after = None
        hdr = e.headers.get('Retry-After', '') if e.headers else ''
        if hdr.isdigit():
            retry_after = float(hdr)
        return None, (f'HTTP {e.code} {e.reason} {detail}'.strip(), retry_after)
    except (urllib.error.URLError, TimeoutError, OSError, json.JSONDecodeError, KeyError, IndexError) as e:
        return None, (f'{type(e).__name__}: {e}', None)


def chat(prompt, system=None, max_tokens=256, temperature=0.7, timeout=60, pacing_delay=3.0, validate=None):
    """Send a chat request, failing over across healthy models. Returns text or None."""
    messages = []
    if system:
        messages.append({'role': 'system', 'content': system})
    messages.append({'role': 'user', 'content': prompt})

    if not _cfg()[1]:
        _log('No NVIDIA_API_KEY configured')
        return None

    primary = _cfg()[2][0]
    for model in available_models():
        if pacing_delay:
            time.sleep(pacing_delay)
        # Fallbacks are often reasoning models that spend tokens thinking before
        # answering, so give them a much larger budget than the primary needs.
        budget = max_tokens if model == primary else min(max(max_tokens * 8, 3000), 6000)
        call_timeout = timeout if model == primary else min(timeout, 30)
        text, err = _call(model, messages, budget, temperature, call_timeout)
        if err is not None:
            reason, retry_after = err
            _mark_bad(model, reason, retry_after)
            continue
        if not text:
            # Model answered but produced no content (e.g. reasoning exhausted max_tokens).
            _log(f'{model} returned empty content; trying next model')
            continue
        if validate is not None and not validate(text):
            # Model is up but its answer is unusable (e.g. no verdict); try the next one.
            _log(f'{model} returned an unusable answer; trying next model')
            continue
        _mark_ok(model)
        if _last_used[0] != model:
            _log(f'Now using {model}')
            _last_used[0] = model
        return text

    return None


def probe(models=None, timeout=20):
    """Tiny live test of each candidate. Updates health state; returns [(model, ok, secs, note)]."""
    results = []
    messages = [{'role': 'user', 'content': 'Reply with the single word OK.'}]
    for model in (models or _cfg()[2]):
        t0 = time.time()
        text, err = _call(model, messages, 512, 0.0, timeout)
        dt = time.time() - t0
        if err is not None:
            _mark_bad(model, err[0], err[1])
            results.append((model, False, dt, err[0]))
        elif not text:
            results.append((model, False, dt, 'empty content'))
        else:
            _mark_ok(model)
            results.append((model, True, dt, text[:40]))
    return results


if __name__ == '__main__':
    env_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), '.env')
    if os.path.exists(env_path):
        with open(env_path) as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith('#') and '=' in line:
                    k, v = line.split('=', 1)
                    os.environ.setdefault(k.strip(), v.strip().strip('"\''))
    for model, ok, dt, note in probe():
        print(f'{"OK  " if ok else "FAIL"} {dt:5.1f}s  {model}  {note}')
