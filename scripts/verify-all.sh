#!/usr/bin/env bash
# Checks secrets, shell syntax, documentation, diffs and the five Swift packages.
# Optionally builds Release and runs the CCXTests host suite.
#
# Usage: scripts/verify-all.sh [--build]
#   --build     Also run ./scripts/build-and-run.sh --build-only --no-bump --release,
#               generate CCX.xcodeproj, and run the CCXTests host test target.
#   -h, --help  Show this help message.
#
# Environment:
#   DEVELOPER_DIR    Defaults to /Applications/Xcode.app/Contents/Developer.
#   SWIFT_TEST_ARGS  Optional extra flags forwarded to `swift test` (word-split).

set -euo pipefail

usage() {
  awk 'NR>1 { if (/^#/) { sub(/^# ?/, ""); print } else exit }' "$0"
}

RUN_BUILD=0
for arg in "$@"; do
  case "$arg" in
    --build) RUN_BUILD=1 ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown option: $arg" >&2
      usage >&2
      exit 2
      ;;
  esac
done

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

if command -v git >/dev/null 2>&1 && git rev-parse --git-dir >/dev/null 2>&1; then
  HOOKS_PATH="$(git config --get core.hooksPath 2>/dev/null || true)"
  if [[ "$HOOKS_PATH" != ".githooks" ]]; then
    echo "warning: git core.hooksPath is '${HOOKS_PATH:-<unset>}' (expected '.githooks'). Run: git config core.hooksPath .githooks" >&2
  fi
fi

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

if [[ -t 1 ]]; then
  C_GREEN=$'\033[32m'
  C_BOLD=$'\033[1m'
  C_DIM=$'\033[2m'
  C_RESET=$'\033[0m'
else
  C_GREEN=""
  C_BOLD=""
  C_DIM=""
  C_RESET=""
fi

SECONDS=0
PACKAGES=(CCXCore CCXAnnotate CCXCapture CCXPin CCXRecord)
TOTAL_STEPS=4
if [[ "$RUN_BUILD" -eq 1 ]]; then
  TOTAL_STEPS=6
fi

EXTRA_SWIFT_TEST_ARGS=()
if [[ -n "${SWIFT_TEST_ARGS:-}" ]]; then
  read -r -a EXTRA_SWIFT_TEST_ARGS <<< "$SWIFT_TEST_ARGS"
fi

echo "==> [1/$TOTAL_STEPS] Secret & local-config audit"
./scripts/check-secrets.sh --all

echo "==> [2/$TOTAL_STEPS] Shell syntax check (bash -n)"
for script in scripts/*.sh .githooks/*; do
  bash -n "$script"
done
echo "Shell syntax check passed."

echo "==> [3/$TOTAL_STEPS] Documentation, whitespace and conflict markers"
python3 scripts/check-docs.py
git diff --check
git diff --cached --check
echo "Git diff check passed."

echo "==> [4/$TOTAL_STEPS] SwiftPM unit tests (${#PACKAGES[@]} packages)"
for pkg in "${PACKAGES[@]}"; do
  echo "  -> Testing Packages/$pkg"
  swift test --package-path "Packages/$pkg" ${EXTRA_SWIFT_TEST_ARGS[@]+"${EXTRA_SWIFT_TEST_ARGS[@]}"}
done

if [[ "$RUN_BUILD" -eq 1 ]]; then
  echo "==> [5/$TOTAL_STEPS] Release build check"
  ./scripts/build-and-run.sh --build-only --no-bump --release

  echo "==> [6/$TOTAL_STEPS] Host unit tests (CCXTests)"
  if ! command -v xcodegen >/dev/null 2>&1; then
    echo "error: xcodegen not found. Install it with: brew install xcodegen" >&2
    exit 1
  fi
  xcodegen generate --spec project.yml --quiet
  ARCH="$(uname -m)"
  xcodebuild \
    -project CCX.xcodeproj \
    -scheme CCX \
    -configuration Debug \
    -enableCodeCoverage YES \
    -destination "platform=macOS,arch=$ARCH" \
    -derivedDataPath .build/xcode \
    -only-testing:CCXTests \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM= \
    ENABLE_HARDENED_RUNTIME=NO \
    OTHER_CODE_SIGN_FLAGS= \
    test
fi

echo ""
echo "${C_GREEN}${C_BOLD}==> ALL CHECKS PASSED (${SECONDS}s)${C_RESET}"
echo "  ${C_GREEN}PASS${C_RESET}  Secrets audit (./scripts/check-secrets.sh --all)"
echo "  ${C_GREEN}PASS${C_RESET}  Shell syntax for scripts and Git hooks"
echo "  ${C_GREEN}PASS${C_RESET}  Documentation and Git diff checks"
echo "  ${C_GREEN}PASS${C_RESET}  SwiftPM tests (${#PACKAGES[@]}/${#PACKAGES[@]} packages: ${PACKAGES[*]})"
if [[ "$RUN_BUILD" -eq 1 ]]; then
  echo "  ${C_GREEN}PASS${C_RESET}  Release build (./scripts/build-and-run.sh --build-only --no-bump --release)"
  echo "  ${C_GREEN}PASS${C_RESET}  Host unit tests (xcodebuild test -only-testing:CCXTests)"
else
  echo "  ${C_DIM}SKIP${C_RESET}  Release build & CCXTests (pass --build to include)"
fi
