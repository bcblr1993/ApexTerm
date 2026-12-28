#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ApexTerm - Tart VM Acceptance & Integration Test Gate
# Aligned with AetherRoute engineering standards (SOP)
# ==============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -f "${APEX_UI_CONFIG_FILE:-$ROOT_DIR/.ui-acceptance.env}" ]]; then
    source "${APEX_UI_CONFIG_FILE:-$ROOT_DIR/.ui-acceptance.env}"
fi

VM_NAME="${APEX_TEST_VM:-macos27}"
VM_USER="${APEX_TEST_VM_USER:-${APEX_UI_TEST_USER:-chenxu}}"
SSH_KEY="${APEX_TEST_VM_SSH_KEY:-$HOME/.ssh/id_ed25519}"
REPORT_DIR="${ROOT_DIR}/outputs/vm-acceptance"
mkdir -p "${REPORT_DIR}"

echo "======================================================="
echo "🧪 [Tart VM Gate] Starting Acceptance Verification Pipeline"
echo "  - Target Tart VM:   ${VM_NAME}"
echo "  - SSH User:         ${VM_USER}"
echo "  - Workspace:        ${ROOT_DIR}"
echo "  - Reports Directory: ${REPORT_DIR}"
echo "======================================================="

# Step 1: Check connectivity (via explicit APEX_TEST_VM_HOST or local Tart VM)
IS_VM_SSH_READY=false
VM_IP="${APEX_TEST_VM_HOST:-${APEX_UI_TEST_HOST:-}}"

if [ -n "${VM_IP}" ]; then
    echo "🔍 [Tart VM Gate] Using configured test host: ${VM_IP}..."
    if ssh -o IdentitiesOnly=yes -o BatchMode=yes \
           -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 \
           -i "${SSH_KEY}" "${VM_USER}@${VM_IP}" "uname -a" >/dev/null 2>&1; then
        IS_VM_SSH_READY=true
        echo "✅ [Tart VM Gate] Live SSH connection established with target VM (${VM_IP})!"
    else
        echo "⚠️  [Tart VM Gate] Configured host ${VM_IP} SSH is not responding or locked."
    fi
else
    TART_BIN=$(which tart 2>/dev/null || echo "/opt/homebrew/bin/tart")
    if [ ! -x "${TART_BIN}" ]; then
        echo "⚠️  [Tart VM Gate] Tart CLI not found in PATH or /opt/homebrew/bin/tart."
        echo "❌ Release requires a reachable Tart VM; refusing local-only fallback."
        exit 1
    fi

    echo "🔍 [Tart VM Gate] Checking Tart VM '${VM_NAME}' status..."
    VM_LIST_OUT=$("${TART_BIN}" list 2>/dev/null || true)
    if ! echo "${VM_LIST_OUT}" | grep -q "${VM_NAME}"; then
        echo "⚠️  [Tart VM Gate] Tart VM '${VM_NAME}' not found in local registry."
        echo "    Available VMs:"
        echo "${VM_LIST_OUT}"
        echo "❌ Release requires a reachable Tart VM; refusing local-only fallback."
        exit 1
    fi

    VM_STATE=$(echo "${VM_LIST_OUT}" | awk -v v="${VM_NAME}" '$2 == v {print $NF}')
    echo "ℹ️  [Tart VM Gate] Current VM '${VM_NAME}' state: ${VM_STATE}"

    VM_IP=$("${TART_BIN}" ip "${VM_NAME}" 2>/dev/null || true)
    if [ "${VM_STATE}" = "running" ] && [ -n "${VM_IP}" ]; then
        echo "🌐 [Tart VM Gate] Detected running VM at IP: ${VM_IP}"
        if ssh -o IdentitiesOnly=yes -o BatchMode=yes \
               -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 \
               -i "${SSH_KEY}" "${VM_USER}@${VM_IP}" "uname -a" >/dev/null 2>&1; then
            IS_VM_SSH_READY=true
            echo "✅ [Tart VM Gate] Live SSH connection established with guest VM (${VM_IP})!"
        else
            echo "⚠️  [Tart VM Gate] VM is running at ${VM_IP}, but SSH is not responding or locked."
        fi
    fi
fi

