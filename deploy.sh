#!/bin/bash
# 部署 Cat Q10 控制台到设备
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
  echo "缺少 asyncssh，请先执行："
  echo "  python3 -m venv .venv && .venv/bin/pip install -r tools/requirements.txt"
  exit 1
fi

exec "$PY" tools/deploy.py "$@"
