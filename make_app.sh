#!/bin/bash
# สร้าง Aloud.app bundle ที่ถูกต้อง (มี Info.plist + NSMicrophoneUsageDescription)
set -e
cd "$(dirname "$0")"

APP_NAME="Aloud"               # SPM executable name (must match Package.swift target)
APP_BUNDLE="Aloud.app"         # name shown in /Applications
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

echo "🔨 Building release..."
swift build -c release

echo "📦 Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp ".build/release/$APP_NAME" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# App icon
if [ -f "assets/Aloud.icns" ]; then
    cp "assets/Aloud.icns" "$APP_BUNDLE/Contents/Resources/Aloud.icns"
    echo "🎨 เพิ่ม app icon"
fi

# Logo (for the About window)
if [ -f "assets/logo.png" ]; then
    cp "assets/logo.png" "$APP_BUNDLE/Contents/Resources/logo.png"
fi

# Code signing:
# - ถ้ามี "Developer ID Application" → sign ด้วย cert นี้ (identity คงที่ สิทธิ์ TCC อยู่ข้าม rebuild)
# - ไม่งั้น fallback ad-hoc (สิทธิ์จะหายทุกครั้งที่ rebuild)
DEV_ID=$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep "Developer ID Application" | head -1 | sed -n 's/.*"\(.*\)".*/\1/p')

# ไม่มี Developer ID → ใช้ "Apple Development" แทน แจกจ่ายไม่ได้/notarize ไม่ได้
# แต่ identity คงที่ ⇒ สิทธิ์ TCC (ไมค์ + Accessibility) ไม่หลุดทุกครั้งที่ rebuild
# ซึ่งลายเซ็น ad-hoc ทำให้หลุดทุกรอบ
if [ -z "$DEV_ID" ]; then
    DEV_ID=$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null | grep "Apple Development" | head -1 | sed -n 's/.*"\(.*\)".*/\1/p')
    [ -n "$DEV_ID" ] && echo "ℹ️  ไม่มี Developer ID — ใช้ Apple Development แทน (ใช้เองบนเครื่องนี้ได้ แจกไม่ได้)"
fi

if [ -n "$DEV_ID" ]; then
    # Sign nested Sparkle.framework ก่อน (ลำดับสำคัญ — nested ต้อง sign ก่อน bundle)
    # --deep เพราะ framework มี nested executables (Autoupdate, Updater.app, XPC services)
    # ที่ต้อง sign + hardened runtime + secure timestamp ทุกตัว ไม่งั้น notarization reject
    echo "✍️  Code signing ด้วย Developer ID: $DEV_ID"
    # Secure timestamp is for notarization only. With Apple Development it bought nothing,
    # and once Apple's timestamp server took 418 s to answer, which failed the whole build.
    TS="--timestamp"
    case "$DEV_ID" in "Apple Development"*) TS="--timestamp=none" ;; esac
    codesign --force --options runtime $TS \
        --entitlements Aloud.entitlements \
        --sign "$DEV_ID" "$APP_BUNDLE"
else
    echo "✍️  Code signing (ad-hoc) — แนะนำให้ติดตั้ง Developer ID cert เพื่อสิทธิ์คงที่"
    codesign --force --deep --sign - "$APP_BUNDLE"
fi

echo "✅ Build เสร็จ: $APP_BUNDLE"

# ติดตั้งทับตัวใน /Applications เสมอ ไม่งั้นจะมีสองตัวคนละเวอร์ชันแล้วงงว่ารันตัวไหนอยู่
DEST="/Applications/$APP_BUNDLE"
osascript -e 'quit app "Aloud"' 2>/dev/null || true
sleep 1
rm -rf "$DEST"
ditto "$APP_BUNDLE" "$DEST"          # ditto รักษาลายเซ็น cp -R ทำพัง
echo "📲 ติดตั้งแล้ว: $DEST (v$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist))"

# The quit above is what lets us replace the bundle; without this the app just stays gone
# after every build, which reads as "the rebuild broke it".
AGENT="com.torboshi.aloud"
if launchctl print "gui/$(id -u)/$AGENT" >/dev/null 2>&1; then
    launchctl kickstart -k "gui/$(id -u)/$AGENT" && echo "🔄 เปิดแอปคืนผ่าน login item"
else
    open "$DEST" && echo "🔄 เปิดแอปคืนแล้ว"
fi