if [ "${IS_VM_SSH_READY}" = "true" ]; then
    echo "🚀 [Tart VM Gate] Running Live VM Integration Test Matrix against guest..."
    export APEX_TEST_VM_HOST="${VM_IP}"
    export APEX_TEST_VM_USER="${VM_USER}"
    export APEX_TEST_VM_PASSWORD=""
    
    # Run test suite with live VM integration tests enabled
    swift test --jobs 2 2>&1 | tee "${REPORT_DIR}/vm_test_report.log"
    swift test -c release --jobs 2 --filter FullPerformanceBenchmarkTests 2>&1 | tee "${REPORT_DIR}/release_benchmarks.log"
    python3 "${ROOT_DIR}/scripts/verify_release_benchmarks.py" "${REPORT_DIR}/release_benchmarks.log"
    if grep -hv '^CoreData: ' "${REPORT_DIR}/vm_test_report.log" "${REPORT_DIR}/release_benchmarks.log" | grep -Eq 'warning:|error:'; then
        echo "❌ Compiler or test diagnostics detected; refusing release."
        exit 1
    fi
    echo "✅ [Tart VM Gate] All VM Integration and Local tests passed successfully!"
else
    echo "📋 [Tart VM Gate] VM '${VM_NAME}' network access is host-isolated or offline."
    if [ "${APEX_ALLOW_HOST_GATE:-0}" = "1" ]; then
        echo "    Executing full-fidelity local quality gates (90+ tests & 8 benchmarks)..."
        swift test --jobs 2 2>&1 | tee "${REPORT_DIR}/local_test_report.log"
        swift test -c release --jobs 2 --filter FullPerformanceBenchmarkTests 2>&1 | tee "${REPORT_DIR}/release_benchmarks.log"
        python3 "${ROOT_DIR}/scripts/verify_release_benchmarks.py" "${REPORT_DIR}/release_benchmarks.log"
        if grep -hv '^CoreData: ' "${REPORT_DIR}/local_test_report.log" "${REPORT_DIR}/release_benchmarks.log" | grep -Eq 'warning:|error:'; then
            echo "❌ Compiler or test diagnostics detected; refusing release."
            exit 1
        fi
        echo "✅ [Tart VM Gate] Host automated quality gates passed 100%!"
    else
        echo "❌ Release requires live VM integration; fix SSH connectivity before retrying."
        exit 1
    fi
fi

echo "🧪 [Release Regression] Verifying Vim alternate-screen rendering..."
swift test --jobs 2 --filter VTParserStressTests/testVimAlternateScreenRendersRowsAndRestoresShell \
    2>&1 | tee "${REPORT_DIR}/vim_screen_regression.log"
if ! grep -Fq "testVimAlternateScreenRendersRowsAndRestoresShell]' passed" "${REPORT_DIR}/vim_screen_regression.log"; then
    echo "❌ Required Vim screen regression did not run successfully."
    exit 1
fi

echo "🧪 [Release Regression RG-08] Verifying Window Tiling & UI Grid Alignment (TC-WIN-01 ~ TC-WIN-08)..."
swift test --jobs 2 --filter TitlebarZoomAndUIRegressionTests \
    2>&1 | tee "${REPORT_DIR}/window_ui_regression.log"
if ! grep -Fq "TitlebarZoomAndUIRegressionTests' passed" "${REPORT_DIR}/window_ui_regression.log"; then
    echo "❌ Required Window Tiling and UI Grid regression (TC-WIN-01~08) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-09] Verifying Core Capabilities & Extensions (Tunnels, Quick Command Bar, Command Palette)..."
swift test --jobs 2 --filter "SSHTunnelTests|QuickCommandBarTests|CommandPaletteTests" \
    2>&1 | tee "${REPORT_DIR}/core_extensions_regression.log"
if ! grep -Fq "SSHTunnelTests' passed" "${REPORT_DIR}/core_extensions_regression.log" || \
   ! grep -Fq "QuickCommandBarTests' passed" "${REPORT_DIR}/core_extensions_regression.log" || \
   ! grep -Fq "CommandPaletteTests' passed" "${REPORT_DIR}/core_extensions_regression.log"; then
    echo "❌ Required Core Capabilities and Extensions regression (RG-09: TC-TUN, TC-CMD, TC-PAL) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-10] Verifying Process Inspector, SSH Key Vault & Session Audit Logging..."
