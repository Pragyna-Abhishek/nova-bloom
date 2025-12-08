#!/bin/zsh
# Builds tools/nbproc/.build/dneval (evaluation of the learned denoiser on train.py's eval dumps).
#   NOVA_METALLIB=tools/nbproc/.build/nova.metallib NOVA_DENOISER="Nova Bloom/Resources/denoiser.bin" \
#     tools/nbproc/.build/dneval tools/denoiser/runs/v1/eval
set -euo pipefail
ROOT="${0:A:h:h:h}"
NBPROC_MAIN="$ROOT/tools/denoiser/dneval/main.swift" NBPROC_NAME=dneval "$ROOT/tools/nbproc/build.sh"
