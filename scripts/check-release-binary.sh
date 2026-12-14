#!/usr/bin/env bash
# Check every architecture in the final executable, including linked Swift packages.
set -euo pipefail

if [[ $# -ne 1 || ! -f "$1" || ! -s "$1" ]]; then
  echo "error: expected a nonempty CCX executable" >&2
  exit 1
fi

# Coverage embeds source paths in profile records. Never print matching binary data.
if LC_ALL=C grep -aFq -e '__llvm_prf' -e '__llvm_cov' -e '.profraw' \
  -e '/Users/' -e '/var/folders/' -e "$PWD/" -- "$1"; then
  echo "error: Release executable contains coverage instrumentation or local build paths" >&2
  exit 1
elif [[ $? -ne 1 ]]; then
  echo "error: could not inspect the Release executable" >&2
  exit 1
fi
echo "    [ok] No coverage markers or local build paths detected in the executable"
