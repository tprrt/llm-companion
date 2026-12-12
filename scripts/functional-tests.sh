#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only

# =============================================================================
# functional-tests.sh — Behavioral checks for a deployed llm-companion stack
#
# check-services.sh only proves each service is *up* (container health +
# HTTP 200 through Caddy). This script proves each service actually works:
# real inference through Ollama, a real search through SearXNG, real auth
# enforcement at the Caddy layer, real Ollama connectivity from inside
# the Open WebUI container, Open Terminal's network isolation, the
# post-quantum key exchange and TLS between the services.
#
# Self-contained: no sourcing, no sibling-file dependency, so it can run
# directly on a deployed host or be piped over ssh to one that doesn't have
# the repo checked out:
#   ssh myhost 'bash -s' < scripts/functional-tests.sh
#
# With cloud fallbacks (llm_fallback_providers), it also chats through
# /ollama/v1. --fallback-switch then stops Ollama for one request, which a
# cloud model must answer, and starts it again: the cloud provider gets
# that prompt.
#   ssh myhost 'bash -s -- --fallback-switch' < scripts/functional-tests.sh
#
# Run this on demand after any change to confirm nothing broke. It is
# heavier and slower than check-services.sh (a real inference call, a real
# web search), so it is not installed by Ansible and not run in CI, which
# has no live deployment to test against.
#
# Requires: a pulled Ollama model (run scripts/pull-models.sh first), and
# OLLAMA_API_KEY in $HOME/.config/ollama/api-key.env and SEARXNG_API_KEY in
# $HOME/.config/ollama/searxng-api-key.env (same as check-services.sh).
#
# Caveat: the SearXNG check can report no results if the host has no
# outbound internet access to reach upstream search engines — that is not
# necessarily a regression.
#
# Exits 0 only if all checks pass.
# =============================================================================

set -uo pipefail

FALLBACK_SWITCH=false
for arg in "$@"; do
    case "${arg}" in
        --fallback-switch) FALLBACK_SWITCH=true ;;
        *) printf 'Usage: %s [--fallback-switch]\n' "$0" >&2; exit 2 ;;
    esac
done

GREEN='\033[0;32m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'

OLLAMA_API_KEY=$(grep -s OLLAMA_API_KEY "$HOME/.config/ollama/api-key.env" | cut -d= -f2- || true)
SEARXNG_API_KEY=$(grep -s SEARXNG_API_KEY "$HOME/.config/ollama/searxng-api-key.env" | cut -d= -f2- || true)
# Caddy's own port, reachable from the host itself. -k because the localhost
# certificate comes from Caddy's local CA.
BASE_URL="https://localhost:8080"
TLS_OPTS=(-k)
# Open Terminal's port on the host (llm_terminal_port).
TERMINAL_PORT="${TERMINAL_PORT:-8000}"

if [[ -z "${OLLAMA_API_KEY}" ]]; then
    printf 'WARNING: no OLLAMA_API_KEY found at %s/.config/ollama/api-key.env — the authenticated Ollama checks below will fail with HTTP 401.\n' "${HOME}" >&2
fi
if [[ -z "${SEARXNG_API_KEY}" ]]; then
    printf 'WARNING: no SEARXNG_API_KEY found at %s/.config/ollama/searxng-api-key.env — the SearXNG check below will fail with HTTP 401.\n' "${HOME}" >&2
fi

rc=0

ok() {
    local name="$1"
    printf '%b[OK]%b    %s\n' "${GREEN}" "${NC}" "${name}"
}

fail() {
    local name="$1" detail="${2:-}"
    printf '%b[FAIL]%b  %s\n' "${RED}" "${NC}" "${name}"
    if [[ -n "${detail}" ]]; then
        printf '%s\n' "${detail}" | sed 's/^/         /'
    fi
    rc=1
}

# Prints "<body>\n<http_code>" for a Bearer-authenticated GET. Caller splits
# on the last newline. The token is fed to curl via -K - (config from
# stdin), not -H, so it never appears in ps/`/proc/*/cmdline`.
get_bearer() {
    local url="$1" maxtime="$2" key="${3:-${OLLAMA_API_KEY}}"
    printf 'header = "Authorization: Bearer %s"\n' "${key}" \
        | curl "${TLS_OPTS[@]}" -s --connect-timeout 5 --max-time "${maxtime}" -K - \
            -w '\n%{http_code}' "${url}" 2>/dev/null
}

