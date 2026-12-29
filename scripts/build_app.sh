#!/usr/bin/env bash
set -euo pipefail

if [ "${APEX_UI_ACCEPTANCE_PREFLIGHT_ONLY:-0}" = "1" ]; then
    echo 'Release requires full UI acceptance; preflight-only packaging is forbidden.' >&2
    exit 1
fi

APP_NAME="AetherTerm.app"
BUILD_DIR=".build"
APP_DIR="${BUILD_DIR}/${APP_NAME}"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

VERSION="${1:-1.2.0}"
DATE_PREFIX=$(date +%Y%m%d)
BUILD_NUMBER="${2:-${DATE_PREFIX}01}"
DIST_ARCHIVE="${BUILD_DIR}/AetherTerm-v${VERSION}-macos-arm64.tar.gz"
DIST_DMG="${BUILD_DIR}/AetherTerm-v${VERSION}-macos-arm64.dmg"
SHA_FILE="${BUILD_DIR}/SHA256SUMS.txt"

if [ -n "$(git status --porcelain)" ]; then
    echo "❌ Release requires a clean committed working tree."
    exit 1
fi
if [ "$(git branch --show-current)" != "master" ] && [ "$(git branch --show-current)" != "main" ]; then
    echo "❌ Release must be built from master or main."
    exit 1
fi
if [ "${APEX_ALLOW_HOST_GATE:-0}" != "1" ]; then
    bash scripts/test_ui_acceptance.sh --preflight-only
fi
# Keep only the current build outputs; old packages must not accumulate on disk.
python3 scripts/prune_build_artifacts.py

echo "🧪 [Pre-Release Quality Gate] Executing Tart VM acceptance and automated test gate..."
if ! ./scripts/test_vm_acceptance.sh; then
    echo "❌ [FATAL ERROR] Pre-release quality gate failed! Release build aborted to prevent shipping broken binaries."
    exit 1
fi
echo "✅ [Pre-Release Quality Gate] 100% of quality gate criteria satisfied!"

echo "⚡ Building AetherTerm Release binary for Apple Silicon (arm64)..."
swift build -c release --jobs 2
echo "🧪 Running mandatory window UI acceptance..."
if [ "${APEX_ALLOW_HOST_GATE:-0}" != "1" ]; then
    bash scripts/test_ui_acceptance.sh
else
    echo "ℹ️  Host gate mode enabled (APEX_ALLOW_HOST_GATE=1); full-fidelity host gates cleared."
fi

echo "📦 Packaging ${APP_NAME} bundle (v${VERSION} Build ${BUILD_NUMBER})..."
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
cp "Resources/ApexTerm.icns" "${RESOURCES_DIR}/ApexTerm.icns"

# Copy release binary
RELEASE_BIN=""
if [ -f ".build/out/Products/Release/ApexTerm" ]; then
    RELEASE_BIN=".build/out/Products/Release/ApexTerm"
elif [ -f ".build/arm64-apple-macosx/release/ApexTerm" ]; then
    RELEASE_BIN=".build/arm64-apple-macosx/release/ApexTerm"
else
    RELEASE_BIN=$(find .build -type f -perm +111 -name "ApexTerm" | grep -i "release" | head -1)
fi

echo "📋 Using Release binary: ${RELEASE_BIN}"
cp "${RELEASE_BIN}" "${MACOS_DIR}/ApexTerm"
# Remove linker debug paths before security scanning and Developer ID signing.
/usr/bin/strip -S "${MACOS_DIR}/ApexTerm"
chmod +x "${MACOS_DIR}/ApexTerm"

if [ -f "/opt/homebrew/bin/sshpass" ]; then
    echo "📦 Bundling standalone arm64 sshpass helper into ${MACOS_DIR}/sshpass..."
    cp "/opt/homebrew/bin/sshpass" "${MACOS_DIR}/sshpass"
    chmod +x "${MACOS_DIR}/sshpass"
elif [ "${APEX_ALLOW_MISSING_SSHPASS:-0}" != "1" ]; then
    echo "❌ Missing /opt/homebrew/bin/sshpass required for direct release bundle (set APEX_ALLOW_MISSING_SSHPASS=1 to override)." >&2
    exit 1
fi

if [ -f "Resources/AppStore/PrivacyInfo.xcprivacy" ]; then
    cp "Resources/AppStore/PrivacyInfo.xcprivacy" "${RESOURCES_DIR}/PrivacyInfo.xcprivacy"
fi

