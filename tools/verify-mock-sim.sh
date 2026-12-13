#!/usr/bin/env bash
# 模拟硬件（mock_components）端到端验证
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
source tools/env.sh >/dev/null 2>&1
LOG=/tmp/mock-sim
mkdir -p "$LOG"
echo "===== 环境 ====="
echo "ROS_DOMAIN_ID=$ROS_DOMAIN_ID"

echo "===== 1) 起 bringup（模拟硬件）====="
ros2 launch lite_bringup lite_bringup.launch.py \
  use_fake_hardware:=true start_rviz:=false mode:=arms_grippers \
  controller:=modes control_mode:=mit source_names:=lite_move_controller \
  > "$LOG/bringup.log" 2>&1 &
B=$!
echo "bringup pid=$B"

./tools/wait_stack_ready.sh --timeout 90
echo "wait_stack_ready exit=$?"

echo "===== 2) 话题 / 控制器 ====="
ros2 topic list 2>/dev/null | grep -E "joint_states|csp_controller|tracking_controller|robot_description" | head
ros2 node list 2>/dev/null | head
ros2 service call /controller_manager/list_controllers controller_manager_msgs/srv/ListControllers "{}" 2>/dev/null \
  | grep -E "name=|state=" | paste - - | head -8

echo "===== 3) /joint_states 实测 ====="
timeout 8 ros2 topic echo /joint_states --once 2>/dev/null | sed -n '/name:/,/position:/p' | head -22

echo "===== 4) 起 move_controller ====="
ros2 launch lite_move_controller move_controller.launch.py \
  mode:=regular joint_mode:=arms_grippers task_target_format:=tf2 \
  > "$LOG/move.log" 2>&1 &
M=$!
echo "move pid=$M"

echo "===== 5) 等 STANDBY ====="
ok=0
for i in $(seq 1 40); do
  st=$(timeout 5 ros2 topic echo /lite_move_controller/status --once 2>/dev/null | head -c 400)
  if printf '%s' "$st" | grep -q "STANDBY"; then ok=1; echo "第 ${i} 次探测：STANDBY"; echo "$st" | head -6; break; fi
  case "$i" in 10|20|30) echo "第 ${i} 次探测仍未 STANDBY";; esac
done
[ "$ok" -eq 1 ] || { echo "✗ 未进入 STANDBY，move 日志尾部："; tail -25 "$LOG/move.log"; }

echo "===== 6) IK 预检（--check-only，不动臂）====="
timeout 120 ros2 run lite_move_controller run_circle_square.py --enable-gripper --check-only 2>&1 | tail -25
echo "check-only exit=$?"

echo "===== 7) 完整轨迹（45 秒）====="
if [ "$ok" -eq 1 ]; then
  timeout 180 ros2 run lite_move_controller run_circle_square.py --enable-gripper --duration 45 \
    --stats-file /tmp/lite-circle-square.csv 2>&1 | tail -30
  echo "run exit=$?"
  echo "--- 统计文件 ---"
  head -6 /tmp/lite-circle-square.csv 2>/dev/null || echo "（无统计文件）"
fi

echo "===== 8) 收尾 ====="
kill -INT $M 2>/dev/null
kill -INT $B 2>/dev/null
sleep 3
pgrep -f "move_controller_node|lite_bridge|ros2_control_node|robot_state_publisher" | head
echo "DONE"
