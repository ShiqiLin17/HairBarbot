#!/bin/sh
# Start the Hall test GUI: serial bridge + page in the default browser (Safari works).
cd "$(dirname "$0")" || exit 1
if [ ! -x .venv/bin/python ]; then
  echo "First run: setting up .venv with pyserial..."
  python3 -m venv .venv && .venv/bin/pip install -q pyserial || exit 1
fi
(sleep 1.5; open "http://localhost:8000/") &
exec .venv/bin/python -u bridge.py "$@"