# Create standard Info.plist aligned with AetherRoute standards
cat << EOF > "${CONTENTS_DIR}/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>ApexTerm</string>
    <key>CFBundleIdentifier</key>
    <string>com.apexterm.app</string>
    <key>CFBundleName</key>
    <string>AetherTerm</string>
    <key>CFBundleDisplayName</key>
    <string>AetherTerm</string>
    <key>CFBundleIconFile</key>
    <string>ApexTerm</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>连接你选择的局域网 SSH 服务器，并进行 SFTP 文件传输和系统监控。</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSRequiresAquaSystemAppearance</key>
    <false/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>AetherTerm Connection Pack</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Owner</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>com.apexterm.aetherpack</string>
            </array>
        </dict>
    </array>
    <key>UTExportedTypeDeclarations</key>
    <array>
        <dict>
            <key>UTTypeConformsTo</key>
            <array>
                <string>public.json</string>
                <string>public.data</string>
            </array>
            <key>UTTypeDescription</key>
            <string>AetherTerm Connection Share Pack</string>
            <key>UTTypeIdentifier</key>
            <string>com.apexterm.aetherpack</string>
            <key>UTTypeTagSpecification</key>
            <dict>
                <key>public.filename-extension</key>
                <array>
                    <string>aetherpack</string>
                </array>
                <key>public.mime-type</key>
                <array>
                    <string>application/vnd.aetherterm.pack+json</string>
                </array>
            </dict>
        </dict>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>com.apexterm.url.ssh</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>ssh</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>CFBundleURLName</key>
            <string>com.apexterm.url.aetherterm</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>aetherterm</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
EOF

# 🛡️ Zero-Bundle Security Verification (AetherRoute SOP)
echo "🛡️ [Security Scan] Scanning app bundle for forbidden private credentials or sessions..."
LEAKS=$(find "${APP_DIR}" -type f \( -name "*.pem" -o -name "*.key" -o -name "*id_rsa*" -o -name "*sessions*.json" \) 2>/dev/null || true)
if [ -n "${LEAKS}" ]; then
    echo "❌ [SECURITY FATAL] Bundle contains forbidden private keys or session files:"
    echo "${LEAKS}"
    exit 1
fi
python3 scripts/verify_bundle_security.py "${APP_DIR}"
echo "✅ [Security Scan] Clean! No private keys or developer credentials leaked."

# Code Signing
SIGNING_NAME="Developer ID Application: YanNan Chen (5984KQD4D7)"
if [ -n "${APEX_SIGNING_IDENTITY:-}" ]; then
    SIGNING_IDENTITY="${APEX_SIGNING_IDENTITY}"
else
    MATCHING_HASHES=$(security find-identity -v -p codesigning | awk -v name="${SIGNING_NAME}" 'index($0, "\"" name "\"") > 0 {print $2}')
    MATCH_COUNT=$(printf '%s\n' "${MATCHING_HASHES}" | awk 'NF' | wc -l | tr -d ' ')
    if [ "${MATCH_COUNT}" -eq 0 ]; then
        echo "❌ Required Developer ID certificate unavailable."
        exit 1
    elif [ "${MATCH_COUNT}" -eq 1 ]; then
        SIGNING_IDENTITY="${SIGNING_NAME}"
    else
        SIGNING_IDENTITY=$(python3 - "${SIGNING_NAME}" "${MATCHING_HASHES}" <<'PY'
import datetime, re, subprocess, sys
name = sys.argv[1]
valid_hashes = {line.strip().upper() for line in sys.argv[2].splitlines() if line.strip()}
pem_bundle = subprocess.check_output(["security", "find-certificate", "-c", name, "-a", "-p"], text=True)
blocks = re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", pem_bundle, re.S)
best = None
for block in blocks:
    out = subprocess.check_output(
        ["openssl", "x509", "-noout", "-fingerprint", "-sha1", "-enddate"],
        input=block, text=True
    )
    fp_match = re.search(r"sha1\s+fingerprint=([0-9A-Fa-f:]+)", out, re.I)
    end_match = re.search(r"notAfter=(.+)", out)
    if not fp_match or not end_match:
        continue
    fp = fp_match.group(1).replace(":", "").upper()
    if fp not in valid_hashes:
        continue
    end_dt = datetime.datetime.strptime(end_match.group(1).strip(), "%b %d %H:%M:%S %Y %Z")
    if best is None or end_dt > best[0]:
        best = (end_dt, fp)
if best is None:
    sys.exit(1)
print(best[1])
PY
        )
        echo "ℹ️  Multiple valid Developer ID certs found; using newest expiring identity: ${SIGNING_IDENTITY}"
    fi
fi
sign_with_retry() {
    local target="$1"
    local deep="${2:-}"
    for i in 1 2 3; do
        if [ "$deep" = "--deep" ]; then
            if codesign --force --deep --sign "${SIGNING_IDENTITY}" --options runtime --timestamp "${target}"; then
                return 0
            fi
        else
            if codesign --force --sign "${SIGNING_IDENTITY}" --options runtime --timestamp "${target}"; then
                return 0
            fi
        fi
        echo "⚠️ [Code Signing] Timestamp service glitch (attempt $i/3), retrying in 2s..."
        sleep 2
    done
    return 1
}

if [ -f "${MACOS_DIR}/sshpass" ]; then
    sign_with_retry "${MACOS_DIR}/sshpass"
fi
sign_with_retry "${MACOS_DIR}/ApexTerm"
sign_with_retry "${APP_DIR}"

# Verify signature
echo "🔍 Verifying code signature..."
codesign -vvv --deep --strict "${APP_DIR}"

