#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only

# =============================================================================
# vm.sh — Manage QEMU/KVM VMs for the llm-companion stack
#
# Run as a regular user (NOT as root) with access to /dev/kvm (kvm group).
#
# Usage:
#   ./vm.sh <subcommand> [OPTIONS]
#
# Subcommands:
#   build     One-time provisioning: download base image, run Ansible via
#             cloud-init, bake a golden qcow2 image, and write <name>.conf.
#   start     Start the VM from the golden image; stream logs until ready
#   stop      Stop the running VM
#   clean     Stop + delete overlay/seed/golden + unit file for one VM (--name) or all
#   mrproper  Like clean, but also delete the downloaded base image(s)
#   status    Show whether the VM is running and its connection info
#   logs      Follow the VM journal over SSH (the console log until SSH is up)
#   console   Open an SSH session into the running VM
#   check     Check that all services are up and healthy (requires running VM)
#   functional-check
#             Run real behavioral checks against the running VM (Ollama
#             inference, SearXNG search, Caddy auth, Open WebUI↔Ollama
#             connectivity) — see scripts/functional-tests.sh for details
#   enable    Install the systemd user unit, enable it, and activate linger
#   disable   Disable the systemd user unit (unit file is kept)
#
# Options (all subcommands):
#   --name NAME         VM name; selects <name>.conf in --vm-dir.
#                       Auto-detected when exactly one .conf exists.
#   --vm-dir DIR        Directory for VM artifacts             (default: ./vm-test)
#   --host HOST                Remote server: run the subcommand on HOST via SSH
#   --user USER                SSH user for --host                  (default: $USER)
#   --remote-project-dir DIR   Project directory on the remote host (default: $HOME/llm-companion)
#   --remote-vm-dir DIR        vm-dir to use on the remote host     (default: $HOME/vm-test)
#
# Build-only options (only valid with 'build'):
#   --distro DISTRO     Target distribution: fedora or debian  (default: fedora)
#   --ram GB            VM RAM in gigabytes (≥ 1)              (default: 8)
#   --cpus N            Number of vCPUs                        (default: 4)
#   --disk GB           Overlay disk size in GB                (default: 40)
#   --ssh-port PORT     Host port → guest:22                   (default: 2222)
#   --web-port PORT     Host port → guest:443                  (default: 8080)
#   --wg-port PORT      Host UDP port → guest:51820, WireGuard (default: none)
#   --image PATH        Cloud Base qcow2 image (auto-downloaded if absent)
#
# Typical workflow:
#   First build:
#     ./vm.sh build                                    # name defaults to 'fedora'
#     ./vm.sh build --distro fedora --name fedora-gpu --ram 32 --cpus 8
#   Run:
#     ./vm.sh start           # auto-detected when only one VM exists
#     ./vm.sh start --name fedora-gpu
#   Systemd:
#     ./vm.sh enable          # writes + enables the unit, activates linger
#     systemctl --user start llm-companion-vm-<name>
#   Rebuild:
#     ./vm.sh clean && ./vm.sh build && ./vm.sh start
#
# Remote mode (--host HOST):
#   Forwards the subcommand to HOST via SSH. 'build' also rsyncs the project
#   directory to HOST first. For systemd integration, deploy vm.sh on the
#   remote host and run it there directly (without --host).
#
# NOTE: No models are pulled by default. To pull models in the VM:
#         ./vm.sh console
#         pull-models.sh
#
# The subcommands are implemented in scripts/vm/.
# =============================================================================

# shellcheck disable=SC2034  # variables used by the scripts/vm/ files
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# ── Defaults ──────────────────────────────────────────────────────────────────
VM_DIR="${PROJECT_DIR}/vm-test"
NAME=""
# Build-only defaults:
DISTRO="fedora"
FEDORA_VERSION=45
DEBIAN_VERSION=13
RAM_GB=8
CPUS=4
DISK_GB=40
SSH_PORT=2222
WEB_PORT=8080
WG_PORT=""
VM_IMAGE=""
# Remote options:
REMOTE_HOST=""
REMOTE_USER="${USER}"
REMOTE_PROJECT_DIR="\$HOME/llm-companion"
REMOTE_VM_DIR="\$HOME/vm-test"

