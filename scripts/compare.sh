#!/usr/bin/env bash
# Compare direct Sail Research API vs the Vercel proxy.
#
# Usage:
#   SAIL_API_KEY=sk-... ./scripts/compare.sh
#   PROXY_BASE=https://sail-api-proxy.vercel.app/v1 ROUNDS=20 ./scripts/compare.sh
#
# Env:
#   SAIL_API_KEY   optional; when set, runs authenticated /models, chat, and SSE tests
#   PROXY_BASE     default https://sail-api-proxy.vercel.app/v1
#   DIRECT_BASE    default https://api.sailresearch.com/v1
#   MODEL          default: auto-detected from the first /models entry
#   ROUNDS         default 10  (GET /models latency samples)
#   CHAT_ROUNDS    default 5   (non-streaming chat samples)
#   SSE_ROUNDS     default 3   (streaming samples)
#   TIMEOUT        default 180 (curl --max-time seconds)
set -uo pipefail

DIRECT_BASE="${DIRECT_BASE:-https://api.sailresearch.com/v1}"
PROXY_BASE="${PROXY_BASE:-https://sail-api-proxy.vercel.app/v1}"
ROUNDS="${ROUNDS:-10}"
CHAT_ROUNDS="${CHAT_ROUNDS:-5}"
SSE_ROUNDS="${SSE_ROUNDS:-3}"
TIMEOUT="${TIMEOUT:-180}"
MODEL="${MODEL:-}"
API_KEY="${SAIL_API_KEY:-}"

if ! command -v curl >/dev/null 2>&1; then
  echo "curl is required" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
chmod 700 "$TMP"
TSV="$TMP/samples.tsv"
: > "$TSV"

