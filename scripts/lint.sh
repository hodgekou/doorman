#!/usr/bin/env bash
# 静态检查，CI 和 pre-commit 都跑这一个脚本：
#   1. Swift 格式与 lint      swift format lint --strict（配置见 .swift-format）
#   2. Shell 脚本             shellcheck
#   3. GitHub Actions 工作流  actionlint
#   4. plist / entitlements   plutil -lint
#   5. 翻译表                 scripts/check-l10n.sh
#
# 本机没装 shellcheck、actionlint 时只提示并跳过（brew install shellcheck actionlint）；
# CI 环境（CI=true）下缺工具直接失败，保证检查不会被悄悄跳过。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

failed=0
step() { printf '\033[1m==>\033[0m %s\n' "$*"; }
fail() { printf '\033[31m失败：\033[0m%s\n' "$*" >&2; failed=1; }

# 可选工具：本机缺失时跳过，CI 下缺失算失败
have() {
  if command -v "$1" >/dev/null 2>&1; then
    return 0
  fi
  if [ "${CI:-}" = "true" ]; then
    fail "CI 环境缺少 $1"
  else
    echo "    跳过：没有安装 $1（brew install $1）"
  fi
  return 1
}

# swift format 随工具链发布，不同 Swift 版本的排版结果可能有细微差别。
# SWIFT_FORMAT_MODE=warn 时只打印、不算失败（CI 的工具链比本机旧时用）。
step "Swift 格式（swift format lint，$(swift format --version 2>/dev/null || echo '版本未知')）"
if ! swift format lint --strict --recursive --parallel Package.swift Sources Tests scripts; then
  if [ "${SWIFT_FORMAT_MODE:-strict}" = "warn" ]; then
    echo "    提示：Swift 格式与当前工具链的 swift format 不一致（SWIFT_FORMAT_MODE=warn，不算失败）"
  else
    fail "Swift 格式不符，运行 scripts/format.sh 修复"
  fi
fi

step "Shell 脚本（shellcheck）"
if have shellcheck; then
  shellcheck install.sh scripts/*.sh || fail "shellcheck"
fi

# "$var，" 这种写法在 C locale 的 bash（CI 就是）下会把中文标点的字节并进变量名，报 unbound variable。
# 这类问题 shellcheck 查不出来，这里单独扫一遍：变量名后面紧跟非 ASCII 字符时必须写成 "${var}"。
step "Shell 变量后紧跟非 ASCII 字符"
if LC_ALL=C grep -n -E '\$[A-Za-z_][A-Za-z_0-9]*[^ -~[:space:]]' install.sh scripts/*.sh | grep -v -E '^[^:]+:[0-9]+:[[:space:]]*#'; then
  fail "上面这些变量要加花括号：\${var}"
fi

step "GitHub Actions 工作流（actionlint）"
if have actionlint; then
  actionlint || fail "actionlint"
fi

step "plist / entitlements（plutil）"
plutil -lint Support/Info.plist Support/Doorman.entitlements Support/Localization/*.lproj/InfoPlist.strings \
  || fail "plutil"

step "翻译表（check-l10n）"
scripts/check-l10n.sh || fail "翻译表"

if [ "$failed" -ne 0 ]; then
  echo "静态检查未通过。" >&2
  exit 1
fi
echo "静态检查全部通过。"
