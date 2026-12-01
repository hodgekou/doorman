#!/usr/bin/env bash
# 给 dist/Doorman.dmg 做 Sparkle（Ed25519）签名，核对签名与 App 内置公钥匹配，
# 并合并保留仍适用于旧系统/旧架构且未撤回的历史条目，生成 dist/appcast.xml。
# 用法：scripts/build-app.sh && scripts/make-dmg.sh && scripts/make-appcast.sh
#
# 私钥来源：
#   SPARKLE_PRIVATE_KEY         环境变量（CI 用，来自仓库 secret），经标准输入传给 sign_update，不落盘、不打印
#   未设置时                    读取本机钥匙串里的 dev.doorman.Doorman
#
# 可选环境变量（CI 历史条目合并与测试使用）：
#   PREVIOUS_APPCAST            上一版已发布的 appcast.xml 路径
#   PUBLISHED_ASSET_URLS_FILE   当前仍在架（非草稿/非预发布）GitHub Release 资产 URL 清单（每行一条）
#   WITHDRAWN_VERSIONS          显式撤回的版本号/构建号（逗号分隔，例如 "0.3.0,42"）
#   HARDWARE_REQUIREMENTS       可选硬件要求（例如 "arm64"）
#   MAX_OS_VERSION              可选最高系统版本限制
#   MIN_UPDATE_VERSION          可选最低可直达升级的旧版 CFBundleVersion
#   PLIST_PATH / IMAGE_PATH / OUTPUT_PATH / SIGN_UPDATE_TOOL / DOWNLOAD_URL_BASE
set -euo pipefail
cd "$(dirname "$0")/.."

plist="${PLIST_PATH:-dist/Doorman.app/Contents/Info.plist}"
image="${IMAGE_PATH:-dist/Doorman.dmg}"
output="${OUTPUT_PATH:-dist/appcast.xml}"
tool="${SIGN_UPDATE_TOOL:-.build/artifacts/sparkle/Sparkle/bin/sign_update}"
download_base="${DOWNLOAD_URL_BASE:-https://github.com/hodgekou/doorman/releases/download}"

[ -f "$plist" ] || { echo "找不到 ${plist}，请先运行 scripts/build-app.sh" >&2; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
min_os=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$plist" 2>/dev/null || echo "13.0")
# 这几个值会原样写进 XML 和下载地址，只接受数字版本号
if ! [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$build" =~ ^[0-9]+$ && "$min_os" =~ ^[0-9]+(\.[0-9]+){1,2}$ ]]; then
  echo "版本号格式不对：CFBundleShortVersionString=$version CFBundleVersion=$build LSMinimumSystemVersion=$min_os" >&2
  exit 1
fi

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
# 校验与合并只需要公钥和元数据，不把私钥带进这些子进程
env -u SPARKLE_PRIVATE_KEY swift scripts/verify-update.swift "$image" "$public_key" "$signature"

merge_args=(
  --version "$build"
  --short-version "$version"
  --min-os "$min_os"
  --url "${download_base}/v${version}/Doorman.dmg"
  --length "$(stat -f %z "$image")"
  --ed-signature "$signature"
  --output "$output"
)
if [[ -n "${HARDWARE_REQUIREMENTS:-}" ]]; then
  merge_args+=(--hardware "$HARDWARE_REQUIREMENTS")
fi
if [[ -n "${MAX_OS_VERSION:-}" ]]; then
  merge_args+=(--max-os "$MAX_OS_VERSION")
fi
if [[ -n "${MIN_UPDATE_VERSION:-}" ]]; then
  merge_args+=(--min-update-version "$MIN_UPDATE_VERSION")
fi
if [[ -n "${PREVIOUS_APPCAST:-}" ]]; then
  merge_args+=(--previous-appcast "$PREVIOUS_APPCAST")
fi
if [[ -n "${PUBLISHED_ASSET_URLS_FILE:-}" ]]; then
  merge_args+=(--published-urls-file "$PUBLISHED_ASSET_URLS_FILE")
fi
if [[ -n "${WITHDRAWN_VERSIONS:-}" ]]; then
  merge_args+=(--withdrawn-versions "$WITHDRAWN_VERSIONS")
fi

env -u SPARKLE_PRIVATE_KEY swift scripts/merge-appcast.swift "${merge_args[@]}"

# 变量名后面紧跟中文标点时必须加花括号：C locale 下 bash 会把后面的字节当成变量名的一部分
echo "已生成：${output}（${version}，build ${build}，最低系统 ${min_os}）"
