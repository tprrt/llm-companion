#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only

# =============================================================================
# backup.sh — Back up the llm-companion data into a restic repository
#
# Run by the llm-companion-backup systemd user timer, which the backup role
# installs. Stops the service while it exports the data volumes, so that the
# SQLite and PostgreSQL files are consistent, then starts it again; also
# archives ~/.config/ollama, without which the pgvector volume cannot be
# opened on another host. Sends the result to restic, then applies the
# retention policy.
#
# Environment (set by the unit):
#   RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE   restic's own variables
#   LLM_BACKUP_VOLUMES   space-separated Podman volumes to export
#   LLM_BACKUP_FORGET    restic forget options, e.g. "--keep-daily 7"
#   LLM_BACKUP_PING_URL  optional URL to request after a successful backup
# =============================================================================

set -euo pipefail

: "${RESTIC_REPOSITORY:?}" "${RESTIC_PASSWORD_FILE:?}" "${LLM_BACKUP_VOLUMES:?}" "${LLM_BACKUP_FORGET:?}"

# A fixed path: restic follows a path from one snapshot to the next.
staging="${XDG_CACHE_HOME:-$HOME/.cache}/llm-companion-backup"
rm -rf "${staging}"
mkdir -p "$(dirname "${staging}")"
mkdir -m 0700 "${staging}"
was_active=false
systemctl --user is-active --quiet llm-companion && was_active=true

cleanup() {
    rm -rf "${staging}"
    # Start the service again even when the export failed.
    if ${was_active}; then
        systemctl --user start llm-companion || true
    fi
}
trap cleanup EXIT

if ${was_active}; then
    systemctl --user stop llm-companion
fi

for volume in ${LLM_BACKUP_VOLUMES}; do
    if podman volume exists "${volume}"; then
        podman volume export "${volume}" --output "${staging}/${volume}.tar"
    fi
done
tar -C "${HOME}/.config" -cf "${staging}/llm-secrets.tar" ollama

# The data is copied: let the service start before the upload.
if ${was_active}; then
    systemctl --user start llm-companion
    was_active=false
fi

restic cat config >/dev/null 2>&1 || restic init
restic backup --tag llm-companion "${staging}"
# shellcheck disable=SC2086  # LLM_BACKUP_FORGET holds several options
restic forget --tag llm-companion --prune ${LLM_BACKUP_FORGET}
restic check

# The URL holds the monitor's token: pass it on stdin, not in curl's argv.
if [[ -n "${LLM_BACKUP_PING_URL:-}" ]]; then
    printf 'url = "%s"\n' "${LLM_BACKUP_PING_URL}" | curl -fsS --max-time 10 --retry 3 -o /dev/null -K -
fi