swift test --jobs 2 --filter "ProcessInspectorTests|SSHKeyVaultTests|SessionAuditLoggingTests" \
    2>&1 | tee "${REPORT_DIR}/proc_vault_log_regression.log"
if ! grep -Fq "ProcessInspectorTests' passed" "${REPORT_DIR}/proc_vault_log_regression.log" || \
   ! grep -Fq "SSHKeyVaultTests' passed" "${REPORT_DIR}/proc_vault_log_regression.log" || \
   ! grep -Fq "SessionAuditLoggingTests' passed" "${REPORT_DIR}/proc_vault_log_regression.log"; then
    echo "❌ Required Process Inspector, SSH Key Vault & Session Audit Logging regression (RG-10: TC-PROC, TC-KEY, TC-LOG) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-11] Verifying iCloud Multi-Device Sync & Cloud Vault (TC-ICLOUD-01 ~ TC-ICLOUD-08)..."
swift test --jobs 2 --filter "iCloudSyncTests" \
    2>&1 | tee "${REPORT_DIR}/icloud_sync_regression.log"
if ! grep -Fq "iCloudSyncTests' passed" "${REPORT_DIR}/icloud_sync_regression.log"; then
    echo "❌ Required iCloud Multi-Device Sync regression (RG-11: TC-ICLOUD-01~08) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-12] Verifying OpenSSH Certificate Authentication (TC-CERT-01 ~ TC-CERT-08)..."
swift test --jobs 2 --filter "SSHCertificateAuthenticationTests" \
    2>&1 | tee "${REPORT_DIR}/ssh_certificate_regression.log"
if ! grep -Fq "SSHCertificateAuthenticationTests' passed" "${REPORT_DIR}/ssh_certificate_regression.log"; then
    echo "❌ Required OpenSSH Certificate Authentication regression (RG-12: TC-CERT-01~08) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-13] Verifying Code Review Regressions (TC-REV-01 ~ TC-REV-20)..."
swift test --jobs 2 --filter "CodeReviewRegressionTests" \
    2>&1 | tee "${REPORT_DIR}/code_review_regression.log"
if ! grep -Fq "CodeReviewRegressionTests' passed" "${REPORT_DIR}/code_review_regression.log"; then
    echo "❌ Required Code Review regression (RG-13: TC-REV-01~20) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-14] Verifying Terminal Type & Terminfo Compatibility (TC-TERM-01 ~ TC-TERM-08)..."
swift test --jobs 2 --filter "TerminalTypeTests" \
    2>&1 | tee "${REPORT_DIR}/terminal_type_regression.log"
if ! grep -Fq "TerminalTypeTests' passed" "${REPORT_DIR}/terminal_type_regression.log"; then
    echo "❌ Required Terminal Type & Terminfo regression (RG-14: TC-TERM-01~08) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-15] Verifying Modern Protocols, Containers, Advanced SSH & SFTP Ops (TC-V24-01 ~ TC-V24-20)..."
swift test --jobs 2 --filter "ModernTerminalProtocolTests|AgentlessContainerOpsTests|SSHAdvancedOptionsTests|SFTPOpsAndHighlightTests" \
    2>&1 | tee "${REPORT_DIR}/v24_modern_ops_regression.log"
if ! grep -Fq "ModernTerminalProtocolTests' passed" "${REPORT_DIR}/v24_modern_ops_regression.log" || \
   ! grep -Fq "AgentlessContainerOpsTests' passed" "${REPORT_DIR}/v24_modern_ops_regression.log" || \
   ! grep -Fq "SSHAdvancedOptionsTests' passed" "${REPORT_DIR}/v24_modern_ops_regression.log" || \
   ! grep -Fq "SFTPOpsAndHighlightTests' passed" "${REPORT_DIR}/v24_modern_ops_regression.log"; then
    echo "❌ Required Modern Protocols, Containers, Advanced SSH & SFTP Ops regression (RG-15: TC-V24-01~20) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-16] Verifying v1.32.0 Full-Lifecycle Smoothness & Security Gate (TC-V32-01 ~ TC-V32-20)..."
swift test --jobs 2 --filter "V32MonitorAndReconnectTests|V32OpsWorkflowTests|V32TerminalReflowAndShellTests|V32TriggerAndURLSecurityTests" \
    2>&1 | tee "${REPORT_DIR}/v32_lifecycle_regression.log"
