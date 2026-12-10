# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only
# shellcheck shell=bash disable=SC2154,SC2034  # variables shared with scripts/vm.sh
# vm.sh subcommands other than build and start: remote forwarding, clean,
# mrproper, status, logs, console, enable and disable.

# ── Remote mode (--host) ──────────────────────────────────────────────────────
remote_rsync() {
    step "Syncing project to ${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_PROJECT_DIR}..."
    rsync -az --delete \
        --exclude='.git/' \
        --exclude='vm-test/' \
        --exclude='*.qcow2' \
        --exclude='*.iso' \
        "${PROJECT_DIR}/" \
        "${REMOTE_USER}@${REMOTE_HOST}:${REMOTE_PROJECT_DIR}/"
}

# Runs the current subcommand on REMOTE_HOST, with the options it needs.
remote_vm() {
    local tty_flag=""
    [[ "${SUBCMD}" == "console" || "${SUBCMD}" == "logs" ]] && tty_flag="-t"
    local fwd_cmd="${REMOTE_PROJECT_DIR}/scripts/vm.sh ${SUBCMD}"
    [[ -n "${NAME}" ]] && fwd_cmd+=" --name ${NAME}"
    fwd_cmd+=" --vm-dir ${REMOTE_VM_DIR}"
    if [[ "${SUBCMD}" == "build" ]]; then
        fwd_cmd+=" --distro ${DISTRO}"
        fwd_cmd+=" --ram ${RAM_GB} --cpus ${CPUS} --disk ${DISK_GB}"
        fwd_cmd+=" --ssh-port ${SSH_PORT} --web-port ${WEB_PORT}"
        [[ -n "${WG_PORT}" ]] && fwd_cmd+=" --wg-port ${WG_PORT}"
        [[ -n "${VM_IMAGE}" ]] && fwd_cmd+=" --image ${VM_IMAGE}"
    fi
    # shellcheck disable=SC2029,SC2086
    ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 ${tty_flag} \
        "${REMOTE_USER}@${REMOTE_HOST}" "${fwd_cmd}"
}

# ── systemd user unit ─────────────────────────────────────────────────────────
write_unit_file() {
    local unit_name="llm-companion-vm-${NAME}.service"
    local unit_dir="${HOME}/.config/systemd/user"
    local script_abs; script_abs="$(realpath "$0")"
    local vm_dir_abs; vm_dir_abs="$(realpath "${VM_DIR}" 2>/dev/null || echo "${VM_DIR}")"
    local exec_opts="--name ${NAME} --vm-dir ${vm_dir_abs}"
    [[ -n "${REMOTE_HOST}" ]] && exec_opts+=" --host ${REMOTE_HOST} --user ${REMOTE_USER}"

    mkdir -p "${unit_dir}"
    cat > "${unit_dir}/${unit_name}" << UNIT
[Unit]
Description=llm-companion QEMU/KVM VM (${NAME})
After=network.target

[Service]
Type=notify
NotifyAccess=all
ExecStart=${script_abs} start ${exec_opts}
ExecStop=${script_abs} stop --name ${NAME} --vm-dir ${vm_dir_abs}

[Install]
WantedBy=default.target
UNIT
    info "Unit file written: ${unit_dir}/${unit_name}"
}

vm_enable() {
    local unit_name="llm-companion-vm-${NAME}.service"
    write_unit_file
    systemctl --user daemon-reload
    systemctl --user enable "${unit_name}"
    # Linger lets the user's systemd instance start at boot without a login.
    loginctl enable-linger 2>/dev/null || \
        warn "loginctl enable-linger failed — service may not start at boot without a session."
    info "Service enabled: ${unit_name}"
    echo ""
    echo "  Start:    systemctl --user start  ${unit_name}"
    echo "  Stop:     systemctl --user stop   ${unit_name}"
    echo "  Logs:     journalctl --user -u ${unit_name} -f"
    echo "  Disable:  ./vm.sh disable [--name ${NAME}]"
    echo ""
}

vm_disable() {
    local unit_name="llm-companion-vm-${NAME}.service"
    if systemctl --user is-active "${unit_name}" &>/dev/null; then
        step "Stopping ${unit_name}..."
        systemctl --user stop "${unit_name}"
    fi
    systemctl --user disable "${unit_name}" 2>/dev/null || warn "Service was not enabled."
    systemctl --user daemon-reload
    info "Service disabled: ${unit_name}"
    info "Unit file kept at: ${HOME}/.config/systemd/user/${unit_name}"
}

