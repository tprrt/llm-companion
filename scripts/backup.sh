#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only

# =============================================================================
# backup.sh — Back up the llm-companion data into a restic repository
#
# Usage: backup.sh nightly|pre-update
#
# nightly runs from the llm-companion-backup timer; pre-update runs from the
# playbook before it restarts the stack. Stops a running service while it
# exports the data volumes, so that the SQLite and PostgreSQL files are
# consistent, then starts it again; also archives ~/.config/ollama, without
# which the pgvector volume cannot be opened on another host. Sends the
# result to restic, tagged with the kind, then applies that kind's retention.
#
# Settings: ~/.config/ollama/backup.env, written by the playbook, and
# ~/.config/ollama/restic.env, the repository's credentials, if any.
# =============================================================================

set -euo pipefail

kind=${1:-}
case "${kind}" in
    nightly | pre-update) ;;
    *) echo "Usage: $0 nightly|pre-update" >&2; exit 2 ;;
esac

set -a
# shellcheck source=/dev/null
. "${HOME}/.config/ollama/backup.env"
# shellcheck source=/dev/null
[[ -f "${HOME}/.config/ollama/restic.env" ]] && . "${HOME}/.config/ollama/restic.env"
set +a
: "${RESTIC_REPOSITORY:?}" "${RESTIC_PASSWORD_FILE:?}" "${LLM_BACKUP_VOLUMES:?}"

if [[ "${kind}" == nightly ]]; then
    forget=${LLM_BACKUP_FORGET_NIGHTLY:?}
else
    forget=${LLM_BACKUP_FORGET_PRE_UPDATE:?}
fi

# A fixed path: restic follows a path from one snapshot to the next.
cache="${XDG_CACHE_HOME:-$HOME/.cache}"
staging="${cache}/llm-companion-backup"
mkdir -p "${cache}"

# One backup at a time: the timer and the playbook share the staging path.
# The lock is in a directory of this user only, not /tmp.
exec 9>"${XDG_RUNTIME_DIR:-${cache}}/llm-companion-backup.lock"
flock 9

rm -rf "${staging}"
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
restic backup --tag llm-companion,"${kind}" "${staging}"
# shellcheck disable=SC2086  # the retention holds several options
restic forget --tag llm-companion,"${kind}" --prune ${forget}
# Nightly, also read back a random tenth of the stored data, to find data
# that can no longer be read before a restore needs it.
if [[ "${kind}" == nightly ]]; then
    restic check --read-data-subset=10%
else
    restic check
fi

# The URL holds the monitor's token: pass it on stdin, not in curl's argv.
if [[ "${kind}" == nightly && -n "${LLM_BACKUP_PING_URL:-}" ]]; then
    printf 'url = "%s"\n' "${LLM_BACKUP_PING_URL}" | curl -fsS --max-time 10 --retry 3 -o /dev/null -K -
fi