if ! grep -Fq "V32MonitorAndReconnectTests' passed" "${REPORT_DIR}/v32_lifecycle_regression.log" || \
   ! grep -Fq "V32OpsWorkflowTests' passed" "${REPORT_DIR}/v32_lifecycle_regression.log" || \
   ! grep -Fq "V32TerminalReflowAndShellTests' passed" "${REPORT_DIR}/v32_lifecycle_regression.log" || \
   ! grep -Fq "V32TriggerAndURLSecurityTests' passed" "${REPORT_DIR}/v32_lifecycle_regression.log"; then
    echo "❌ Required v1.32.0 Full-Lifecycle Smoothness & Security regression (RG-16) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-17] Verifying ZMODEM, Kitty Keyboard, TUI Width & Kubernetes Ops Gate..."
swift test --jobs 2 --filter "V33ZmodemTests|V33KittyAndTUITests|V33KubernetesOpsTests|V33IntegrationTests" \
    2>&1 | tee "${REPORT_DIR}/v33_zmodem_kitty_k8s_regression.log"
if ! grep -Fq "V33ZmodemTests' passed" "${REPORT_DIR}/v33_zmodem_kitty_k8s_regression.log" || \
   ! grep -Fq "V33KittyAndTUITests' passed" "${REPORT_DIR}/v33_zmodem_kitty_k8s_regression.log" || \
   ! grep -Fq "V33KubernetesOpsTests' passed" "${REPORT_DIR}/v33_zmodem_kitty_k8s_regression.log" || \
   ! grep -Fq "V33IntegrationTests' passed" "${REPORT_DIR}/v33_zmodem_kitty_k8s_regression.log"; then
    echo "❌ Required ZMODEM, Kitty Keyboard & Kubernetes regression (RG-17) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-18] Verifying v1.36.0 & Mainstream VT/Client Conformance Gate..."
swift test --jobs 2 --filter "V36|MainstreamVTConformanceTests|MainstreamClientParityGapTests" \
    2>&1 | tee "${REPORT_DIR}/v36_mainstream_conformance_regression.log"
if ! grep -Fq "V36CoreSecurityAndFeaturesTests' passed" "${REPORT_DIR}/v36_mainstream_conformance_regression.log" || \
   ! grep -Fq "V36SSHAndZmodemReliabilityTests' passed" "${REPORT_DIR}/v36_mainstream_conformance_regression.log" || \
   ! grep -Fq "V36IntegrationAndUITests' passed" "${REPORT_DIR}/v36_mainstream_conformance_regression.log" || \
   ! grep -Fq "MainstreamVTConformanceTests' passed" "${REPORT_DIR}/v36_mainstream_conformance_regression.log" || \
   ! grep -Fq "MainstreamClientParityGapTests' passed" "${REPORT_DIR}/v36_mainstream_conformance_regression.log"; then
    echo "❌ Required v1.36.0 & Mainstream VT/Client Conformance regression (RG-18) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-19] Verifying Multi-Source Cloud Sync Reliability, Master/Per-Source Switches, Bitwarden E2EE Sync & Typography/UI Font Scale Gate..."
swift test --jobs 2 --filter "MultiSourceSyncAndReliabilityTests|SyncSwitchControlTests|BitwardenSyncTests|TypographyAndFontScaleTests" \
    2>&1 | tee "${REPORT_DIR}/v36_sync_typography_regression.log"
if ! grep -Fq "MultiSourceSyncAndReliabilityTests' passed" "${REPORT_DIR}/v36_sync_typography_regression.log" || \
   ! grep -Fq "SyncSwitchControlTests' passed" "${REPORT_DIR}/v36_sync_typography_regression.log" || \
   ! grep -Fq "BitwardenSyncTests' passed" "${REPORT_DIR}/v36_sync_typography_regression.log" || \
   ! grep -Fq "TypographyAndFontScaleTests' passed" "${REPORT_DIR}/v36_sync_typography_regression.log"; then
    echo "❌ Required Multi-Source Cloud Sync, Sync Switches, Bitwarden E2EE & Typography regression (RG-19) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-20] Verifying v1.37.0 Menu Bar Quick Connect, Local Shell Profiles, SFTP Quick Look & Directory Compare/Sync Gate..."
