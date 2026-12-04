#!/bin/zsh
# Compila y empaqueta "Nimbo.app" en ./build.
# Uso: ./scripts/build-app.sh            -> solo compila
#      ./scripts/build-app.sh --install  -> además lo copia a ~/Applications y lo abre
set -euo pipefail

cd "$(dirname "$0")/.."
APP_NAME="Nimbo"
BUNDLE_ID="io.github.jupazave.nimbo"
APP_DIR="build/${APP_NAME}.app"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Nimbo"

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN" "$APP_DIR/Contents/MacOS/Nimbo"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key><string>Nimbo</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Firma ad-hoc: suficiente para notificaciones e inicio automático en tu propia Mac.
codesign --force --deep --sign - "$APP_DIR"
echo "Listo: $APP_DIR"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p "$HOME/Applications"
    pkill -x Nimbo 2>/dev/null || true
    rm -rf "$HOME/Applications/${APP_NAME}.app"
    cp -R "$APP_DIR" "$HOME/Applications/"
    open "$HOME/Applications/${APP_NAME}.app"
    echo "Instalado en ~/Applications/${APP_NAME}.app"
fi
