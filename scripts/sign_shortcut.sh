#!/usr/bin/env bash
set -euo pipefail

# Generate a shortcut for the caller's App signing identity on macOS.
# Usage: bash scripts/sign_shortcut.sh org.example.jiyibi ABCDE12345

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
UNSIGNED="${ROOT_DIR}/scripts/Jiyibi.unsigned.plist"
OUT="${ROOT_DIR}/App/Jiyibi.shortcut"
BUNDLE_ID="${1:-}"
TEAM_ID="${2:-}"

if [[ ! "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]] || [[ ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "Usage: bash scripts/sign_shortcut.sh <your-bundle-id> <your-10-character-team-id>" >&2
  exit 2
fi

if ! command -v shortcuts >/dev/null 2>&1; then
  echo "ERROR: macOS 'shortcuts' CLI not found." >&2
  exit 1
fi

TMP_BIN="$(mktemp -t jiyibi-shortcut).shortcut"
trap 'rm -f "${TMP_BIN}"' EXIT

plutil -convert binary1 -o "${TMP_BIN}" "${UNSIGNED}"
plutil -replace WFWorkflowActions.2.WFWorkflowActionIdentifier -string "${BUNDLE_ID}.RecordScreenshotIntent" "${TMP_BIN}"
plutil -replace WFWorkflowActions.2.WFWorkflowActionParameters.AppIntentDescriptor.BundleIdentifier -string "${BUNDLE_ID}" "${TMP_BIN}"
plutil -replace WFWorkflowActions.2.WFWorkflowActionParameters.AppIntentDescriptor.TeamIdentifier -string "${TEAM_ID}" "${TMP_BIN}"
shortcuts sign --mode anyone --input "${TMP_BIN}" --output "${OUT}"

echo "Signed shortcut written to: ${OUT}"
ls -lh "${OUT}"
