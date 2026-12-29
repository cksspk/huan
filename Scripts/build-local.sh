#!/bin/bash
# 编译本机使用的 Release 版，并确认沙箱权限仍在签名里。
# 不要再对产物单独 codesign：不带 --entitlements 重签会丢掉沙箱。
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-build}"
xcodebuild -quiet -project SpatialRelay.xcodeproj -scheme SpatialRelay -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$OUT" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  CLANG_ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO \
  DEPLOYMENT_POSTPROCESSING=YES STRIP_INSTALLED_PRODUCT=YES build
APP="$OUT/Build/Products/Release/SpatialRelay.app"
codesign --verify --strict "$APP"
codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -convert json -o - - | grep -q '"com.apple.security.app-sandbox":true' \
  || { echo "沙箱权限缺失" >&2; exit 1; }
echo "$APP"
