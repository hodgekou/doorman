#!/usr/bin/env bash
# 给 dist/Doorman.dmg 做 Sparkle（Ed25519）签名，核对签名与 App 内置公钥匹配，然后生成 dist/appcast.xml。
# 用法：scripts/build-app.sh && scripts/make-dmg.sh && scripts/make-appcast.sh
#
# 私钥来源：
#   SPARKLE_PRIVATE_KEY   环境变量（CI 用，来自仓库 secret），经标准输入传给 sign_update，不落盘、不打印
#   未设置时              读取本机钥匙串里的 dev.doorman.Doorman
set -euo pipefail
cd "$(dirname "$0")/.."
plist=dist/Doorman.app/Contents/Info.plist
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
# 这两个值会原样写进 XML 和下载地址，只接受数字版本号
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[0-9]+$ ]]; then
  echo "版本号格式不对：CFBundleShortVersionString=$version CFBundleVersion=$build" >&2
  exit 1
fi
tool=.build/artifacts/sparkle/Sparkle/bin/sign_update
image=dist/Doorman.dmg
[ -x "$tool" ] || { echo "找不到 ${tool}，请先运行 scripts/build-app.sh" >&2; exit 1; }
[ -f "$image" ] || { echo "找不到 ${image}，请先运行 scripts/make-dmg.sh" >&2; exit 1; }
if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
  signature=$(printf '%s\n' "$SPARKLE_PRIVATE_KEY" | "$tool" --ed-key-file - -p "$image")
elif [ "${CI:-}" = "true" ]; then
  # CI 上没有钥匙串可用，缺 secret 时直接失败，不要卡在钥匙串授权上
  echo "CI 环境缺少 SPARKLE_PRIVATE_KEY" >&2
  exit 1
else
  signature=$("$tool" --account dev.doorman.Doorman -p "$image")
fi
public_key=$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$plist")
# 校验只需要公钥，不把私钥带进这个子进程
env -u SPARKLE_PRIVATE_KEY swift scripts/verify-update.swift "$image" "$public_key" "$signature"
cat > dist/appcast.xml <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Doorman</title>
    <item>
      <title>Doorman $version</title>
      <sparkle:version>$build</sparkle:version>
      <sparkle:shortVersionString>$version</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>13.0</sparkle:minimumSystemVersion>
      <enclosure url="https://github.com/hodgekou/doorman/releases/download/v$version/Doorman.dmg" length="$(stat -f %z "$image")" sparkle:edSignature="$signature" type="application/octet-stream"/>
    </item>
  </channel>
</rss>
XML
# 变量名后面紧跟中文标点时必须加花括号：C locale 下 bash 会把后面的字节当成变量名的一部分
echo "已生成：dist/appcast.xml（${version}，build ${build}）"
