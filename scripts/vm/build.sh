# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only
# shellcheck shell=bash disable=SC2154,SC2034  # variables shared with scripts/vm.sh
# vm.sh build: download the cloud image, provision a VM with cloud-init and
# scripts/vm/guest-setup.sh (which runs the Ansible playbook), shut it down,
# and convert its disk into the golden image that vm.sh start boots from.

# Sets VM_IMAGE (and IMAGES_URL when it can be downloaded) for DISTRO.
find_base_image() {
    IMAGES_URL=""
    [[ -n "${VM_IMAGE}" ]] && return 0
    local image_name
    case "${DISTRO}" in
        fedora)
            IMAGES_URL="https://download.fedoraproject.org/pub/fedora/linux/releases/${FEDORA_VERSION}/Cloud/x86_64/images"
            step "Discovering Fedora ${FEDORA_VERSION} Cloud Base image filename..."
            image_name=$(curl -sL --proto '=https' --max-time 15 "${IMAGES_URL}/" \
                | grep -oP 'Fedora-Cloud-Base-Generic[^"]+\.qcow2' | head -1)
            [[ -n "${image_name}" ]] || \
                die "Could not discover image filename from ${IMAGES_URL}/. Use --image <path>."
            info "Found: ${image_name}"
            ;;
        debian)
            IMAGES_URL="https://cloud.debian.org/images/cloud/trixie/latest"
            image_name="debian-${DEBIAN_VERSION}-generic-amd64.qcow2"
            info "Using Debian ${DEBIAN_VERSION} Cloud image: ${image_name}"
            ;;
        *) ;;
    esac
    VM_IMAGE="${VM_DIR}/${image_name}"
}

download_base_image() {
    [[ -f "${VM_IMAGE}" ]] && return 0
    [[ -n "${IMAGES_URL}" ]] || \
        die "Image '${VM_IMAGE}' not found and no URL to download from.\nRemove --image to auto-download, or provide a valid local path."
    step "Downloading the ${DISTRO} cloud image (400-550 MB)..."
    if ! wget --https-only --show-progress -O "${VM_IMAGE}.tmp" "${IMAGES_URL}/$(basename "${VM_IMAGE}")"; then # NOSONAR — wget --https-only already enforces HTTPS; S6506 does not recognise this flag
        rm -f "${VM_IMAGE}.tmp"
        die "Download failed. Use --image <path> to specify a local image."
    fi
    if ! verify_base_image "${VM_IMAGE}.tmp"; then
        rm -f "${VM_IMAGE}.tmp"
        die "The downloaded image failed verification and was deleted."
    fi
    mv "${VM_IMAGE}.tmp" "${VM_IMAGE}"
    info "Image saved: ${VM_IMAGE}"
}

