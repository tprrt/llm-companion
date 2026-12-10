#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only

# =============================================================================
# restore-drill.sh — Restore a backup into a throwaway VM and check it works
#
# Usage: restore-drill.sh [--snapshot ID] [--distro fedora|debian]
#                         [--name NAME] [--ssh-port PORT] [--web-port PORT]
#                         [--keep]
#
# Runs on a machine with KVM and this repository, with read access to the
# restic repository: RESTIC_REPOSITORY and RESTIC_PASSWORD_FILE (or another
# of restic's password variables) must be set. Restores the snapshot here,
# so the repository password never enters the VM, then builds a VM with
# vm.sh, restores the secrets and volumes into it as on a new host, and
# checks that:
#   - all services pass check-services.sh;
#   - Open WebUI accepts the admin password from the backed-up secrets;
#   - Open WebUI opens PostgreSQL with the backed-up password.
# Exits non-zero at the first failure. Deletes the VM at the end unless
# --keep is given.
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VM_SH="${SCRIPT_DIR}/vm.sh"

GREEN='\033[0;32m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
if [[ -n "${NO_COLOR:-}" ]]; then GREEN=''; RED=''; CYAN=''; NC=''; fi
step() { echo -e "${CYAN}[STEP]${NC}  $*"; }
ok()   { echo -e "${GREEN}[OK]${NC}    $*"; }
die()  { echo -e "${RED}[FAIL]${NC}  $*" >&2; exit 1; }

SNAPSHOT=latest
DISTRO=fedora
NAME=drill
SSH_PORT=2224
WEB_PORT=8082
KEEP=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --snapshot) SNAPSHOT="$2"; shift 2 ;;
        --distro)   DISTRO="$2";   shift 2 ;;
        --name)     NAME="$2";     shift 2 ;;
        --ssh-port) SSH_PORT="$2"; shift 2 ;;
        --web-port) WEB_PORT="$2"; shift 2 ;;
        --keep)     KEEP=true;     shift ;;
        -h | --help) sed -n '6,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
done

: "${RESTIC_REPOSITORY:?Set RESTIC_REPOSITORY to the repository to restore from}"
command -v restic >/dev/null || die "restic is not installed"
[[ -e "${PROJECT_DIR}/vm-test/${NAME}.conf" ]] \
    && die "A VM named '${NAME}' exists already; pick another --name or remove it"

work=$(mktemp -d)
built=false
# shellcheck disable=SC2329  # run by the EXIT trap
cleanup() {
    rm -rf "${work}"
    if ${built} && ! ${KEEP}; then
        "${VM_SH}" clean --name "${NAME}" >/dev/null 2>&1 || true
        # clean keeps the configuration, which would stop the next drill.
        rm -f "${PROJECT_DIR}/vm-test/${NAME}.conf"
    fi
}
trap cleanup EXIT

# ── Restore the snapshot here ─────────────────────────────────────────────────
# Not the repository: its URL may hold credentials, and this goes to the journal.
step "Restoring snapshot ${SNAPSHOT}"
restic restore "${SNAPSHOT}" --target "${work}/restore" --quiet
secrets=$(find "${work}/restore" -path '*/llm-companion-backup/llm-secrets.tar' -print -quit)
[[ -n "${secrets}" ]] || die "No llm-secrets.tar in snapshot ${SNAPSHOT}"
data=$(dirname "${secrets}")
volumes=(llm-open-webui-data llm-pgvector-data llm-caddy-data)
for v in "${volumes[@]}"; do
    [[ -s "${data}/${v}.tar" ]] || die "No ${v}.tar in snapshot ${SNAPSHOT}"
done
ok "Snapshot restored: secrets and ${#volumes[@]} volumes"

# ── Throwaway VM ──────────────────────────────────────────────────────────────
step "Building VM '${NAME}' (${DISTRO}); this takes most of the run"
built=true
"${VM_SH}" build --distro "${DISTRO}" --name "${NAME}" \
    --ssh-port "${SSH_PORT}" --web-port "${WEB_PORT}" >"${work}/build.log" 2>&1 \
    || { tail -n 20 "${work}/build.log" >&2; die "VM build failed"; }
env -u NOTIFY_SOCKET "${VM_SH}" start --name "${NAME}" >"${work}/start.log" 2>&1 \
    || { tail -n 20 "${work}/start.log" >&2; die "VM start failed"; }

# shellcheck source=/dev/null
VM_USER=$(. "${PROJECT_DIR}/vm-test/${NAME}.conf" && echo "${VM_USER}")
ssh_opts=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o BatchMode=yes)
[[ -f "${PROJECT_DIR}/vm-test/vm_key" ]] && ssh_opts+=(-i "${PROJECT_DIR}/vm-test/vm_key")
vm() { ssh "${ssh_opts[@]}" -p "${SSH_PORT}" "${VM_USER}@127.0.0.1" "$@"; }