# Prints "<body>\n<http_code>". Returns curl's own exit status (non-zero on
# timeout/connection failure — distinct from a non-200 HTTP response, which
# is reflected in the printed http_code instead).
post_json() {
    local url="$1" json="$2" maxtime="$3"
    local tmp
    tmp=$(mktemp)
    printf '%s' "${json}" > "${tmp}"
    printf 'header = "Authorization: Bearer %s"\n' "${OLLAMA_API_KEY}" \
        | curl "${TLS_OPTS[@]}" -s --connect-timeout 5 --max-time "${maxtime}" -K - \
            -H "Content-Type: application/json" --data-binary "@${tmp}" \
            -w '\n%{http_code}' "${url}" 2>/dev/null
    local curl_rc=$?
    rm -f "${tmp}"
    return "${curl_rc}"
}

step_ollama() {
    printf '%b── Ollama (inference) ──────────────────────────────%b\n' "${CYAN}" "${NC}"

    local raw tags_code tags_json
    raw=$(get_bearer "${BASE_URL}/ollama/api/tags" 10)
    tags_code="${raw##*$'\n'}"
    tags_json="${raw%$'\n'*}"

    if [[ "${tags_code}" != "200" ]]; then
        fail "Ollama — GET /api/tags" "GET /ollama/api/tags returned HTTP ${tags_code:-<no response>}. Raw reply: ${tags_json}"
        return
    fi

    local model
    model=$(printf '%s' "${tags_json}" | python3 -c '
import json, sys
try:
    models = json.load(sys.stdin).get("models", [])
    generative = [m for m in models if "embed" not in m["name"]]
    chosen = generative or models
    print(chosen[0]["name"] if chosen else "")
except Exception:
    print("")
')

    if [[ -z "${model}" ]]; then
        fail "Ollama — no model pulled" "Run './scripts/pull-models.sh' first, then re-run this check."
        return
    fi

    # think: false, as a reasoning model can think for minutes on a CPU;
    # models that cannot think accept it too.
    local gen_body
    gen_body=$(python3 -c '
import json, sys
print(json.dumps({"model": sys.argv[1], "prompt": "Say OK.", "stream": False, "think": False}))
' "${model}")

    local gen_raw curl_rc
    gen_raw=$(post_json "${BASE_URL}/ollama/api/generate" "${gen_body}" 180)
    curl_rc=$?

    if [[ ${curl_rc} -ne 0 ]]; then
        fail "Ollama — generate (${model})" "curl failed (exit ${curl_rc}) — request may have timed out during cold model load."
        return
    fi

    local gen_code gen_json
    gen_code="${gen_raw##*$'\n'}"
    gen_json="${gen_raw%$'\n'*}"

    if [[ "${gen_code}" != "200" ]]; then
        fail "Ollama — generate (${model})" "HTTP ${gen_code}. Raw reply: ${gen_json}"
        return
    fi

    local error response
    error=$(printf '%s' "${gen_json}" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("error", ""))
except Exception:
    print("")
')
    response=$(printf '%s' "${gen_json}" | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin).get("response", ""))
except Exception:
    print("")
')

    if [[ -n "${error}" ]]; then
        fail "Ollama — generate (${model})" "Ollama returned an error: ${error}"
        return
    fi

    if [[ -z "${response}" ]]; then
        fail "Ollama — generate (${model})" "Empty .response field. Raw reply: ${gen_json}"
        return
    fi

    ok "Ollama — generate (${model}) — got a non-empty response"

    # Unload the model so running this check doesn't leave VRAM/RAM state
    # changed on a constrained host that wasn't already running it.
    local unload_body
    unload_body=$(python3 -c '
import json, sys
print(json.dumps({"model": sys.argv[1], "keep_alive": 0}))
' "${model}")
    post_json "${BASE_URL}/ollama/api/generate" "${unload_body}" 15 >/dev/null 2>&1 || true
}

step_searxng() {
    printf '%b── SearXNG (search) ────────────────────────────────%b\n' "${CYAN}" "${NC}"

    local raw code json count
    raw=$(get_bearer "${BASE_URL}/searxng/search?q=test&format=json" 20 "${SEARXNG_API_KEY}")
    code="${raw##*$'\n'}"
    json="${raw%$'\n'*}"

    if [[ "${code}" != "200" ]]; then
        fail "SearXNG — search" "HTTP ${code:-<no response>}. Raw reply: ${json}"
        return
    fi

    count=$(printf '%s' "${json}" | python3 -c '
import json, sys
try:
    print(len(json.load(sys.stdin).get("results", [])))
except Exception:
    print(0)
')

    if [[ "${count}" -gt 0 ]]; then
        ok "SearXNG — search returned ${count} result(s)"
    else
        fail "SearXNG — search returned no results" "This can also mean the host lacks outbound internet access to reach upstream search engines, not necessarily a regression."
    fi
}

step_open_webui() {
    printf '%b── Open WebUI ──────────────────────────────────────%b\n' "${CYAN}" "${NC}"

    local raw code body
    raw=$(curl "${TLS_OPTS[@]}" -s --connect-timeout 5 --max-time 10 -w '\n%{http_code}' "${BASE_URL}/" 2>/dev/null)
    code="${raw##*$'\n'}"
    body="${raw%$'\n'*}"

    if [[ "${code}" == "200" ]] && printf '%s' "${body}" | grep -qi '<html'; then
        ok "Open WebUI — frontend served (HTTP ${code})"
    else
        fail "Open WebUI — frontend served" "HTTP ${code:-<no response>}. First 200 bytes: $(printf '%s' "${body}" | head -c 200)"
    fi

    # The admin account is created at deploy time and sign-ups stay off. The
    # body must be valid, or Open WebUI rejects it before checking that; if
    # sign-ups are open, this creates a pending account.
    code=$(curl "${TLS_OPTS[@]}" -s --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -d "{\"name\":\"probe\",\"email\":\"probe-${RANDOM}@example.invalid\",\"password\":\"$(head -c 18 /dev/urandom | base64)\"}" \
        "${BASE_URL}/api/v1/auths/signup" 2>/dev/null)
    if [[ "${code}" == "403" ]]; then
        ok "Open WebUI — sign-up refused (HTTP ${code})"
    else
        fail "Open WebUI — sign-up refused" "Expected HTTP 403, got HTTP ${code:-<no response>}"
    fi

    local exec_out exec_last
    # Each Ollama URL, with its key when it has one (Ollama hosts).
    exec_out=$(podman exec llm-companion-open-webui python3 -c '
import json, os, urllib.request
urls = os.environ.get("OLLAMA_BASE_URLS") or os.environ.get("OLLAMA_BASE_URL", "")
configs = json.loads(os.environ.get("OLLAMA_API_CONFIGS") or "{}")
status = []
for i, base in enumerate(u for u in urls.split(";") if u):
    req = urllib.request.Request(base.rstrip("/") + "/api/tags")
    key = configs.get(str(i), {}).get("key")
    if key:
        req.add_header("Authorization", "Bearer " + key)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            status.append(str(r.status))
    except Exception as e:
        print("ERROR: " + base + ": " + str(e))
        status.append("error")
print(" ".join(status) if status else "ERROR: no Ollama URL in the container")
' 2>&1)
    # Take the last line: stray stderr noise (e.g. a podman/cgroup warning)
    # can precede the real result without meaning the check failed.
    exec_last="${exec_out##*$'\n'}"

    if [[ "${exec_last}" =~ ^200( 200)*$ ]]; then
        ok "Open WebUI — reaches Ollama internally (${exec_last//200/HTTP 200})"
    else
        fail "Open WebUI — reaches Ollama internally" "${exec_out}"
    fi
}

step_open_terminal() {
    printf '%b── Open Terminal ───────────────────────────────────%b\n' "${CYAN}" "${NC}"

    # Open WebUI reaches Open Terminal's Caddy through the host and checks
    # its certificate; any HTTP status proves the connection, the API key is
    # not needed for that.
    local out
    out=$(podman exec llm-companion-open-webui python3 -c '
import sys, urllib.error, urllib.request
try:
    urllib.request.urlopen(sys.argv[1], timeout=10)
    print("reached")
except urllib.error.HTTPError:
    print("reached")
except Exception as e:
    print("ERROR: " + str(e))
' "https://host.containers.internal:${TERMINAL_PORT}/openapi.json" 2>&1)
    if [[ "${out##*$'\n'}" == "reached" ]]; then
        ok "Open Terminal — reached from Open WebUI (host.containers.internal:${TERMINAL_PORT})"
    else
        fail "Open Terminal — reached from Open WebUI" "${out}"
    fi

    # Its own network namespace: Ollama's own port, 11434, which has no
    # authentication, is neither on its localhost nor published on the host;
    # only the key check in front of it, 11435, is (checked below).
    out=$(podman exec llm-terminal-open-terminal python3 -c '
import socket
for host in ("127.0.0.1", "host.containers.internal"):
    try:
        socket.create_connection((host, 11434), timeout=5).close()
        print("open " + host)
    except OSError:
        pass
print("closed")
' 2>&1)
    if [[ "${out##*$'\n'}" == "closed" && "${out}" != *open* ]]; then
        ok "Open Terminal — cannot reach Ollama without its key (port 11434)"
    else
        fail "Open Terminal — cannot reach Ollama without its key (port 11434)" "${out}"
    fi

    # Ollama's pod is reachable from the host, so from Open Terminal too:
    # without the key, it must refuse it. The URLs as containers reach them.
    local url code urls=()
    read -ra urls <<< "$(podman exec llm-companion-open-webui printenv OLLAMA_BASE_URLS 2>/dev/null | tr ';' ' ')"
    [[ ${#urls[@]} -gt 0 ]] || fail "Open Terminal — refused by Ollama" "No OLLAMA_BASE_URLS in Open WebUI's container"
    for url in "${urls[@]}"; do
        # Open Terminal does not trust Ollama's CA: skip the check, the
        # point is the key.
        code=$(podman exec llm-terminal-open-terminal python3 -c '
import ssl, sys, urllib.error, urllib.request
try:
    urllib.request.urlopen(sys.argv[1] + "/api/tags", timeout=10, context=ssl._create_unverified_context())
    print(200)
except urllib.error.HTTPError as e:
    print(e.code)
except Exception as e:
    print("ERROR: " + str(e))
' "${url}" 2>&1)
        if [[ "${code##*$'\n'}" == "401" ]]; then
            ok "Open Terminal — refused by Ollama at ${url} (HTTP 401)"
        else
            fail "Open Terminal — refused by Ollama at ${url}" "Expected HTTP 401, got: ${code}"
        fi
    done
}

# expect_401 NAME URL [TOKEN]: GET URL, with TOKEN as Bearer token when
# given (even empty), and check that it is rejected.
expect_401() {
    local name="$1" url="$2" code
    local -a cmd=(curl "${TLS_OPTS[@]}" -s --connect-timeout 5 --max-time 10 -o /dev/null -w '%{http_code}')
    if [[ $# -gt 2 ]]; then
        code=$(printf 'header = "Authorization: Bearer %s"\n' "$3" | "${cmd[@]}" -K - "${url}" 2>/dev/null)
    else
        code=$("${cmd[@]}" "${url}" 2>/dev/null)
    fi
    if [[ "${code}" == "401" ]]; then
        ok "${name} (HTTP ${code})"
    else
        fail "${name}" "Expected HTTP 401, got HTTP ${code:-<no response>}"
    fi
}

step_auth() {
    printf '%b── Auth enforcement ────────────────────────────────%b\n' "${CYAN}" "${NC}"

    expect_401 "Auth — no Authorization header rejected" "${BASE_URL}/ollama/api/tags"
    expect_401 "Auth — wrong Bearer token rejected" "${BASE_URL}/ollama/api/tags" wrong-token
    # An empty entry in Caddy's OLLAMA_KEYS would let an empty token through.
    expect_401 "Auth — empty Bearer token rejected" "${BASE_URL}/ollama/api/tags" ""
    # The SearXNG route checks its own keys (SEARXNG_KEYS): same empty token
    # check, and the Ollama key must not open it.
    expect_401 "Auth — empty Bearer token rejected by SearXNG" "${BASE_URL}/searxng/" ""
    expect_401 "Auth — Ollama key rejected by SearXNG" "${BASE_URL}/searxng/" "${OLLAMA_API_KEY}"
}

# Clients that support it must get the hybrid post-quantum key exchange.
# Needs OpenSSL 3.5 or later on this host.
step_tls() {
    printf '%b── TLS key exchange ────────────────────────────────%b\n' "${CYAN}" "${NC}"

    local name="TLS — X25519MLKEM768 negotiated" out
    if ! command -v openssl >/dev/null; then
        fail "${name}" "openssl not found."
        return
    fi
    out=$(timeout 10 openssl s_client -connect localhost:8080 -servername localhost \
        -groups X25519MLKEM768 </dev/null 2>&1)
    if grep -q '^Negotiated TLS1.3 group: X25519MLKEM768$' <<< "${out}"; then
        ok "${name}"
    else
        fail "${name}" "$(grep -m1 -iE 'error|alert' <<< "${out}" || echo "no TLS 1.3 group reported")"
    fi

    # Inside the pod: each service serves TLS with a certificate Open WebUI
    # trusts, and PostgreSQL refuses a connection without it.
    out=$(podman exec llm-companion-open-webui python3 -c '
import os, ssl, urllib.error, urllib.request
import psycopg2
ctx = ssl.create_default_context()
for name, url in (("Open WebUI", "https://localhost:3000/health"),
                  ("SearXNG", "https://localhost:8888/"),
                  ("Tika", "https://localhost:9998/version")):
    try:
        urllib.request.urlopen(url, timeout=10, context=ctx)
    except urllib.error.HTTPError:
        pass
    except Exception as e:
        print(f"{name}: {e}")
url = os.environ["PGVECTOR_DB_URL"]
psycopg2.connect(url).close()
try:
    psycopg2.connect(url.split("?")[0] + "?sslmode=disable").close()
    print("PostgreSQL: accepted a connection without TLS")
except psycopg2.OperationalError:
    pass
print("done")
' 2>&1)
    if [[ "${out}" == "done" ]]; then
        ok "TLS — Open WebUI, SearXNG, Tika and PostgreSQL, checked; PostgreSQL refuses plain TCP"
    else
        fail "TLS — inside the pod" "${out}"
    fi
}

# The first generative model on Ollama, or nothing.
first_model() {
    get_bearer "${BASE_URL}/ollama/api/tags" 10 | sed '$d' | python3 -c '
import json, sys
try:
    models = [m["name"] for m in json.load(sys.stdin).get("models", [])]
    print(([m for m in models if "embed" not in m] or [""])[0])
except Exception:
    print("")
'
}

# fallback_chat NAME MODEL: chats through /ollama/v1 and sets ANSWERED_BY to
# the model in the reply, or fails NAME and returns 1.
ANSWERED_BY=""
fallback_chat() {
    local name="$1" model="$2" body raw code json
    ANSWERED_BY=""
    # reasoning_effort "none": no thinking, which can take minutes on a CPU.
    body=$(python3 -c '
import json, sys
print(json.dumps({"model": sys.argv[1], "reasoning_effort": "none", "max_tokens": 50,
                  "messages": [{"role": "user", "content": "Say OK."}]}))
' "${model}")
    if ! raw=$(post_json "${BASE_URL}/ollama/v1/chat/completions" "${body}" 180); then
        fail "${name}" "curl failed — no reply within 180 s"
        return 1
    fi
    code="${raw##*$'\n'}"
    json="${raw%$'\n'*}"
    if [[ "${code}" != "200" ]]; then
        fail "${name}" "HTTP ${code}. Raw reply: ${json}"
        return 1
    fi
    ANSWERED_BY=$(printf '%s' "${json}" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(d["model"] if (d["choices"][0]["message"].get("content") or "").strip() else "")
except Exception:
    print("")
')
    if [[ -z "${ANSWERED_BY}" ]]; then
        fail "${name}" "No answer in the reply: ${json}"
        return 1
    fi
}

ollama_healthy() {
    [[ "$(podman inspect --format '{{.State.Health.Status}}' llm-ollama-ollama 2>/dev/null)" == healthy &&
       "$(podman inspect --format '{{.State.Health.Status}}' llm-ollama-caddy 2>/dev/null)" == healthy ]]
}

step_fallback() {
    printf '%b── Cloud fallbacks (LiteLLM) ───────────────────────%b\n' "${CYAN}" "${NC}"

    local model
    model=$(first_model)
    if [[ -z "${model}" ]]; then
        fail "Fallback — no model pulled" "Run './scripts/pull-models.sh' first, then re-run this check."
        return
    fi

    fallback_chat "Fallback — chat through /ollama/v1 (${model})" "${model}" || return
    if [[ "${ANSWERED_BY}" != "${model}" ]]; then
        fail "Fallback — chat through /ollama/v1 (${model})" "Answered by ${ANSWERED_BY} while Ollama is up"
        return
    fi
    ok "Fallback — chat through /ollama/v1 answered by Ollama (${model})"

    # Cloud models answer only as fallbacks: a request that names one is
    # refused before it reaches the provider.
    local raw code
    raw=$(post_json "${BASE_URL}/ollama/v1/chat/completions" \
        '{"model": "cloud/any", "max_tokens": 5, "messages": [{"role": "user", "content": "Say OK."}]}' 30)
    code="${raw##*$'\n'}"
    if [[ "${code}" == "403" ]]; then
        ok "Fallback — a cloud model named in a request is refused (HTTP 403)"
    else
        fail "Fallback — a cloud model named in a request is refused" "HTTP ${code}, expected 403. Raw reply: ${raw%$'\n'*}"
    fi

    # Nor can a request bring its own fallbacks, or reach the cloud by making
    # Ollama fail: a broken image gets Ollama's error.
    local body
    body=$(python3 -c '
import json, sys
print(json.dumps({"model": sys.argv[1], "max_tokens": 5,
                  "fallbacks": ["cloud/any"], "messages": [{"role": "user", "content": "Say OK."}]}))
' "${model}")
    raw=$(post_json "${BASE_URL}/ollama/v1/chat/completions" "${body}" 30)
    code="${raw##*$'\n'}"
    if [[ "${code}" == "400" ]]; then
        ok "Fallback — a request with its own fallbacks is refused (HTTP 400)"
    else
        fail "Fallback — a request with its own fallbacks is refused" "HTTP ${code}, expected 400. Raw reply: ${raw%$'\n'*}"
    fi
    body=$(python3 -c '
import json, sys
print(json.dumps({"model": sys.argv[1] + ",cloud/any", "max_tokens": 5,
                  "messages": [{"role": "user", "content": "Say OK."}]}))
' "${model}")
    raw=$(post_json "${BASE_URL}/ollama/v1/chat/completions" "${body}" 30)
    code="${raw##*$'\n'}"
    if [[ "${code}" == "400" ]]; then
        ok "Fallback — a request naming several models is refused (HTTP 400)"
    else
        fail "Fallback — a request naming several models is refused" "HTTP ${code}, expected 400. Raw reply: ${raw%$'\n'*}"
    fi
    body=$(python3 -c '
import json, sys
print(json.dumps({"model": sys.argv[1], "max_tokens": 5, "messages": [{"role": "user", "content": [
    {"type": "text", "text": "Say OK."},
    {"type": "image_url", "image_url": {"url": "data:image/png;base64,AAAA"}}]}]}))
' "${model}")
    raw=$(post_json "${BASE_URL}/ollama/v1/chat/completions" "${body}" 60)
    code="${raw##*$'\n'}"
    if [[ "${code}" != "200" ]]; then
        ok "Fallback — a request Ollama refuses does not go to the cloud (HTTP ${code})"
    else
        fail "Fallback — a request Ollama refuses does not go to the cloud" "HTTP 200: ${raw%$'\n'*}"
    fi

    [[ "${FALLBACK_SWITCH}" == true ]] || return
    if ! systemctl --user cat llm-ollama >/dev/null 2>&1; then
        fail "Fallback — switch" "Ollama does not run on this host: stop it on its host instead"
        return
    fi

    # Ollama is started again even if this script stops early.
    trap 'systemctl --user start llm-ollama' EXIT
    systemctl --user stop llm-ollama
    if fallback_chat "Fallback — chat with Ollama stopped" "${model}"; then
        if [[ "${ANSWERED_BY}" == "${model}" ]]; then
            fail "Fallback — chat with Ollama stopped" "Answered by ${model} while Ollama is stopped"
        else
            ok "Fallback — chat with Ollama stopped answered by ${ANSWERED_BY}"
        fi
    fi
    systemctl --user start llm-ollama
    trap - EXIT

    for _ in $(seq 1 60); do
        ollama_healthy && break
        sleep 2
    done
    if ! ollama_healthy; then
        fail "Fallback — Ollama back" "llm-ollama is not healthy 120 s after its start"
        return
    fi
    # LiteLLM checks a URL that did not answer again after 10 s.
    sleep 10
    fallback_chat "Fallback — chat with Ollama back" "${model}" || return
    if [[ "${ANSWERED_BY}" != "${model}" ]]; then
        fail "Fallback — chat with Ollama back" "Answered by ${ANSWERED_BY} once Ollama is back"
        return
    fi
    ok "Fallback — chat with Ollama back answered by Ollama (${model})"
}

step_tls
step_auth
step_open_webui
step_open_terminal
step_searxng
step_ollama
if podman container exists llm-companion-litellm; then
    step_fallback
elif [[ "${FALLBACK_SWITCH}" == true ]]; then
    fail "Fallback — switch" "No LiteLLM container: llm_fallback_providers is empty"
fi

exit "${rc}"
