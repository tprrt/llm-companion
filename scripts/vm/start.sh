# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only
# shellcheck shell=bash disable=SC2154,SC2034  # variables shared with scripts/vm.sh
# vm.sh start: boot a thin overlay of the golden image with a cloud-init seed
# that only installs the SSH key, and wait for the stack. Under systemd
# (Type=notify, NOTIFY_SOCKET set), signal readiness and keep forwarding the
# VM's journal to stdout; interactively, exit and leave QEMU running.

# Writes the run user-data $1 and meta-data $2.
write_start_seed() {
    local userdata="$1" metadata="$2"
    local key; key="$(user_ssh_pub_key)"
    if [[ -z "${key}" ]]; then
        [[ -f "${VM_SSH_KEY}.pub" ]] || die "No SSH key found. Run './vm.sh build --name ${NAME}' to regenerate."
        key="${VM_SSH_KEY}.pub"
    fi
    {
        echo "#cloud-config"
        echo ""
        cloud_init_user "$(cat "${key}")"
        cat << 'YAML'

# Set the hostname in bootcmd: cloud-init's set_hostname module calls
# hostnamectl before D-Bus is up on Fedora 44 and fails; preserve_hostname
# skips that module.
preserve_hostname: true
bootcmd:
  - [/bin/sh, -c, "echo 'llm-companion' > /etc/hostname"]
  - [/usr/bin/hostname, llm-companion]
YAML
    } > "${userdata}"
    cat > "${metadata}" << YAML
instance-id: llm-companion-run-$(date +%s)
local-hostname: llm-companion
YAML
}

print_ready_banner() {
    local api_key
    api_key=$(ssh_q "grep OLLAMA_API_KEY \$HOME/.config/ollama/api-key.env 2>/dev/null | cut -d= -f2-" 2>/dev/null || true)
    api_key="${api_key:-(not found — check \$HOME/llm-setup.log in the VM)}"

    banner "llm-companion VM is ready! (${NAME})"
    echo "  Open WebUI:   https://localhost:${WEB_PORT}"
    echo "                (create your admin account on first visit)"
    echo ""
    echo "  Ollama API:   https://localhost:${WEB_PORT}/ollama/v1"
    # Under systemd, stdout goes to the journal: do not persist the key there.
    if [[ -n "${NOTIFY_SOCKET:-}" ]]; then
        echo "  API key:      in \$HOME/.config/ollama/api-key.env in the VM"
    else
        echo "  API key:      ${api_key}"
    fi
    echo ""
    echo "  Console:      ./vm.sh console [--name ${NAME}]"
    echo "  Logs:         ./vm.sh logs    [--name ${NAME}]"
    echo "  Status:       ./vm.sh status  [--name ${NAME}]"
    echo "  Stop:         ./vm.sh stop    [--name ${NAME}]"
    echo "  Clean:        ./vm.sh clean   [--name ${NAME}]  (keeps downloaded base image)"
    echo "  Mr. Proper:   ./vm.sh mrproper [--name ${NAME}]"
    echo ""
    echo "  Pull models:  ./vm.sh console"
    echo "                  pull-models.sh"
    echo ""
}

vm_start() {
    [[ -f "${GOLDEN_IMAGE}" ]] || \
        die "Golden image not found: ${GOLDEN_IMAGE}\nRun './vm.sh build --name ${NAME}' first."

    if [[ ! -f "${OVERLAY}" ]]; then
        step "Creating overlay from golden image..."
        qemu-img create -f qcow2 -b "$(realpath "${GOLDEN_IMAGE}")" -F qcow2 "${OVERLAY}" "${DISK_GB}G"
    fi

    if [[ ! -f "${SEED_ISO}" ]]; then
        find_iso_tool
        local userdata="${VM_DIR}/user-data-${NAME}" metadata="${VM_DIR}/meta-data-${NAME}"
        write_start_seed "${userdata}" "${metadata}"
        step "Creating minimal cloud-init seed ISO..."
        make_seed_iso "${userdata}" "${metadata}"
    fi

    if vm_is_running; then
        warn "VM '${NAME}' already running (pid $(cat "${PID_FILE}"))."
        echo ""
        echo "  Web UI:   https://localhost:${WEB_PORT}"
        echo "  Console:  ./vm.sh console [--name ${NAME}]"
        echo "  Stop:     ./vm.sh stop    [--name ${NAME}]"
        exit 0
    fi

    step "Launching VM '${NAME}' (${DISTRO})..."
    launch_qemu "llm-companion-${NAME}"
    follow_console
    trap 'kill "${TAIL_PID}" 2>/dev/null || true; stty sane 2>/dev/null || true' EXIT

    wait_for_ssh
    wait_for_service
    wait_for_services || true
    print_ready_banner

    if [[ -n "${NOTIFY_SOCKET:-}" ]]; then
        systemd-notify --ready 2>/dev/null || true
        # exec skips the EXIT trap: stop the console tail first.
        kill "${TAIL_PID}" 2>/dev/null || true
        exec_ssh 'journalctl --user -f --no-pager'
    fi
}