# The VM was provisioned with this checkout's group_vars: keep its timers
# from backing up to, or pinging, what the production host uses.
vm 'systemctl --user disable --now llm-companion-backup.timer llm-companion-healthcheck.timer 2>/dev/null; systemctl --user stop llm-companion'

step "Copying the archives into the VM"
vm 'rm -rf ~/drill && mkdir -m 0700 ~/drill'
files=("${secrets}")
for v in "${volumes[@]}"; do files+=("${data}/${v}.tar"); done
scp -q "${ssh_opts[@]}" -P "${SSH_PORT}" "${files[@]}" "${VM_USER}@127.0.0.1:drill/"
rm -rf "${work}/restore"

# ── Restore as on a new host (README, "Backups") ──────────────────────────────
step "Restoring the secrets, running the playbook, restoring the volumes"
vm 'bash -s' <<'EOF' || die "Restore in the VM failed"
set -euo pipefail
rm -rf ~/.config/ollama
tar -C ~/.config -xf ~/drill/llm-secrets.tar
# These point at the production repository and hold its credentials.
rm -f ~/.config/ollama/backup.env ~/.config/ollama/restic.env
cd ~/llm-companion
ansible-playbook -c local -i localhost, ansible/site.yml \
    -e ollama_build_target=cpu \
    -e llm_backup_schedule= -e llm_backup_ping_url= -e llm_healthcheck_url= \
    -e llm_public_hostname= \
    -e 'llm_backup_restic_repository={{ llm_backup_dir }}/restic' \
    > ~/drill/playbook.log 2>&1 || { tail -n 20 ~/drill/playbook.log; exit 1; }
systemctl --user stop llm-companion
for v in llm-open-webui-data llm-pgvector-data llm-caddy-data; do
    podman volume rm -f "$v" >/dev/null
    podman volume create "$v" >/dev/null
    podman volume import "$v" ~/drill/"$v".tar
done
systemctl --user start llm-companion
EOF
ok "Restored"

# ── Checks ────────────────────────────────────────────────────────────────────
step "Waiting for the services (up to 5 minutes)"
# shellcheck disable=SC2016  # expanded in the VM
vm 'for i in $(seq 60); do NO_COLOR=1 ~/.local/bin/check-services.sh >/dev/null 2>&1 && exit 0; sleep 5; done
    NO_COLOR=1 ~/.local/bin/check-services.sh | grep FAIL; exit 1' \
    || die "Services did not become healthy"
ok "All services healthy"

step "Checking the restored data"
# The checks print DATA-CHECKED last: a check that did not run must not pass.
checks=$(vm 'bash -s' <<'EOF'
set -euo pipefail
set -a; . ~/.config/ollama/open-webui-admin.env; set +a
podman exec -i -e PW="${OPEN_WEBUI_ADMIN_PASSWORD}" llm-companion-open-webui python3 - <<'PY'
import json, os, sqlite3, sys, urllib.request
import psycopg2
db = sqlite3.connect("/app/backend/data/webui.db")
row = db.execute("select id, email from user where role = 'admin' order by created_at limit 1").fetchone()
if not row:
    sys.exit("no admin account in the restored database")
users = db.execute("select count(*) from user").fetchone()[0]
chats = db.execute("select count(*) from chat").fetchone()[0]
req = urllib.request.Request("https://127.0.0.1:3000/api/v1/auths/signin",
                             data=json.dumps({"email": row[1], "password": os.environ["PW"]}).encode(),
                             headers={"Content-Type": "application/json"})
try:
    signed = json.load(urllib.request.urlopen(req, timeout=30))
except Exception as e:
    sys.exit(f"admin sign-in with the backed-up password failed: {e}")
if signed.get("id") != row[0]:
    sys.exit("sign-in returned another account than the restored admin")
print(f"[OK]    Admin {row[1]} signs in with the backed-up password")
psycopg2.connect(os.environ["PGVECTOR_DB_URL"]).close()
print("[OK]    Open WebUI opens PostgreSQL with the backed-up password")
print(f"[OK]    Restored: {users} account(s), {chats} chat(s)")
print("DATA-CHECKED")
PY
EOF
) || { echo "${checks}" >&2; die "The restored data did not check out"; }
grep -q '^DATA-CHECKED$' <<<"${checks}" || { echo "${checks}" >&2; die "The data checks did not run"; }
grep -v '^DATA-CHECKED$' <<<"${checks}"

echo -e "${GREEN}Restore drill passed${NC} (snapshot ${SNAPSHOT})"
${KEEP} && echo "VM '${NAME}' kept: https://localhost:${WEB_PORT}, ./scripts/vm.sh clean --name ${NAME}"
exit 0
