#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only

# =============================================================================
# check-services.sh — Health checks for the llm-companion stack
#
# Runs two sets of probes and reports OK / FAIL for each.
# Exits 0 only if all checks pass.
#
# Container health (via podman inspect):
#   Reads Podman's native health state, which is driven by the livenessProbe
#   fields in kube/stack.yml.j2. No curl or exec into the container needed.
#   Open WebUI, Open Terminal, SearXNG, Tika, PostgreSQL, Caddy, Anubis
#   unless llm_anubis is false, LiteLLM with cloud fallbacks, and Ollama and
#   its key check when they run on this host → healthy / unhealthy
#
# Ollama, at each URL in ~/.config/ollama/ollama-urls (this host, or the
# Ollama hosts through WireGuard): GET /api/tags over HTTPS, checked with
# the CAs in ~/.config/ollama/tls/trusted-ca.pem, with its key → HTTP 200.
#
# Via Caddy (HTTPS on :8080, which the host reaches directly):
#   Open WebUI    localhost:8080   GET /health         → HTTP 200
#   Ollama        localhost:8080   GET /ollama/api/tags → HTTP 200 (Bearer token)
#   SearXNG       localhost:8080   GET /searxng/        → HTTP 200 (SearXNG key)
#
# Installed by Ansible to $HOME/.local/bin/check-services.sh on the target host.
# Also callable via: ./vm.sh check
# =============================================================================

set -uo pipefail

GREEN='\033[0;32m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
# https://no-color.org/: the health check timer sets it to keep the journal plain.
if [[ -n "${NO_COLOR:-}" ]]; then GREEN=''; RED=''; CYAN=''; NC=''; fi

OLLAMA_API_KEY=$(grep -s OLLAMA_API_KEY "$HOME/.config/ollama/api-key.env" | cut -d= -f2- || true)
OLLAMA_BACKEND_KEY=$(grep -s OLLAMA_BACKEND_KEY "$HOME/.config/ollama/ollama-backend-key.env" | cut -d= -f2- || true)
OLLAMA_URLS=$(cat "$HOME/.config/ollama/ollama-urls" 2>/dev/null || true)
SEARXNG_API_KEY=$(grep -s SEARXNG_API_KEY "$HOME/.config/ollama/searxng-api-key.env" | cut -d= -f2- || true)

# Caddy's own port, reachable from the host itself. -k because the localhost
# certificate comes from Caddy's local CA.
BASE_URL="https://localhost:8080"
TLS_OPTS=(-k)

# Reads Podman's native health state for a container (derived from livenessProbe).
# Status values: healthy | unhealthy | starting | none | unknown
pod_health_check() {
    local container="$1" name="$2"
    local status
    status=$(podman inspect --format '{{.State.Health.Status}}' "${container}" 2>/dev/null || echo "unknown")
    if [[ "${status}" == "healthy" ]]; then
        printf '%b[OK]%b    %s\n' "${GREEN}" "${NC}" "${name} — ${status}"
        return 0
    else
        local cstate restarts
        cstate=$(podman inspect --format '{{.State.Status}}' "${container}" 2>/dev/null || echo "?")
        restarts=$(podman inspect --format '{{.RestartCount}}' "${container}" 2>/dev/null || echo "?")
        printf '%b[FAIL]%b  %s\n' "${RED}" "${NC}" "${name} — health:${status:-unknown} container:${cstate} restarts:${restarts}"
        if [[ "${cstate}" == "stopped" || "${cstate}" == "exited" ]]; then
            printf '         recent logs:\n'
            podman logs --tail 5 "${container}" 2>&1 | sed 's/^/           /'
        fi
        return 1
    fi
}

# http_check NAME URL [BEARER [CAFILE]]: CAFILE verifies the certificate,
# instead of TLS_OPTS.
http_check() {
    local name="$1" url="$2" bearer="${3:-}" tls=("${TLS_OPTS[@]}")
    local code
    [[ -n "${4:-}" ]] && tls=(--cacert "$4")
    # Bearer token (if any) is fed to curl via -K - (config from stdin) rather
    # than -H on the command line, so it never appears in `ps`/`/proc/*/cmdline`.
    if [[ -n "${bearer}" ]]; then
        code=$(printf 'header = "Authorization: Bearer %s"\n' "${bearer}" \
            | curl "${tls[@]}" --connect-timeout 5 -s -o /dev/null -w "%{http_code}" -K - "$url" 2>/dev/null || true)
    else
        code=$(curl "${tls[@]}" --connect-timeout 5 -s -o /dev/null -w "%{http_code}" "$url" 2>/dev/null || true)
    fi
    if [[ "$code" == "200" ]]; then
        printf '%b[OK]%b    %s\n' "${GREEN}" "${NC}" "${name} — HTTP ${code}"
        return 0
    else
        printf '%b[FAIL]%b  %s\n' "${RED}" "${NC}" "${name} — HTTP ${code}"
        return 1
    fi
}