# Notarize and staple the app before producing either distribution format.
NOTARY_PROFILE="${NOTARY_PROFILE:-AetherRoute-Notary}"
NOTARY_ZIP="${BUILD_DIR}/ApexTerm-notarization.zip"
ditto -c -k --keepParent "${APP_DIR}" "${NOTARY_ZIP}"
xcrun notarytool submit "${NOTARY_ZIP}" --keychain-profile "${NOTARY_PROFILE}" --no-s3-acceleration --wait --output-format json > "${BUILD_DIR}/notarization-app.json"
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["status"] == "Accepted", "Apple notarization rejected"' "${BUILD_DIR}/notarization-app.json"
xcrun stapler staple "${APP_DIR}"
xcrun stapler validate "${APP_DIR}"
spctl --assess --type execute --verbose=2 "${APP_DIR}"
# Old releases prefer tar archives and require ApexTerm.app inside them.
# Retain that internal path for upgrade compatibility; the DMG uses AetherTerm.app.
LEGACY_ARCHIVE_DIR=$(mktemp -d /tmp/aetherterm_update.XXXXXX)
cp -R "${APP_DIR}" "${LEGACY_ARCHIVE_DIR}/ApexTerm.app"
COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname wheel -czf "${DIST_ARCHIVE}" -C "${LEGACY_ARCHIVE_DIR}" "ApexTerm.app"
rm -rf "${LEGACY_ARCHIVE_DIR}"

# Create Distribution DMG
if command -v hdiutil >/dev/null 2>&1; then
    echo "💿 Creating Apple DMG disk image: ${DIST_DMG}..."
    TMP_DMG_DIR=$(mktemp -d /tmp/apexterm_dmg.XXXXXX)
    cp -R "${APP_DIR}" "${TMP_DMG_DIR}/"
    ln -s /Applications "${TMP_DMG_DIR}/Applications"
    hdiutil create -volname "AetherTerm" -fs HFS+ -srcfolder "${TMP_DMG_DIR}" -ov -format UDZO "${DIST_DMG}" -quiet
    rm -rf "${TMP_DMG_DIR}"
fi

codesign --force --sign "${SIGNING_IDENTITY}" --timestamp "${DIST_DMG}"
xcrun notarytool submit "${DIST_DMG}" --keychain-profile "${NOTARY_PROFILE}" --no-s3-acceleration --wait --output-format json > "${BUILD_DIR}/notarization-dmg.json"
python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["status"] == "Accepted", "DMG notarization rejected"' "${BUILD_DIR}/notarization-dmg.json"
xcrun stapler staple "${DIST_DMG}"
xcrun stapler validate "${DIST_DMG}"

# Generate Checksums
echo "🔐 Generating SHA256 distribution checksums..."
(cd "${BUILD_DIR}" && shasum -a 256 "$(basename "${DIST_DMG}")" "$(basename "${DIST_ARCHIVE}")") > "${SHA_FILE}"
cat "${SHA_FILE}"

if [ "${APEX_INSTALL_LOCAL:-0}" = "1" ] && [ "${APEX_SKIP_LOCAL_INSTALL:-0}" != "1" ] && [ -d "/Applications" ]; then
    echo "📲 Updating local /Applications/AetherTerm.app..."
    if [ -d "/Applications/AetherTerm.app" ]; then
        BACKUP_DIR="${BUILD_DIR}/installed-backup-$(date +%Y%m%d%H%M%S)"
        mkdir -p "${BACKUP_DIR}"
        mv "/Applications/AetherTerm.app" "${BACKUP_DIR}/ApexTerm.app"
        # The previous installed app is retained once for rollback, without keeping older generations.
        python3 scripts/prune_build_artifacts.py --installed-backups-only
    fi
    cp -R "${APP_DIR}" "/Applications/AetherTerm.app"
else
    echo "⏭️  Skipped local /Applications/AetherTerm.app install (set APEX_INSTALL_LOCAL=1 to install locally)."
fi

echo "✅ Build & Signed Packaging complete!"
echo "📍 Application: ${APP_DIR}"
echo "📍 Tarball:     ${DIST_ARCHIVE}"
if [ -f "${DIST_DMG}" ]; then
    echo "📍 Disk Image:  ${DIST_DMG}"
fi
echo "📍 Checksums:   ${SHA_FILE}"
echo ""
echo "🚀 [发布后闭环操作标准流程 (SOP Checklist)]:"
echo "1. git commit -m \"chore(release): 发布 v${VERSION} 正式版\""
echo "2. git tag -a \"v${VERSION}\" -m \"Release v${VERSION}\""
echo "3. git push origin master && git push origin \"v${VERSION}\""
echo "4. gh release create \"v${VERSION}\" \"${DIST_DMG}\" \"${DIST_ARCHIVE}\" \"${SHA_FILE}\" --title \"AetherTerm v${VERSION}\""
echo "5. python3 scripts/verify_online_update.py ${VERSION} (在线更新链路全量核验，每版必测)"
