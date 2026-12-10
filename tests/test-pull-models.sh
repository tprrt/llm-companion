#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Thomas Perrot <thomas.perrot@tupi.fr>
# SPDX-License-Identifier: GPL-3.0-only

# =============================================================================
# tests/test-pull-models.sh — Check pull-models.sh's model selection per
#                             hardware profile
#
# Runs `pull-models.sh --list` with faked hardware (LLM_ACCEL, LLM_VRAM_GB,
# LLM_RAM_GB) and compares the picked model of every category with the
# expected one. Catches catalogue, gate and priority-list mistakes before
# they reach a host. Needs no container and no network.
#
# Usage: tests/test-pull-models.sh
# =============================================================================

set -euo pipefail

SCRIPT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/scripts/pull-models.sh"
rc=0

# Prints the "category=tag" picks, sorted, on one line.
picks() {
    LLM_ACCEL="$1" LLM_VRAM_GB="$2" LLM_RAM_GB="$3" bash "${SCRIPT}" --list 2>/dev/null \
        | sed 's/\x1b\[[0-9;]*m//g' \
        | awk '/ BEST / {
                   tag = $0; sub(/^ +.{22} /, "", tag); sub(/ .*/, "", tag)
                   uses = $0; sub(/^.* BEST +/, "", uses)
                   n = split(uses, u, / \+ /)
                   for (i = 1; i <= n; i++) print u[i] "=" tag
               }' \
        | sort | tr '\n' ' ' | sed 's/ $//'
}

# expect ACCEL VRAM_GB TOTAL_RAM_GB "category=tag ..." (sorted by category)
expect() {
    local accel="$1" vram="$2" ram="$3" want="$4" got
    got="$(picks "${accel}" "${vram}" "${ram}")"
    if [[ "${got}" == "${want}" ]]; then
        printf 'ok    %-5s vram=%-3s ram=%-3s\n' "${accel}" "${vram}" "${ram}"
    else
        printf 'FAIL  %-5s vram=%-3s ram=%-3s\n  want: %s\n  got:  %s\n' "${accel}" "${vram}" "${ram}" "${want}" "${got}"
        rc=1
    fi
}

# Default reserve is 2 GB, so effective RAM = total - 2.
expect cpu  0  3  "embedding=embeddinggemma:300m"
expect cpu  0  4  "coding=qwen3.5:0.8b embedding=embeddinggemma:300m general=lfm3:1.7b task=qwen3.5:0.8b vision=qwen3.5:0.8b"
expect cpu  0  7  "coding=qwen3.5:4b embedding=embeddinggemma:300m general=ministral-3:3b task=qwen3.5:0.8b vision=ministral-3:3b"
expect cpu  0  10 "coding=mimo-v2.6:9b embedding=embeddinggemma:300m general=gemma4:e4b task=qwen3.5:0.8b vision=gemma4:e4b"
expect rocm 4  10 "coding=mimo-v2.6:9b embedding=embeddinggemma:300m general=gemma4:e4b task=qwen3.5:0.8b vision=gemma4:e4b"
expect rocm 12 32 "coding=mimo-v2.6:9b-q8_0 embedding=embeddinggemma:300m general=gemma4:12b task=qwen3.5:0.8b vision=gemma4:12b"
expect rocm 20 32 "coding=mimo-v2.6:9b-q8_0 embedding=embeddinggemma:300m general=gemma4:26b task=qwen3.5:0.8b vision=gemma4:26b"
expect rocm 24 32 "coding=qwen3.8:27b embedding=embeddinggemma:300m general=qwen3.8:27b task=qwen3.5:0.8b vision=qwen3.8:27b"
expect cuda 24 32 "coding=qwen3.8:27b embedding=embeddinggemma:300m general=qwen3.8:27b task=qwen3.5:0.8b vision=qwen3.8:27b"
expect cuda 32 64 "coding=flint:40b embedding=embeddinggemma:300m general=qwen3.8:27b task=qwen3.5:0.8b vision=qwen3.8:27b"
expect rocm 48 64 "coding=flint:40b embedding=embeddinggemma:300m general=qwen3.8:27b task=qwen3.5:0.8b vision=qwen3.8:27b"

# expect_models ACCEL VRAM_GB TOTAL_RAM_GB LIST "tag ..." (sorted): the tags
# --models LIST pulls, which adds the embedding and task models.
expect_models() {
    local accel="$1" vram="$2" ram="$3" list="$4" want="$5" got
    got="$(LLM_ACCEL="${accel}" LLM_VRAM_GB="${vram}" LLM_RAM_GB="${ram}" \
        bash "${SCRIPT}" --models "${list}" --list 2>/dev/null \
        | sed 's/\x1b\[[0-9;]*m//g' \
        | awk '/ PULL / { tag = $0; sub(/^ +.{22} /, "", tag); sub(/ .*/, "", tag); print tag }' \
        | sort | tr '\n' ' ' | sed 's/ $//')"
    if [[ "${got}" == "${want}" ]]; then
        printf 'ok    %-5s vram=%-3s ram=%-3s --models %s\n' "${accel}" "${vram}" "${ram}" "${list}"
    else
        printf 'FAIL  %-5s vram=%-3s ram=%-3s --models %s\n  want: %s\n  got:  %s\n' \
            "${accel}" "${vram}" "${ram}" "${list}" "${want}" "${got}"
        rc=1
    fi
}

expect_models cpu  0  8  "qwen3.5:4b" "embeddinggemma:300m qwen3.5:0.8b qwen3.5:4b"
# Placed by hand even though it does not fit: pulled, with a warning.
expect_models cpu  0  8  "flint:40b" "embeddinggemma:300m flint:40b qwen3.5:0.8b"
expect_models cuda 32 64 "qwen3.8:27b,flint:40b" "embeddinggemma:300m flint:40b qwen3.5:0.8b qwen3.8:27b"
# An unknown tag stops the script.
if LLM_ACCEL=cpu LLM_VRAM_GB=0 LLM_RAM_GB=8 bash "${SCRIPT}" --models nope:1b --list >/dev/null 2>&1; then
    printf 'FAIL  --models nope:1b was accepted\n'
    rc=1
else
    printf 'ok    --models nope:1b refused\n'
fi

exit "${rc}"
