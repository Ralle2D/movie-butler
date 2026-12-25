#!/bin/zsh
# Baut "Movie Butler.app" aus main.swift und installiert sie in /Applications
# Nur bauen, nicht installieren: NUR_BAUEN=1 ./build.sh
set -e
cd "$(dirname "$0")"
APP="Movie Butler.app"
VERSION=$(grep -m1 'let appVersion' main.swift | sed -E 's/.*"(.*)".*/\1/')
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/de.lproj" "$APP/Contents/Resources/en.lproj"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# Eingebautes FFmpeg (gebaut mit FFmpeg/ffmpeg-bauen.sh) samt Lizenztexten
for T in ffmpeg ffprobe; do [ -x "FFmpeg/bin/$T" ] || { echo "error: FFmpeg/bin/$T fehlt"; exit 1; }; done
mkdir -p "$APP/Contents/Resources/bin" "$APP/Contents/Resources/Lizenzen"
cp FFmpeg/bin/ffmpeg FFmpeg/bin/ffprobe "$APP/Contents/Resources/bin/"
cp FFmpeg/Lizenzen/*.txt "$APP/Contents/Resources/Lizenzen/"
codesign --force --sign - "$APP/Contents/Resources/bin/ffmpeg" "$APP/Contents/Resources/bin/ffprobe"
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 main.swift -o "$APP/Contents/MacOS/Movie Butler"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.moviebutler</string>
  <key>CFBundleName</key><string>Movie Butler</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>de</string></array>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>local.moviebutler.settings</string>
    <key>UTTypeDescription</key><string>Movie Butler Settings</string>
    <key>UTTypeConformsTo</key><array><string>public.json</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>moviebutler</string></array></dict>
  </dict></array>
  <key>CFBundleDisplayName</key><string>Movie Butler</string>
  <key>CFBundleExecutable</key><string>Movie Butler</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Movie Butler Settings</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>CFBundleTypeIconFile</key><string>AppIcon</string>
      <key>LSHandlerRank</key><string>Owner</string>
      <key>LSItemContentTypes</key><array><string>local.moviebutler.settings</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Video</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.movie</string>
        <string>public.audiovisual-content</string>
        <string>org.matroska.mkv</string>
        <string>public.mpeg-2-transport-stream</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
EOF
# Namen der Dateitypen im Finder je Sprache; die App-Texte stehen als tr("deutsch", "englisch") in main.swift
echo '"Movie Butler Settings" = "Movie Butler Einstellungen";' > "$APP/Contents/Resources/de.lproj/InfoPlist.strings"
echo '"Movie Butler Settings" = "Movie Butler Settings";' > "$APP/Contents/Resources/en.lproj/InfoPlist.strings"
codesign --force --sign - "$APP"
echo "Fertig: $(pwd)/$APP (Version $VERSION)"
if [ -z "$NUR_BAUEN" ] && [ -w /Applications ]; then
  pkill -x "Movie Butler" 2>/dev/null || true
  rm -rf "/Applications/Movie Butler.app"
  ditto "$APP" "/Applications/Movie Butler.app"
  echo "Installiert: /Applications/Movie Butler.app"
fi
