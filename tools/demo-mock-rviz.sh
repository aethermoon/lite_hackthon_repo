#!/usr/bin/env bash
# =============================================================================
# demo-mock-rviz.sh —— 单终端看"左圆右方"（模拟硬件 + RViz）
# =============================================================================
# 为什么有这个脚本：
#   官方 README 用 3 个终端分别起 bringup / move_controller / 示例。
#   这里把它们串在**一个终端**里，按正确顺序等就绪，避免"起早了进 FAULT"。
#
# 用法（在你自己的桌面终端里跑，不要在无显示器的 ssh/后台跑）：
#     cd ~/lite-hackthon-1.0.0
#     ./tools/demo-mock-rviz.sh              # 默认 45 秒轨迹，带 RViz
#     ./tools/demo-mock-rviz.sh --no-rviz    # 不开 RViz，只跑数据
#     ./tools/demo-mock-rviz.sh --duration 90
#     ./tools/demo-mock-rviz.sh --no-run     # 只起栈+RViz，不跑轨迹（自己手动发）
#
# 跑完轨迹后栈**保持运行**，你可以在 RViz 里继续拖视角 / 看 TF。
# 按 Ctrl-C 结束并清理。
#
# 注意：这是模拟硬件（use_fake_hardware:=true），Ctrl-C 是安全的。
#       真机上绝不要直接 Ctrl-C，要用 ./tools/safe_stop.sh。
# =============================================================================
set -uo pipefail

WORKSPACE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DURATION=45
RVIZ=1
RUN=1

while (( $# )); do
  case "$1" in
    --duration) DURATION="${2:?--duration 需要秒数}"; shift ;;
    --no-rviz)  RVIZ=0 ;;
    --no-run)   RUN=0 ;;
    -h|--help)  sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "✗ 未知参数：$1（--help 看用法）" >&2; exit 2 ;;
  esac
  shift
done

# 必须在有显示器的终端里跑
if [[ "$RVIZ" -eq 1 && -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
  echo "✗ 没有 DISPLAY：RViz 打不开。用 --no-rviz，或在桌面终端里跑。" >&2
  exit 2
fi

cd "$WORKSPACE" || exit 1
# shellcheck disable=SC1091
source tools/env.sh >/dev/null 2>&1

echo "============================================================"
echo " 模拟硬件演示（左圆右方）"
echo "   工作区   : $WORKSPACE"
echo "   域号     : ${ROS_DOMAIN_ID:-未设置}"
echo "   RViz     : $([[ $RVIZ -eq 1 ]] && echo 开 || echo 关)"
echo "   轨迹时长 : ${DURATION} s"
echo "============================================================"

B=""
M=""
cleanup() {
  echo ""
  echo "== 正在收尾（模拟硬件，直接停即可）=="
  [[ -n "$M" ]] && kill -INT "$M" 2>/dev/null
  [[ -n "$B" ]] && kill -INT "$B" 2>/dev/null
  sleep 2
  pkill -INT -f "move_controller.launch.py" 2>/dev/null
  pkill -INT -f "lite_bringup.launch.py" 2>/dev/null
  pkill -INT -f "rviz2" 2>/dev/null
  echo "== 已停止 =="
  exit 0
}
trap cleanup INT TERM

echo ""
echo "[1/3] 启动底层（模拟硬件）…"
ros2 launch lite_bringup lite_bringup.launch.py \
  use_fake_hardware:=true start_rviz:=$([[ $RVIZ -eq 1 ]] && echo true || echo false) \
  mode:=arms_grippers controller:=modes control_mode:=mit \
  source_names:=lite_move_controller > /tmp/demo-bringup.log 2>&1 &
B=$!
echo "      pid=$B，日志 /tmp/demo-bringup.log"

echo "[2/3] 等待控制器与 /joint_states 就绪…"
if ./tools/wait_stack_ready.sh --timeout 90 --quiet; then
  echo "      ✓ 就绪"
else
  echo "      ✗ 未就绪，日志尾部：" >&2
  tail -20 /tmp/demo-bringup.log >&2
  cleanup
fi

ros2 launch lite_move_controller move_controller.launch.py \
  mode:=regular joint_mode:=arms_grippers task_target_format:=tf2 \
  > /tmp/demo-move.log 2>&1 &
M=$!
echo "      move pid=$M"

printf "      等 STANDBY "
for i in $(seq 1 40); do
  st=$(timeout 5 ros2 topic echo /lite_move_controller/status --once 2>/dev/null | head -c 400)
  if printf '%s' "$st" | grep -q "STANDBY"; then echo " ✓（${i} 次探测）"; break; fi
  printf "."
  if [[ $i -eq 40 ]]; then
    echo " ✗ 超时"
    tail -25 /tmp/demo-move.log >&2
  fi
done

if [[ "$RUN" -eq 1 ]]; then
  echo "[3/3] 跑轨迹（RViz 里看双臂画圆画方）…"
  ros2 run lite_move_controller run_circle_square.py \
    --enable-gripper --duration "$DURATION" --stats-file /tmp/lite-circle-square.csv
  echo "      统计文件：/tmp/lite-circle-square.csv"
else
  echo "[3/3] 跳过轨迹（--no-run）。可以自己发目标："
  echo "      ros2 run lite_move_controller run_circle_square.py --enable-gripper --duration 45"
fi

echo ""
echo "== 栈仍在运行。RViz 里可以继续看 TF / 关节角 =="
echo "   /tmp/demo-bringup.log   /tmp/demo-move.log"
echo "   按 Ctrl-C 结束并清理。"
wait
