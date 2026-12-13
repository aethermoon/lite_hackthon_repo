#!/usr/bin/env bash
# =============================================================================
# ros2-verify.sh —— 只读体检：ROS 2 Jazzy 与本工作区是否真的可用
# =============================================================================
# 不需要 root，不修改任何文件。任何阶段跑完都可以用它确认状态。
#
# 用法：
#   ./tools/ros2-verify.sh              # 全量检查
#   ./tools/ros2-verify.sh --quiet      # 只打印失败项
#
# 退出码：0 = 核心检查全过；1 = 有核心检查未通过
# =============================================================================
set -uo pipefail

WORKSPACE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
QUIET=0
[[ "${1:-}" == "--quiet" ]] && QUIET=1

PY=/usr/bin/python3
ROS_SETUP=/opt/ros/jazzy/setup.bash
FAIL=0
WARN=0
ok()   { (( QUIET )) || printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$*"; FAIL=$((FAIL+1)); }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; WARN=$((WARN+1)); }
head_() { (( QUIET )) || printf '\n\033[1m%s\033[0m\n' "$*"; }

head_ "环境基线"
case "$("$PY" -V 2>&1)" in
  "Python 3.12"*) ok "系统 Python $("$PY" -V 2>&1 | cut -d' ' -f2)" ;;
  *) bad "系统 Python 必须是 3.12，当前 $("$PY" -V 2>&1 | cut -d' ' -f2)" ;;
esac
case "$(uname -m)" in
  x86_64) ok "架构 x86_64" ;;
  *) bad "架构 $(uname -m)，本包只支持 x86_64" ;;
esac

head_ "ROS 2 Jazzy"
if [[ -f $ROS_SETUP ]]; then
  ok "已安装 $ROS_SETUP"
  set +u
  # shellcheck disable=SC1090
  source "$ROS_SETUP" >/dev/null 2>&1
  set -u
  if command -v ros2 >/dev/null 2>&1; then
    ok "ros2 CLI 可用（ROS_DISTRO=${ROS_DISTRO:-?}）"
    declare -a need=(lite_motor_controller lite_move_controller lite_moveit2 lite_mcp_server lite_vision_ros2)
    missing=()
    have=$(ros2 pkg list 2>/dev/null || true)
    for p in "${need[@]}"; do
      grep -qx "$p" <<<"$have" || missing+=("$p")
    done
    if (( ${#missing[@]} == 0 )); then
      ok "5 个 lite_* 包全部可见"
    else
      bad "缺少 ${#missing[@]} 个包：${missing[*]}（先 ./tools/build.sh）"
    fi
    for p in controller_manager moveit_ros_move_group realsense2_camera; do
      grep -qx "$p" <<<"$have" && ok "外部依赖 $p" || warn "外部依赖 $p 未见（可能影响对应功能）"
    done
  else
    bad "source 后仍找不到 ros2 命令"
  fi
else
  bad "未安装 ROS 2 Jazzy（$ROS_SETUP 不存在）"
  (( QUIET )) || printf '      → 执行: ./tools/ros2-bootstrap.sh\n'
fi

head_ "工作区构建"
if [[ -f $WORKSPACE/lite_ws/install/setup.bash ]]; then
  ok "colcon 产物存在（lite_ws/install）"
  lib=$(find "$WORKSPACE/lite_ws/install" -name 'liblite_controller.so' 2>/dev/null | head -1)
  if [[ -n $lib ]]; then
    if ldd "$lib" 2>/dev/null | grep -q 'libpinocchio.*not found'; then
      bad "liblite_controller.so 缺 pinocchio 库 → ./tools/setup_pinocchio_compat.sh"
    else
      ok "预编译库的动态链接完整"
    fi
  else
    warn "未找到 liblite_controller.so"
  fi
else
  bad "未编译（lite_ws/install 不存在）"
fi

head_ "本机组态"
if [[ -f $WORKSPACE/tools/domain.env ]]; then
  ok "DDS 域号：$(grep -o 'ROS_DOMAIN_ID=[0-9]*' "$WORKSPACE/tools/domain.env" | cut -d= -f2)"
else
  warn "未选 DDS 域号 → ./tools/select_domain.sh <组号>"
fi
if ip -br link show type can 2>/dev/null | grep -q 'can[0-9]'; then
  ok "CAN 接口：$(ip -br link show type can | awk '{print $1}' | paste -sd, -)"
else
  warn "没有 canX 接口（未插 USB-CAN 时正常，真机才需要）"
fi

printf '\n'
if (( FAIL == 0 )); then
  printf '\033[32m核心检查全部通过\033[0m'
  (( WARN )) && printf "（%d 项提醒）" "$WARN"
  printf '\n'
  exit 0
else
  printf '\033[31m%d 项核心检查未通过\033[0m' "$FAIL"
  (( WARN )) && printf "（%d 项提醒）" "$WARN"
  printf '\n'
  exit 1
fi
