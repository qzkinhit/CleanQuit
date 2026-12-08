#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

INSTALL_FLAG=false
ZIP_PATH=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --install)
            INSTALL_FLAG=true
            shift
            ;;
        --zip)
            ZIP_PATH="${2:-}"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

echo "Building CleanQuit (release)..."
nice -n 15 swift build -c release -j 2

BIN_PATH="$(swift build -c release --show-bin-path)/CleanQuit"
BUILD_STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cleanquit-stage.XXXXXX")"
APP_DIR="$BUILD_STAGE_DIR/CleanQuit.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

ORIG_KEYCHAINS=()
while IFS= read -r line; do
    cleaned="$(echo "$line" | sed -e 's/^[[:space:]]*"//' -e 's/"[[:space:]]*$//')"
    if [[ -n "$cleaned" ]]; then
        ORIG_KEYCHAINS+=("$cleaned")
    fi
done < <(security list-keychains -d user)

cleanup_stage() {
    if [[ ${#ORIG_KEYCHAINS[@]} -gt 0 ]]; then
        security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" >/dev/null 2>&1 || true
    fi
    rm -rf "$BUILD_STAGE_DIR"
}
trap cleanup_stage EXIT

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/CleanQuit"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

# Sign with a persistent local certificate so macOS TCC permissions (Screen Recording / Mic / Finder)
# bind to `identifier "io.github.cleanquit.app" and certificate leaf = H"..."` instead of fragile per-build ad-hoc CDHashes.
SIGN_DIR="$HOME/Library/Application Support/CleanQuit/signing"
SIGN_KC="$SIGN_DIR/cleanquit-signing.keychain-db"
SIGN_PASS_FILE="$SIGN_DIR/.kcpass"
CERT_NAME="CleanQuit Local Developer"
SIGNED_WITH_CERT=false

if command -v codesign >/dev/null 2>&1 && [[ -x /usr/bin/openssl ]] && command -v security >/dev/null 2>&1; then
    mkdir -p "$SIGN_DIR"
    chmod 700 "$SIGN_DIR"

    if [[ ! -f "$SIGN_PASS_FILE" ]]; then
        /usr/bin/openssl rand -hex 16 > "$SIGN_PASS_FILE"
        chmod 600 "$SIGN_PASS_FILE"
    fi
    KC_PASS="$(cat "$SIGN_PASS_FILE")"

    if [[ ! -f "$SIGN_KC" ]]; then
        echo "Creating persistent local code-signing identity ($CERT_NAME)..."
        OPENSSL_CFG="$BUILD_STAGE_DIR/openssl.cnf"
        cat > "$OPENSSL_CFG" <<'EOF'
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=CleanQuit Local Developer
O=CleanQuit Local Build
[ext]
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
EOF
        /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
            -keyout "$BUILD_STAGE_DIR/key.pem" \
            -out "$BUILD_STAGE_DIR/cert.pem" \
            -days 3650 \
            -config "$OPENSSL_CFG" >/dev/null 2>&1
        /usr/bin/openssl pkcs12 -export \
            -out "$BUILD_STAGE_DIR/cert.p12" \
            -inkey "$BUILD_STAGE_DIR/key.pem" \
            -in "$BUILD_STAGE_DIR/cert.pem" \
            -passout "pass:${KC_PASS}" >/dev/null 2>&1

        security create-keychain -p "$KC_PASS" "$SIGN_KC"
        security set-keychain-settings "$SIGN_KC"
        security unlock-keychain -p "$KC_PASS" "$SIGN_KC"
        security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" "$SIGN_KC"
        security import "$BUILD_STAGE_DIR/cert.p12" -k "$SIGN_KC" -P "$KC_PASS" -T /usr/bin/codesign >/dev/null
        security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KC_PASS" "$SIGN_KC" >/dev/null
    else
        security unlock-keychain -p "$KC_PASS" "$SIGN_KC"
        security list-keychains -d user -s "${ORIG_KEYCHAINS[@]}" "$SIGN_KC"
    fi

    if codesign --force --deep --keychain "$SIGN_KC" --identifier io.github.cleanquit.app -s "$CERT_NAME" "$APP_DIR"; then
        SIGNED_WITH_CERT=true
    fi
fi

if [[ "$SIGNED_WITH_CERT" == "false" ]] && command -v codesign >/dev/null 2>&1; then
    echo "Fallback: applying ad-hoc signature..."
    codesign --force --deep --identifier io.github.cleanquit.app --sign - "$APP_DIR"
fi

codesign --verify --deep --strict "$APP_DIR"

if [[ -n "$ZIP_PATH" ]]; then
    mkdir -p "$(dirname "$ZIP_PATH")"
    rm -f "$ZIP_PATH"
    ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"
    echo "Packaged release archive: $ZIP_PATH"
fi

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# Always remove any legacy duplicate bundle under dist/CleanQuit.app so LaunchServices & TCC never see two copies.
if [[ -d "$ROOT_DIR/dist/CleanQuit.app" ]]; then
    if [[ -x "$LSREGISTER" ]]; then
        "$LSREGISTER" -u "$ROOT_DIR/dist/CleanQuit.app" >/dev/null 2>&1 || true
    fi
    rm -rf "$ROOT_DIR/dist/CleanQuit.app"
fi

if [[ "$INSTALL_FLAG" == "true" ]]; then
    INSTALL_DIR="/Applications/CleanQuit.app"
    rm -rf "$INSTALL_DIR"
    cp -R "$APP_DIR" "$INSTALL_DIR"
    if [[ -x "$LSREGISTER" ]]; then
        "$LSREGISTER" -f "$INSTALL_DIR" >/dev/null 2>&1 || true
    fi
    echo "Installed to: $INSTALL_DIR"
    echo "Designated requirement: $(codesign -dr - "$INSTALL_DIR" 2>&1 | sed -n 's/^designated => //p')"
else
    mkdir -p "$ROOT_DIR/dist"
    rm -rf "$ROOT_DIR/dist/CleanQuit.app"
    cp -R "$APP_DIR" "$ROOT_DIR/dist/CleanQuit.app"
    echo "Done! App bundle created at: $ROOT_DIR/dist/CleanQuit.app"
fi
