#!/usr/bin/env bash
# 构建并打包 CodingBalance.app（菜单栏应用）
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="CodingBalance"

# 版本号：取最近 git tag（v1.4.1 -> 1.4.1），无 tag 时回退 1.0；构建号用提交数
APP_VERSION="$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//' || true)"
[ -n "$APP_VERSION" ] || APP_VERSION="1.0"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
echo "==> 版本 $APP_VERSION ($BUILD_NUMBER)"

# 生图工作台的前端（React + Semi UI）：源码在 web-src，构建产物写进 Resources/web，随应用打包。
# 装了 npm 就重新构建；没装就沿用 Resources/web 里已有的那一份
if command -v npm >/dev/null 2>&1; then
    echo "==> npm run build（工作台前端）"
    (
        cd web-src
        [ -d node_modules ] || npm ci --no-audit --no-fund
        npm run build
    )
else
    echo "==> 没有找到 npm：沿用 Resources/web 里已有的工作台"
fi

echo "==> swift build -c release"
swift build -c release

BIN="$(swift build -c release --show-bin-path)/$APP_NAME"
APP="$APP_NAME.app"

echo "==> 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"
cp "AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# 生图工作台的静态页（由网关端口提供）
cp -R "Resources/web" "$APP/Contents/Resources/web"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>CodingBalance</string>
    <key>CFBundleIdentifier</key>
    <string>com.codingbalance.menu</string>
    <key>CFBundleName</key>
    <string>CodingBalance</string>
    <key>CFBundleDisplayName</key>
    <string>Coding Balance</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>__APP_VERSION__</string>
    <key>CFBundleVersion</key>
    <string>__BUILD_NUMBER__</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

# 注入版本号（模板占位符替换）
sed -i '' -e "s/__APP_VERSION__/$APP_VERSION/" -e "s/__BUILD_NUMBER__/$BUILD_NUMBER/" "$APP/Contents/Info.plist"

printf 'APPL????' > "$APP/Contents/PkgInfo"

# 签名。优先用 Apple Development 身份：授权（DR）稳定为「团队 + Bundle ID」，钥匙串条目按 DR 信任应用，
# 以后重新构建、替换 app 都不再弹钥匙串授权框。没有身份时退回 ad-hoc——那样每次重新构建后
# 新签名第一次读钥匙串都要用户在弹框里点一次「始终允许」。
# 注意 set -euo pipefail：身份探测在 CI（无签名身份）里 grep/awk 不命中会以非零退出，必须兜住，
# 否则脚本在这里静默死掉（首次发布 v2.1.0 时就栽在这一行）
SIGN_IDENTITY="$( { security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development" | awk '{print $2; exit}'; } || true)"
if [ -n "$SIGN_IDENTITY" ]; then
    echo "==> codesign (Apple Development: $SIGN_IDENTITY)"
    codesign --force --sign "$SIGN_IDENTITY" "$APP" >/dev/null 2>&1
else
    echo "==> codesign (ad-hoc：未找到 Apple Development 身份，重新构建后第一次读钥匙串会弹一次授权)"
    codesign --force --sign - "$APP" >/dev/null 2>&1
fi

echo "已生成：$(pwd)/$APP"
echo "启动：open $(pwd)/$APP"
