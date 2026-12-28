#!/usr/bin/env bash
set -euo pipefail

# Render local Retina previews for the workspace, groups, settings, SFTP,
# operations, security, sharing and updater, including compact and large-type states.
# Review paths and account metadata before sharing any individual captures.
#
# Usage:
#   ./scripts/capture_ui_previews.sh [OUTPUT_DIR]
# Default output directory: outputs/ui-preview-audit

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-${ROOT_DIR}/outputs/ui-preview-audit}"

mkdir -p "${OUT_DIR}"
echo "📸 Rendering 2x Retina UI audit screenshots to: ${OUT_DIR}"
APEX_CAPTURE_PREVIEW_DIR="${OUT_DIR}" swift test --jobs 2 --filter UILayoutPolishRegressionTests
echo "✅ Visual audit screenshots generated:"
ls -lh "${OUT_DIR}"/*.png
