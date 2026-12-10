#!/usr/bin/env bash
# Compile an Ed program to C with a bare-metal microcontroller's flags (RP2040:
# Cortex-M0+, no OS, no threads, atomic ARC, the C library's malloc). Nim-level
# only (-c): proves Ed's code compiles for the target. Linking needs a firmware
# project (e.g. iCap'n's build_pico.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
src="${1:-embedded/minimal.nim}"
nim c -c \
  --cpu:arm --os:any -d:ed_embedded \
  -d:nim_type_names -d:nim_preview_hash_ref \
  --mm:atomicArc -d:useMalloc --threads:off \
  --opt:size -d:release \
  --nimcache:"${NIMCACHE:-/tmp/ed-embedded-cache}" \
  --hints:off --path:src \
  "$src"