rc=0

printf '%b── Container health (podman inspect) ───────────────%b\n' "${CYAN}" "${NC}"
pod_health_check "llm-companion-open-webui"    "Open WebUI"     || rc=1
pod_health_check "llm-terminal-open-terminal"  "Open Terminal"  || rc=1
pod_health_check "llm-companion-searxng"       "SearXNG"        || rc=1
pod_health_check "llm-companion-tika"          "Tika"           || rc=1
pod_health_check "llm-companion-pgvector"      "PostgreSQL"     || rc=1
pod_health_check "llm-companion-caddy"         "Caddy"          || rc=1
pod_health_check "llm-terminal-caddy"          "Open Terminal's Caddy" || rc=1
if podman container exists llm-companion-anubis; then
    pod_health_check "llm-companion-anubis"    "Anubis"         || rc=1
fi
# Present with cloud fallbacks (llm_fallback_providers).
if podman container exists llm-companion-litellm; then
    pod_health_check "llm-companion-litellm"   "LiteLLM"        || rc=1
fi
# Absent on a host that uses Ollama hosts.
if podman container exists llm-ollama-ollama; then
    pod_health_check "llm-ollama-ollama"       "Ollama"         || rc=1
    pod_health_check "llm-ollama-caddy"        "Ollama's Caddy" || rc=1
fi

printf '%b── Via Caddy (:8080) ───────────────────────────────%b\n' "${CYAN}" "${NC}"
http_check "Open WebUI (:8080/health)"    "${BASE_URL}/health"                              || rc=1
http_check "Ollama     (:8080/ollama/)"   "${BASE_URL}/ollama/api/tags"    "${OLLAMA_API_KEY}" || rc=1
http_check "SearXNG    (:8080/searxng/)"  "${BASE_URL}/searxng/"           "${SEARXNG_API_KEY}" || rc=1

printf '%b── Ollama (its key) ────────────────────────────────%b\n' "${CYAN}" "${NC}"
if [[ -z "${OLLAMA_URLS}" ]]; then
    printf '%b[FAIL]%b  %s\n' "${RED}" "${NC}" "No URL in ~/.config/ollama/ollama-urls: re-run the playbook"
    rc=1
fi
for url in ${OLLAMA_URLS}; do
    http_check "Ollama     (${url})" "${url}/api/tags" "${OLLAMA_BACKEND_KEY}" \
        "$HOME/.config/ollama/tls/trusted-ca.pem" || rc=1
done

# The playbook reissues a certificate 30 days before it expires: one that
# close means it has not run since.
printf '%b── Certificates (expire in more than 30 days) ──────%b
' "${CYAN}" "${NC}"
cert_check() {
    local name="$1" pem="$2"
    if [[ -z "${pem}" ]]; then
        printf '%b[FAIL]%b  %s\n' "${RED}" "${NC}" "${name} — no certificate"
        return 1
    fi
    if printf '%s\n' "${pem}" | openssl x509 -noout -checkend 2592000 >/dev/null; then
        printf '%b[OK]%b    %s\n' "${GREEN}" "${NC}" "${name} — $(printf '%s\n' "${pem}" | openssl x509 -noout -enddate)"
    else
        printf '%b[FAIL]%b  %s\n' "${RED}" "${NC}" "${name} — $(printf '%s\n' "${pem}" | openssl x509 -noout -enddate): re-run the playbook"
        return 1
    fi
}
for f in "$HOME"/.config/ollama/tls/*.crt; do
    [[ -e "$f" ]] && { cert_check "$(basename "$f")" "$(cat "$f")" || rc=1; }
done
# The ones the Ollama hosts serve.
if [[ "${OLLAMA_URLS}" != *localhost* ]]; then
    for url in ${OLLAMA_URLS}; do
        hostport="${url#https://}"
        cert_check "Ollama (${hostport})" "$(openssl s_client -connect "${hostport}" </dev/null 2>/dev/null \
            | openssl x509 2>/dev/null)" || rc=1
    done
fi

exit "$rc"
