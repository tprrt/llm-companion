#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only
# Runs once as root in the VM that vm.sh build provisions (cloud-init runcmd):
# copies the project from the 9p share and runs setup-host.sh as user $1.

set -euo pipefail
user="$1"
home="/home/${user}"
exec > >(tee -a "${home}/llm-setup.log") 2>&1
ts() { echo "[$(date '+%H:%M:%S')]"; }

echo "$(ts) ── llm-companion VM setup starting ────────────────────────────"
echo "$(ts) Mounting 9p share..."
modprobe 9pnet_virtio
mkdir -p /mnt/llm-companion
mount -t 9p -o trans=virtio,version=9p2000.L,msize=104857600 \
    llm-companion /mnt/llm-companion
echo "$(ts) 9p share mounted at /mnt/llm-companion"

echo "$(ts) Copying project files..."
# Leave out vm-test/ (VM images, the host's VM SSH key), dotfiles and the
# host-side VM scripts.
mkdir -p "${home}/llm-companion"
tar -C /mnt/llm-companion --exclude=./vm-test --exclude='./.??*' \
    --exclude=./scripts/vm.sh --exclude=./scripts/vm -cf - . \
    | tar -C "${home}/llm-companion" -xf -
chown -R "${user}:${user}" "${home}/llm-companion"
chmod +x "${home}"/llm-companion/scripts/*.sh
echo "$(ts) Project files ready at ${home}/llm-companion"

echo "$(ts) Installing Ansible..."
if command -v dnf >/dev/null; then
    dnf install -y ansible-core
else
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y ansible
fi
echo "$(ts) Ansible installed"

echo "$(ts) Running setup-host.sh..."
# shellcheck disable=SC2016
sudo -u "${user}" bash -c 'cd "$HOME/llm-companion" && ./scripts/setup-host.sh --ansible-user "$1" --no-start' _ "${user}"
echo "$(ts) setup-host.sh complete"

touch "${home}/.llm-companion-setup-done"
chown "${user}:${user}" "${home}/.llm-companion-setup-done"
echo "$(ts) ── Setup complete ──────────────────────────────────────────────"