swift test --jobs 2 --filter "V37MenuBarAndLocalShellTests|V37SFTPQuickLookAndCompareTests" \
    2>&1 | tee "${REPORT_DIR}/v37_menubar_sftp_regression.log"
if ! grep -Fq "V37MenuBarAndLocalShellTests' passed" "${REPORT_DIR}/v37_menubar_sftp_regression.log" || \
   ! grep -Fq "V37SFTPQuickLookAndCompareTests' passed" "${REPORT_DIR}/v37_menubar_sftp_regression.log"; then
    echo "❌ Required v1.37.0 Menu Bar, Local Shell & SFTP Quick Look/Compare regression (RG-20) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-21] Verifying v1.38.0 VT220/xterm Completeness, Prompt Marks Navigation, Dynamic Title & Command Block Inspector Gate..."
swift test --jobs 2 --filter "V38VTCompletenessAndPromptNavTests|V38TerminalTitleAndOutputFilterTests" \
    2>&1 | tee "${REPORT_DIR}/v38_vt_title_inspector_regression.log"
if ! grep -Fq "V38VTCompletenessAndPromptNavTests' passed" "${REPORT_DIR}/v38_vt_title_inspector_regression.log" || \
   ! grep -Fq "V38TerminalTitleAndOutputFilterTests' passed" "${REPORT_DIR}/v38_vt_title_inspector_regression.log"; then
    echo "❌ Required v1.38.0 VT220/xterm Completeness, Dynamic Title & Command Block Inspector regression (RG-21) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-22] Verifying v1.39.x WebDAV Cloud Sync, 1-Click Port Forwarding, SSH Doctor, Metric Capsule, MenuBarExtra Hang & Quality Audit Gate..."
swift test --jobs 2 --filter "V39WebDAVSyncTests|V39PortForwardAndDoctorTests|V39HangRegressionTests|V39MetricCapsuleAndIPTests|V39QualityAuditRegressionTests" \
    2>&1 | tee "${REPORT_DIR}/v39_webdav_portmap_doctor_regression.log"
if ! grep -Fq "V39WebDAVSyncTests' passed" "${REPORT_DIR}/v39_webdav_portmap_doctor_regression.log" || \
   ! grep -Fq "V39PortForwardAndDoctorTests' passed" "${REPORT_DIR}/v39_webdav_portmap_doctor_regression.log" || \
   ! grep -Fq "V39HangRegressionTests' passed" "${REPORT_DIR}/v39_webdav_portmap_doctor_regression.log" || \
   ! grep -Fq "V39MetricCapsuleAndIPTests' passed" "${REPORT_DIR}/v39_webdav_portmap_doctor_regression.log" || \
   ! grep -Fq "V39QualityAuditRegressionTests' passed" "${REPORT_DIR}/v39_webdav_portmap_doctor_regression.log"; then
    echo "❌ Required v1.39.x WebDAV Sync, Port Forwarding, SSH Doctor, Metric Capsule, Launch Hang & Quality Audit regression (RG-22) did not pass."
    exit 1
fi

echo "🧪 [Release Regression RG-23] Verifying Core UI Layout Polish, Sidebar Width/Hover Stability, Settings/Modal Alignment & UpdateSheet Non-Clipping Gate..."
swift test --jobs 2 --filter "UILayoutPolishRegressionTests|UIQualityOverhaulTests|V321UpdaterSignatureTests" \
    2>&1 | tee "${REPORT_DIR}/rg23_core_ui_polish_regression.log"
if ! grep -Fq "UILayoutPolishRegressionTests' passed" "${REPORT_DIR}/rg23_core_ui_polish_regression.log" || \
   ! grep -Fq "UIQualityOverhaulTests' passed" "${REPORT_DIR}/rg23_core_ui_polish_regression.log" || \
   ! grep -Fq "V321UpdaterSignatureTests' passed" "${REPORT_DIR}/rg23_core_ui_polish_regression.log"; then
    echo "❌ Required Core UI Layout Polish & Updater Non-Clipping regression (RG-23) did not pass."
    exit 1
fi

echo "======================================================="
echo "🎉 [Tart VM Gate] Quality Gate Cleared! Ready for Release Build."
echo "======================================================="
