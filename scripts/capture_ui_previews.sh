#!/usr/bin/env bash
set -euo pipefail

# Render 2x Retina visual audit previews of all core AetherTerm UI surfaces
# (Cloud Sync 4 sources, SFTP Settings, SSH Key Import, New SSH Session,
# About Dialog, Redesigned Sidebar Light/Dark, and Update Sheet Light/Dark).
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
