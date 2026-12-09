#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
export PYTHONUTF8=1

pick_python() {
  local candidate version major minor
  for candidate in python3.13 python3.12 python3.11 python3.10 python3; do
    command -v "$candidate" >/dev/null 2>&1 || continue
    version="$("$candidate" -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
    major="${version%%.*}"
    minor="${version#*.}"
    if [[ "$major" -gt 3 || ( "$major" -eq 3 && "$minor" -ge 10 ) ]]; then
      echo "$candidate"
      return 0
    fi
  done
  return 1
}

if ! PYTHON_BIN="$(pick_python)"; then
  echo "云册需要 Python 3.10 或更新版本。当前的 python3 太旧，pip 装不上 FastAPI。" >&2
  echo "Debian / Ubuntu 可先执行：" >&2
  echo "  apt update && apt install -y python3.11 python3.11-venv" >&2
  echo "装好后再执行 ./run.sh" >&2
  exit 1
fi

venv_ok() {
  [[ -x .venv/bin/python ]] && .venv/bin/python -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)'
}

if [[ -d .venv ]] && ! venv_ok; then
  rm -rf .venv
fi
if [[ ! -d .venv ]]; then
  "$PYTHON_BIN" -m venv .venv
fi

# shellcheck disable=SC1091
source .venv/bin/activate
python -m pip install -U pip
python -m pip install -r requirements.txt
exec python app.py