# Checks FILE against the checksum the distribution publishes for VM_IMAGE.
# Fedora's CHECKSUM file is signed: it is verified with the keys from
# fedoraproject.org, not from the mirror that served the image. Debian
# publishes no signature for cloud images, so only the checksum is checked.
verify_base_image() {
    local file="$1" name expected dir
    name="$(basename "${VM_IMAGE}")"
    dir="$(mktemp -d)"
    # shellcheck disable=SC2064  # expand dir now
    trap "rm -rf '${dir}'" RETURN
    case "${DISTRO}" in
        fedora)
            local sums
            sums=$(curl -sL --proto '=https' --max-time 15 "${IMAGES_URL}/" \
                | grep -oP 'Fedora-Cloud-[^"]+-CHECKSUM' | head -1)
            [[ -n "${sums}" ]] || { warn "No CHECKSUM file listed in ${IMAGES_URL}/"; return 1; }
            if ! { curl -fsL --proto '=https' --max-time 30 -o "${dir}/CHECKSUM" "${IMAGES_URL}/${sums}" \
                    && curl -fsL --proto '=https' --max-time 30 -o "${dir}/fedora.gpg" https://fedoraproject.org/fedora.gpg \
                    && gpg --dearmor < "${dir}/fedora.gpg" > "${dir}/fedora.kbx" \
                    && gpgv --keyring "${dir}/fedora.kbx" --output "${dir}/verified" "${dir}/CHECKSUM" 2>/dev/null; }; then
                warn "Could not verify the signature of ${sums}"
                return 1
            fi
            expected=$(sed -n "s/^SHA256 (${name//./\\.}) = \([0-9a-f]\{64\}\)$/\1/p" "${dir}/verified")
            [[ -n "${expected}" ]] || { warn "${name} is not listed in ${sums}"; return 1; }
            echo "${expected}  ${file}" | sha256sum -c --quiet - || return 1
            ;;
        debian)
            curl -fsL --proto '=https' --max-time 30 -o "${dir}/SHA512SUMS" "${IMAGES_URL}/SHA512SUMS" \
                || { warn "Could not download ${IMAGES_URL}/SHA512SUMS"; return 1; }
            expected=$(awk -v n="${name}" '$2 == n {print $1}' "${dir}/SHA512SUMS")
            [[ -n "${expected}" ]] || { warn "${name} is not listed in SHA512SUMS"; return 1; }
            echo "${expected}  ${file}" | sha512sum -c --quiet - || return 1
            ;;
        *) return 1 ;;
    esac
    info "Checksum verified: ${name}"
}

# Prints the SSH public key to install, generating VM_SSH_KEY if the user
# has none.
build_ssh_pub_key() {
    local key; key="$(user_ssh_pub_key)"
    if [[ -n "${key}" ]]; then
        info "Using existing SSH public key: ${key}" >&2
    else
        if [[ ! -f "${VM_SSH_KEY}" ]]; then
            info "No SSH key found — generating a throwaway key for this VM..." >&2
            ssh-keygen -q -t ed25519 -N "" -f "${VM_SSH_KEY}" -C "llm-companion-vm" >&2
        fi
        key="${VM_SSH_KEY}.pub"
        info "Using generated key: ${VM_SSH_KEY}" >&2
    fi
    cat "${key}"
}

# Writes the provisioning user-data $1 and meta-data $2.
write_build_seed() {
    local userdata="$1" metadata="$2"
    local ssh_pub_key; ssh_pub_key="$(build_ssh_pub_key)"
    {
        echo "#cloud-config"
        echo ""
        cloud_init_user "${ssh_pub_key}"
        cat << YAML

write_files:
  - path: /root/llm-setup.sh
    permissions: '0755'
    encoding: b64
    content: $(base64 -w0 "${SCRIPT_DIR}/vm/guest-setup.sh")

runcmd:
  - [/root/llm-setup.sh, ${VM_USER}]

power_state:
  mode: reboot
  delay: 0
  message: "llm-companion setup complete — rebooting to start service"
YAML
    } > "${userdata}"
    cat > "${metadata}" << YAML
instance-id: llm-companion-build-$(date +%s)
local-hostname: llm-companion-build
YAML
}

# Waits for guest-setup.sh to finish, then for the service after the reboot.
wait_for_provisioning() {
    local elapsed=0 timeout=2400
    wait_for_ssh
    info "SSH is up — cloud-init setup is running (package upgrade + podman build, 10–20 min)."
    step "Waiting for Ansible provisioning to complete (polls every 20 s)..."
    until ssh_q "test -f \$HOME/.llm-companion-setup-done" 2>/dev/null; do
        elapsed=$((elapsed + 20))
        [[ ${elapsed} -ge ${timeout} ]] && \
            die "Provisioning did not finish after ${timeout}s. Check \$HOME/llm-setup.log in the VM (./vm.sh console)."
        sleep 20
    done
    info "Setup done — VM is rebooting to start llm-companion service."
    sleep 20
    wait_for_ssh
    wait_for_service
}

