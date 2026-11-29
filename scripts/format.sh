#!/usr/bin/env bash
# 按 .swift-format 就地格式化所有 Swift 源码（工具随 Swift 6 工具链自带，不需要另外安装）。
# 提交前运行；CI 用 scripts/lint.sh 检查，格式不符会失败。
set -euo pipefail
cd "$(dirname "$0")/.."
exec swift format format --in-place --recursive --parallel Package.swift Sources Tests scripts