remove_unit() {
    local unit="llm-companion-vm-$1.service"
    local unit_file="${HOME}/.config/systemd/user/${unit}"
    [[ -f "${unit_file}" ]] || return 0
    systemctl --user is-active "${unit}" &>/dev/null && systemctl --user stop "${unit}"
    systemctl --user disable "${unit}" 2>/dev/null || true
    rm -f "${unit_file}"
    systemctl --user daemon-reload
    info "Unit file removed: ${unit_file}"
}

# ── clean / mrproper ──────────────────────────────────────────────────────────
clean_one() {
    local n="$1"
    rm -f "${VM_DIR}/overlay-${n}.qcow2" \
          "${VM_DIR}/seed-${n}.iso" \
          "${VM_DIR}/golden-${n}.qcow2" \
          "${VM_DIR}/user-data-${n}" \
          "${VM_DIR}/meta-data-${n}" \
          "${VM_DIR}/monitor-${n}.sock" \
          "${VM_DIR}/console-${n}.log"
}

vm_has_artifacts() {
    local n="$1"
    [[ -f "${VM_DIR}/overlay-${n}.qcow2" ]] || \
    [[ -f "${VM_DIR}/seed-${n}.iso" ]] || \
    [[ -f "${VM_DIR}/golden-${n}.qcow2" ]] || \
    [[ -f "${VM_DIR}/console-${n}.log" ]]
}

delete_base_image() {
    case "$1" in
        fedora) rm -f "${VM_DIR}"/Fedora-Cloud-Base-*.qcow2 ;;
        debian) rm -f "${VM_DIR}"/debian-*.qcow2 ;;
        *) ;;
    esac
}

# Prints the names of all VMs in VM_DIR.
all_vm_names() {
    local conf
    shopt -s nullglob
    for conf in "${VM_DIR}"/*.conf; do basename "${conf}" .conf; done
    shopt -u nullglob
}

# Deletes the artifacts and the unit of one VM (--name) or of all VMs; the
# configuration and the base images are kept.
vm_clean() {
    local n names
    if [[ -n "${NAME}" ]]; then
        stop_by_name "${NAME}"
        if vm_has_artifacts "${NAME}"; then
            clean_one "${NAME}"
            remove_unit "${NAME}"
            info "Artifacts for '${NAME}' deleted."
        else
            info "Nothing to clean for '${NAME}'."
        fi
        return
    fi
    mapfile -t names < <(all_vm_names)
    [[ ${#names[@]} -gt 0 ]] || { info "Nothing to clean."; return; }
    for n in "${names[@]}"; do
        stop_by_name "${n}"
        clean_one "${n}"
        remove_unit "${n}"
        info "Artifacts for '${n}' deleted."
    done
}

# Like vm_clean, but also deletes the configuration and the base image.
vm_mrproper() {
    local n names
    local -A distros=()
    if [[ -n "${NAME}" ]]; then
        names=("${NAME}")
        load_conf "${NAME}"
    else
        mapfile -t names < <(all_vm_names)
    fi
    for n in "${names[@]}"; do
        stop_by_name "${n}"
        distros["$(grep '^DISTRO=' "${VM_DIR}/${n}.conf" | cut -d= -f2-)"]=1
        clean_one "${n}"
        remove_unit "${n}"
        rm -f "${VM_DIR}/${n}.conf"
        info "Artifacts for '${n}' deleted."
    done
    for n in "${!distros[@]}"; do delete_base_image "${n}"; done
    info "Artifacts and base images deleted."
}

# ── status / logs / console ───────────────────────────────────────────────────
vm_status() {
    if vm_is_running; then
        info "VM '${NAME}' is running (pid $(cat "${PID_FILE}"))."
        echo ""
        echo "  Web UI:   https://localhost:${WEB_PORT}"
        echo "  Console:  ./vm.sh console [--name ${NAME}]"
        echo "  Logs:     ./vm.sh logs    [--name ${NAME}]"
        echo "  Stop:     ./vm.sh stop    [--name ${NAME}]"
    else
        warn "VM '${NAME}' is not running."
    fi
}

# Follows the VM journal over SSH (the system journal while provisioning),
# or the console log when SSH is not up.
vm_logs() {
    if vm_is_running && ssh_q true 2>/dev/null; then
        if ssh_q "test -f \$HOME/.llm-companion-setup-done" 2>/dev/null; then
            exec_ssh 'journalctl --user -f --no-pager'
        else
            exec_ssh 'sudo journalctl -f --no-pager'
        fi
    fi
    [[ -f "${CONSOLE_LOG}" ]] || die "No console log found. Has the VM been started?"
    exec tail -f "${CONSOLE_LOG}"
}

vm_console() {
    vm_is_running || die "VM '${NAME}' is not running."
    exec_ssh
}