shutdown_vm() {
    step "Shutting down VM gracefully to bake the golden image..."
    ssh_q 'sudo shutdown -h now' 2>/dev/null || true
    local deadline=$(( SECONDS + 90 ))
    while vm_is_running && [[ ${SECONDS} -lt ${deadline} ]]; do sleep 3; done
    if vm_is_running; then
        warn "VM did not shut down in time; forcing stop..."
        kill "$(cat "${PID_FILE}")" 2>/dev/null || true
    fi
    rm -f "${PID_FILE}"
}

vm_build() {
    [[ -z "${NAME}" ]] && NAME="${DISTRO}"
    case "${DISTRO}" in
        fedora) VM_USER="fedora"; VM_GROUPS="wheel" ;;
        debian) VM_USER="debian"; VM_GROUPS="sudo"  ;;
        *) die "Unknown distro: ${DISTRO}. Supported values: fedora, debian" ;;
    esac
    if ! [[ "${RAM_GB}" =~ ^[0-9]+$ ]] || [[ "${RAM_GB}" -lt 1 ]]; then
        die "--ram must be an integer ≥ 1 (GB). Got: ${RAM_GB}"
    fi
    if [[ -n "${WG_PORT}" ]] && { ! [[ "${WG_PORT}" =~ ^[0-9]{1,5}$ ]] \
            || (( 10#${WG_PORT} < 1 || 10#${WG_PORT} > 65535 )); }; then
        die "--wg-port must be a port number, 1-65535. Got: ${WG_PORT}"
    fi
    setup_vm_paths

    if [[ -f "${GOLDEN_IMAGE}" ]]; then
        warn "Golden image already exists: ${GOLDEN_IMAGE}"
        warn "Run './vm.sh clean --name ${NAME}' to delete it before rebuilding."
        exit 0
    fi
    vm_is_running && \
        die "A QEMU instance for '${NAME}' is already running (pid $(cat "${PID_FILE}")).\n  This is likely a provisioning VM left over from an interrupted build.\n  Stop it first: ./vm.sh stop --name ${NAME}"

    find_iso_tool
    local cmd
    for cmd in wget curl; do
        command -v "${cmd}" &>/dev/null || die "Required tool not found: ${cmd}"
    done

    find_base_image
    download_base_image

    rm -f "${OVERLAY}"
    step "Creating ${DISK_GB}G overlay disk..."
    qemu-img create -f qcow2 -b "$(realpath "${VM_IMAGE}")" -F qcow2 "${OVERLAY}" "${DISK_GB}G"

    local userdata="${VM_DIR}/user-data-${NAME}" metadata="${VM_DIR}/meta-data-${NAME}"
    write_build_seed "${userdata}" "${metadata}"
    step "Creating cloud-init seed ISO..."
    make_seed_iso "${userdata}" "${metadata}"

    step "Launching QEMU VM for provisioning (${DISTRO} / ${NAME})..."
    launch_qemu "llm-companion-build-${NAME}" \
        -virtfs "local,path=${PROJECT_DIR},mount_tag=llm-companion,security_model=none,readonly=on"
    follow_console
    # On an abnormal exit (e.g. Ctrl-C), also kill the daemonized QEMU: it
    # would keep the overlay and the ports, and block the next build.
    trap 'kill "${TAIL_PID}" 2>/dev/null || true; [[ -f "${PID_FILE}" ]] && kill "$(cat "${PID_FILE}")" 2>/dev/null || true; stty sane 2>/dev/null || true' EXIT

    wait_for_provisioning
    shutdown_vm
    kill "${TAIL_PID}" 2>/dev/null || true
    trap - EXIT

    step "Converting overlay to golden image (this may take a few minutes)..."
    qemu-img convert -p -O qcow2 "${OVERLAY}" "${GOLDEN_IMAGE}"
    rm -f "${OVERLAY}" "${SEED_ISO}" "${userdata}" "${metadata}"

    banner "Golden image ready: ${GOLDEN_IMAGE}"
    write_conf_file
    write_unit_file
    echo "  Enable service:  ./vm.sh enable [--name ${NAME}]"
    echo "  Start now:       ./vm.sh start  [--name ${NAME}]"
    echo ""
}
