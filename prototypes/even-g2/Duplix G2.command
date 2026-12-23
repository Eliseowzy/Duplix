#!/bin/zsh
set -eu
cd "${0:A:h}"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if [[ ! -x node_modules/.bin/evenhub-simulator ]]; then
  echo '请先在原型目录执行 npm ci 安装官方模拟器。'
  exit 1
fi
exec node launch.mjs