CURL_AUTH=()
if [[ -n "$API_KEY" ]]; then
  if [[ "$API_KEY" =~ [\"\\] ]]; then
    echo "SAIL_API_KEY contains characters unsafe for the curl config file" >&2
    exit 1
  fi
  umask 077
  printf 'header = "Authorization: Bearer %s"\n' "$API_KEY" > "$TMP/curl.cfg"
  CURL_AUTH=(--config "$TMP/curl.cfg")
  MODE="authenticated"
else
  MODE="unauthenticated"
fi

say() { printf '%s\n' "$*"; }

# measure <endpoint-label> <target> <base> <method> <path> [json-body]
measure() {
  local ep="$1" target="$2" base="$3" method="$4" path="$5" data="${6:-}"
  local out="$TMP/${ep}_${target}_body"
  local hdr="$TMP/${ep}_${target}_hdr"
  local err="$TMP/${ep}_${target}_err"
  local args=(-X "$method" -o "$out" -D "$hdr" -sS
    --connect-timeout 10 --max-time "$TIMEOUT"
    -w '%{http_code}\t%{time_starttransfer}\t%{time_total}')
  if [[ -n "$data" ]]; then
    args+=(-H 'Content-Type: application/json' --data-binary "$data")
  fi
  local m
  if [[ ${#CURL_AUTH[@]} -gt 0 ]]; then
    m="$(curl "${CURL_AUTH[@]}" "${args[@]}" "${base}${path}" 2>"$err")" || true
  else
    m="$(curl "${args[@]}" "${base}${path}" 2>"$err")" || true
  fi
  local code ttfb total
  IFS=$'\t' read -r code ttfb total <<<"${m:-000	0	0}"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ep" "$target" "$code" "$ttfb" "$total" "$path" >> "$TSV"
  cp "$out" "$TMP/last_${target}_body" 2>/dev/null || true
  cp "$hdr" "$TMP/last_${target}_hdr" 2>/dev/null || true
}

# One connectivity probe first so the summary can show headers.
measure "models" "direct" "$DIRECT_BASE" "GET" "/models"
measure "models" "proxy" "$PROXY_BASE" "GET" "/models"

if [[ "$MODE" == "unauthenticated" ]]; then
  say "SAIL_API_KEY not set: only connectivity + status/header consistency is measured."
  say "Set SAIL_API_KEY to test authenticated /models, chat completions, and SSE."
fi

for _ in $(seq 2 "$ROUNDS"); do
  measure "models" "direct" "$DIRECT_BASE" "GET" "/models"
  measure "models" "proxy" "$PROXY_BASE" "GET" "/models"
done

if [[ "$MODE" == "authenticated" ]]; then

  if [[ -z "$MODEL" ]]; then
    MODEL="$(python3 - "$TMP/last_direct_body" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
    print(data["data"][0]["id"])
except Exception:
    pass
PY
)"
  fi

  if [[ -z "$MODEL" ]]; then
    say "Could not auto-detect MODEL from /models; set MODEL=... to run chat + SSE tests."
  else
    say "Using model: $MODEL"
    CHAT_BODY="$(python3 - "$MODEL" <<'PY'
import json, sys
print(json.dumps({"model": sys.argv[1], "messages": [{"role": "user", "content": "Reply with OK."}], "max_tokens": 8, "stream": False}))
PY
)"
    for _ in $(seq 1 "$CHAT_ROUNDS"); do
      measure "chat" "direct" "$DIRECT_BASE" "POST" "/chat/completions" "$CHAT_BODY"
      measure "chat" "proxy" "$PROXY_BASE" "POST" "/chat/completions" "$CHAT_BODY"
    done

    say ""
    say "SSE probe (first chunk, first event, max gap, total):"
    for target in direct proxy; do
      base="$DIRECT_BASE"
      [[ "$target" == "proxy" ]] && base="$PROXY_BASE"
      for _ in $(seq 1 "$SSE_ROUNDS"); do
        res="$(SAIL_API_KEY="$API_KEY" python3 "$(dirname "$0")/sse_probe.py" "$base" "$MODEL" 32 "$TIMEOUT")"
        say "  $target: $res"
      done
    done
  fi
fi

say ""
say "Response headers (/v1/models, proxy):"
if [[ -f "$TMP/last_proxy_hdr" ]]; then
  tr -d '\r' < "$TMP/last_proxy_hdr" | grep -iE '^(HTTP/|cache-control|cdn-cache-control|vercel-cdn-cache-control|x-vercel-|content-type|server)' || true
else
  say "  (no response captured)"
fi
say ""
say "Request body check (last proxy /v1/models body):"
head -c 400 "$TMP/last_proxy_body" 2>/dev/null || true
say ""
say ""
say "Latency summary (ms):"
python3 - "$TSV" "$MODE" <<'PY'
import math, sys

tsv, mode = sys.argv[1], sys.argv[2]
rows = []
for line in open(tsv):
    ep, target, code, ttfb, total, path = line.rstrip("\n").split("\t")
    try:
        code_i = int(code)
    except ValueError:
        code_i = 0
    try:
        ttfb_f, total_f = float(ttfb) * 1000, float(total) * 1000
    except ValueError:
        ttfb_f = total_f = float("nan")
    rows.append((ep, target, code_i, ttfb_f, total_f))

def pct(vals, p):
    if not vals:
        return float("nan")
    s = sorted(vals)
    k = max(0, min(len(s) - 1, math.ceil(p / 100 * len(s)) - 1))
    return s[k]

def is_ok(code):
    return code == 200 if mode == "authenticated" else code == 401

print("| endpoint | target | n | success | status codes | ttfb p50 | ttfb p95 | total p50 | total p95 | total max |")
print("|---|---|---:|---:|---|---:|---:|---:|---:|---:|")
seen = []
for ep, target, *_ in rows:
    if (ep, target) not in seen:
        seen.append((ep, target))
for ep, target in seen:
    rs = [r for r in rows if r[0] == ep and r[1] == target]
    codes = sorted({r[2] for r in rs})
    ok = sum(1 for r in rs if is_ok(r[2]))
    ttfbs = [r[3] for r in rs if not math.isnan(r[3])]
    totals = [r[4] for r in rs if not math.isnan(r[4])]
    fmt = lambda v: "n/a" if math.isnan(v) else f"{v:.0f}"
    print(f"| {ep} | {target} | {len(rs)} | {ok}/{len(rs)} | {','.join(map(str, codes))} | "
          f"{fmt(pct(ttfbs, 50))} | {fmt(pct(ttfbs, 95))} | {fmt(pct(totals, 50))} | {fmt(pct(totals, 95))} | "
          f"{fmt(max(totals) if totals else float('nan'))} |")
PY
