#!/usr/bin/env bash
set -eo pipefail
cd "$(dirname "$0")"
if [[ -z "${ROS_DISTRO:-}" && -f /opt/ros/jazzy/setup.bash ]]; then
  source /opt/ros/jazzy/setup.bash
fi
[[ -x .venv/bin/python ]] || python3 -m venv .venv
if ! cmp -s requirements.txt .venv/installed.txt || ! .venv/bin/python -c 'import cv2,streamlit,requests,PIL' 2>/dev/null; then
  .venv/bin/python -m pip install -r requirements.txt
  cp requirements.txt .venv/installed.txt
fi
exec .venv/bin/python -m streamlit run app.py --server.address 127.0.0.1 --server.port "${PORT:-8501}" --server.headless true --browser.gatherUsageStats false