# ── Subcommand ────────────────────────────────────────────────────────────────
SUBCMD="${1:-start}"
shift || true

usage() { sed -n '/^# Usage:/,/^# =/{ /^# =/d; s/^# \{0,1\}//; p }' "$0"; }

case "${SUBCMD}" in
    build|start|stop|clean|mrproper|status|logs|console|check|functional-check|enable|disable) ;;
    --help|-h) usage; exit 0 ;;
    *) echo "Unknown subcommand: ${SUBCMD}. Use: build start stop clean mrproper status logs console check functional-check enable disable"; exit 1 ;;
esac

# ── Options ───────────────────────────────────────────────────────────────────
BUILD_ONLY_OPTS_USED=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --name)          NAME="$2";          shift 2 ;;
        --vm-dir)        VM_DIR="$2";        shift 2 ;;
        --host)                REMOTE_HOST="$2";        shift 2 ;;
        --user)                REMOTE_USER="$2";        shift 2 ;;
        --remote-project-dir)  REMOTE_PROJECT_DIR="$2"; shift 2 ;;
        --remote-vm-dir)       REMOTE_VM_DIR="$2";      shift 2 ;;
        --distro)   DISTRO="$2";   BUILD_ONLY_OPTS_USED+=(--distro);   shift 2 ;;
        --ram)      RAM_GB="$2";   BUILD_ONLY_OPTS_USED+=(--ram);      shift 2 ;;
        --cpus)     CPUS="$2";     BUILD_ONLY_OPTS_USED+=(--cpus);     shift 2 ;;
        --disk)     DISK_GB="$2";  BUILD_ONLY_OPTS_USED+=(--disk);     shift 2 ;;
        --ssh-port) SSH_PORT="$2"; BUILD_ONLY_OPTS_USED+=(--ssh-port); shift 2 ;;
        --web-port) WEB_PORT="$2"; BUILD_ONLY_OPTS_USED+=(--web-port); shift 2 ;;
        --wg-port)  WG_PORT="$2";  BUILD_ONLY_OPTS_USED+=(--wg-port);  shift 2 ;;
        --image)    VM_IMAGE="$2"; BUILD_ONLY_OPTS_USED+=(--image);    shift 2 ;;
        --help|-h)  usage; exit 0 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

if [[ "${SUBCMD}" != "build" && ${#BUILD_ONLY_OPTS_USED[@]} -gt 0 ]]; then
    echo "Error: ${BUILD_ONLY_OPTS_USED[*]} are only valid for 'build'. Other subcommands load settings from <name>.conf." >&2
    exit 1
fi

# NAME ends up in file paths, the systemd unit name and, with --host, in a
# command line run by the remote shell.
if [[ -n "${NAME}" && ! "${NAME}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    echo "Error: --name may only contain letters, digits, '.', '_' and '-'. Got: ${NAME}" >&2
    exit 1
fi

# Shared by all VMs in VM_DIR; generated by build when the user has no key.
VM_SSH_KEY="${VM_DIR}/vm_key"

# shellcheck disable=SC1091
source "${SCRIPT_DIR}/vm/common.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/vm/manage.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/vm/build.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/vm/start.sh"

# ── Dispatch ──────────────────────────────────────────────────────────────────
if [[ -n "${REMOTE_HOST}" ]]; then
    [[ "${SUBCMD}" == "build" ]] && remote_rsync
    remote_vm
    exit $?
fi

case "${SUBCMD}" in
    clean)    vm_clean;    exit 0 ;;
    mrproper) vm_mrproper; exit 0 ;;
    build)    host_prechecks; vm_build; exit 0 ;;
    *) ;;
esac

[[ -z "${NAME}" ]] && auto_detect_name
setup_vm_paths
if [[ "${SUBCMD}" == "stop" ]]; then
    vm_stop
    exit 0
fi
load_conf "${NAME}"

case "${SUBCMD}" in
    status)           vm_status ;;
    logs)             vm_logs ;;
    console)          vm_console ;;
    check)            vm_check ;;
    functional-check) vm_functional_check ;;
    enable)           vm_enable ;;
    disable)          vm_disable ;;
    start)            host_prechecks; vm_start ;;
    *) ;;
esac
