#!/usr/bin/env python3
"""Measure SSE delivery through an OpenAI-compatible /v1 endpoint.

Usage: SAIL_API_KEY=... sse_probe.py <base_url> <model> [max_tokens] [timeout_s]

Prints one JSON object with status, TTFB, time to first SSE event, total time,
largest gap between received chunks, event count, and [DONE] presence.
The API key is sent only in the Authorization header and never printed.
"""

import http.client
import json
import os
import ssl
import sys
import time
import urllib.parse


def probe(base_url, api_key, model, max_tokens, timeout):
    url = base_url.rstrip("/") + "/chat/completions"
    parsed = urllib.parse.urlsplit(url)
    if parsed.scheme not in ("http", "https"):
        raise SystemExit("base_url must be http(s)://...")
    path = parsed.path + (("?" + parsed.query) if parsed.query else "")
    payload = json.dumps(
        {
            "model": model,
            "messages": [{"role": "user", "content": "Count from 1 to 10, one number per line."}],
            "max_tokens": max_tokens,
            "stream": True,
        }
    ).encode()

    headers = {
        "Content-Type": "application/json",
        "Accept": "text/event-stream",
        "Authorization": "Bearer " + api_key,
        "Content-Length": str(len(payload)),
    }

    start = time.monotonic()
    if parsed.scheme == "https":
        conn = http.client.HTTPSConnection(
            parsed.hostname,
            parsed.port or 443,
            timeout=timeout,
            context=ssl.create_default_context(),
        )
    else:
        conn = http.client.HTTPConnection(parsed.hostname, parsed.port or 80, timeout=timeout)
    try:
        conn.request("POST", path, body=payload, headers=headers)
        resp = conn.getresponse()
    except Exception as exc:  # noqa: BLE001
        return {"error": f"{type(exc).__name__}: {exc}", "status": None}

    result = {
        "status": resp.status,
        "ttfb_ms": None,
        "first_event_ms": None,
        "total_ms": None,
        "max_gap_ms": 0.0,
        "events": 0,
        "done": False,
        "bytes": 0,
    }

    first_byte = None
    last_chunk = None
    first_event = None
    total_bytes = 0
    buffer_tail = ""
    try:
        while True:
            chunk = resp.read1(4096) if hasattr(resp, "read1") else resp.read(4096)
            if not chunk:
                break
            now = time.monotonic()
            if first_byte is None:
                first_byte = now
            if last_chunk is not None:
                gap = (now - last_chunk) * 1000
                if gap > result["max_gap_ms"]:
                    result["max_gap_ms"] = round(gap, 2)
            last_chunk = now
            total_bytes += len(chunk)
            text = buffer_tail + chunk.decode("utf-8", "replace")
            # Count complete "data:" lines; keep the last partial line.
            lines = text.split("\n")
            buffer_tail = lines.pop()
            for line in lines:
                line = line.rstrip("\r")
                if line.startswith("data:"):
                    data = line[5:].strip()
                    if data and data != "[DONE]":
                        result["events"] += 1
                        if first_event is None:
                            first_event = now
                    elif data == "[DONE]":
                        result["done"] = True
        if first_byte is not None:
            # resp.read1 returns on first network chunk; read() may buffer more,
            # so TTFB is rounded to when the first body chunk reached us.
            result["ttfb_ms"] = round((first_byte - start) * 1000, 2)
        if first_event is not None:
            result["first_event_ms"] = round((first_event - start) * 1000, 2)
        result["total_ms"] = round((time.monotonic() - start) * 1000, 2)
        result["bytes"] = total_bytes
    except Exception as exc:  # noqa: BLE001
        result["error"] = f"{type(exc).__name__}: {exc}"
        result["bytes"] = total_bytes
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass
    return result


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    api_key = os.environ.get("SAIL_API_KEY", "")
    if not api_key:
        raise SystemExit("SAIL_API_KEY environment variable is required")
    base_url, model = sys.argv[1], sys.argv[2]
    max_tokens = int(sys.argv[3]) if len(sys.argv) > 3 else 32
    timeout = float(sys.argv[4]) if len(sys.argv) > 4 else 180.0
    print(json.dumps(probe(base_url, api_key, model, max_tokens, timeout)))


if __name__ == "__main__":
    main()
