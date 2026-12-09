#!/bin/bash
# 回滚 Cat Q10 控制台（只删除新增文件，不影响原有 Flutter 首页与 LuCI）
set -e
cd "$(dirname "$0")"

PY=""
for c in "./.venv/bin/python" "python3"; do
  if "$c" -c 'import asyncssh' >/dev/null 2>&1; then
    PY="$c"
    break
  fi
done

if [ -z "$PY" ]; then
  echo "缺少 asyncssh，请先执行：python3 -m pip install asyncssh"
  exit 1
fi

exec "$PY" tools/deploy.py --rollback "$@"
