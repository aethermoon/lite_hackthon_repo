#!/usr/bin/env bash
# =============================================================================
# hw-bringup.sh —— 阶段 3 一键上机流程（带安全闸门，失败即停）
# =============================================================================
# 顺序（每一步不过就停，绝不在"半起状态"下继续）：
#   ① 预检（调 hw-preflight.sh，含电机扫描）        —— 失败直接退出，不碰电机
#   ② 起真机底层 lite_bringup                      —— 默认只激活 zero_torque（零力）
#   ③ 等控制器与 /joint_states 就绪                 —— 不满足就不起 Move
#   ④ 零力姿态核对（人工闸门）                      —— 核对标定是否属于这台机器
#   ⑤ 起 Move，等 STANDBY
#   ⑥ 低速短跑（默认 20 s / 0.01 m·s⁻¹）
#   ⑦ safe_stop 收尾（不 SIGKILL、先降安全档）
#
# 用法：
#   tools/hw-bringup.sh --mode arms_grippers        # 交互式，逐步确认（真机推荐）
#   tools/hw-bringup.sh --mode arms --duration 30   # 没装夹爪 + 30 秒
#   tools/hw-bringup.sh --mode arms_grippers --yes --pose-wait 30
#   tools/hw-bringup.sh --mock --yes                # 不接硬件，走同一流程验软件链路
#
# 选项：
#   --mode arms_grippers|arms   16 / 14 轴，必须与实物一致
#   --duration S                轨迹时长（默认 20；正式验收用 45）
#   --speed V                   轨迹速度 m/s（默认 0.01；正式验收用 0.08）
#   --pose-wait S               ④ 零力核对自动等待秒数（默认 0 = 按回车继续）
#   --rviz                      同时开 RViz（真机建议开，方便比对姿态）
#   --mock                      use_fake_hardware:=true，不验硬件
#   --yes                       跳过交互确认（脚本化/复跑用）
#   --keep                      跑完不关栈（继续手动调试）
#   --skip-preflight            跳过①（仅当你刚跑过且确定环境没变）
#
# 退出码：0 全流程通过；1 预检未过；2 用法错误；3 起栈失败；4 未就绪；
#         5 未进 STANDBY；6 轨迹运行失败；7 用户中止
# =============================================================================
set -uo pipefail

WS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="arms_grippers"
DURATION=20
SPEED=0.01
POSE_WAIT=0
RVIZ=false
MOCK=0
YES=0
KEEP=0
SKIP_PRE=0
CAN_L="${CAN_L:-can0}"
CAN_R="${CAN_R:-can1}"

usage() { sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
  case "$1" in
    --mode)      MODE="${2:-}"; shift 2 ;;
    --mode=*)    MODE="${1#*=}"; shift ;;
    --duration)  DURATION="${2:-}"; shift 2 ;;
    --speed)     SPEED="${2:-}"; shift 2 ;;
    --pose-wait) POSE_WAIT="${2:-0}"; shift 2 ;;
    --rviz)      RVIZ=true; shift ;;
    --mock)      MOCK=1; shift ;;
    --yes|-y)    YES=1; shift ;;
    --keep)      KEEP=1; shift ;;
    --skip-preflight) SKIP_PRE=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *) echo "✗ 未知参数：$1（--help 看用法）" >&2; exit 2 ;;
  esac
done
case "$MODE" in arms_grippers|arms) ;; *) echo "✗ --mode 只能是 arms_grippers 或 arms" >&2; exit 2 ;; esac

[ -t 1 ] && { C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_D=$'\e[2m'; C_B=$'\e[1m'; C_0=$'\e[0m'; } \
           || { C_R=''; C_G=''; C_Y=''; C_D=''; C_B=''; C_0=''; }

TS="$(date +%Y%m%d-%H%M%S)"
LOGDIR="/tmp/lite-hw-$TS"
mkdir -p "$LOGDIR" || { echo "✗ 建不了日志目录 $LOGDIR" >&2; exit 2; }
CSV="$LOGDIR/circle-square.csv"
FAKE=false; [ "$MOCK" -eq 1 ] && FAKE=true
GRIP_ARG=""; [ "$MODE" = "arms_grippers" ] && GRIP_ARG="--enable-gripper"

BRINGUP_PID=""; MOVE_PID=""; STACK_UP=0

say()  { printf '%s\n' "$*"; }
step() { printf '\n%s▶ %s%s\n' "$C_B" "$*" "$C_0"; }
ok()   { printf '  %s✓%s %s\n' "$C_G" "$C_0" "$*"; }
bad()  { printf '  %s✗%s %s\n' "$C_R" "$C_0" "$*"; }
note() { printf '  %s%s%s\n' "$C_D" "$*" "$C_0"; }

stop_stack() {
  [ "$STACK_UP" -eq 1 ] || return 0
  [ "$KEEP" -eq 1 ] && { note "按 --keep 保留栈运行"; return 0; }
  say "  执行安全停止…"
  if ! "$WS/tools/safe_stop.sh" -y > "$LOGDIR/safe_stop.log" 2>&1; then
    bad "safe_stop 返回非 0，看 $LOGDIR/safe_stop.log"
    kill -INT "$MOVE_PID" "$BRINGUP_PID" 2>/dev/null || true
    sleep 2
  fi
  ok "已安全停止（详见 $LOGDIR/safe_stop.log）"
  STACK_UP=0
}

abort() {  # abort CODE MESSAGE
  local code="$1"; shift
  bad "$*"
  stop_stack
  say ""
  say "日志：$LOGDIR"
  exit "$code"
}

on_signal() {
  printf '\n%s收到中断，正在安全停止（不要重复 Ctrl-C）…%s\n' "$C_Y" "$C_0"
  stop_stack
  exit 7
}
trap on_signal INT TERM

# =============================================================================
# 0. 风险告知与确认
# =============================================================================
say ""
say "${C_B}阶段 3：实机接入${C_0}$([ "$MOCK" -eq 1 ] && echo "  ${C_Y}[mock 模式：不接触硬件]${C_0}")"
say "  模式 mode=$MODE（$([ "$MODE" = arms_grippers ] && echo "16 轴，含夹爪" || echo "14 轴，不含夹爪")）"
say "  轨迹 ${DURATION}s @ ${SPEED} m/s"
say "  日志 $LOGDIR"

if [ "$MOCK" -eq 0 ]; then
  say ""
  say "  ${C_Y}即将让电机上劲（enable_on_activate=true）。开始前请确认：${C_0}"
  say "    1) 急停按钮在手上"
  say "    2) 双臂运动范围内无人、无杂物、无缠绕"
  say "    3) 机器人已固定（底座不晃）"
  say "    4) CAN 适配器两路都插好（$CAN_L 左臂 / $CAN_R 右臂）"
  if [ "$YES" -eq 0 ]; then
    printf '\n  确认无误请输入 yes 继续（其他任意键中止）：'
    read -r ans
    [ "$ans" = "yes" ] || { say "已中止，未接触任何硬件。"; exit 7; }
  fi
fi

# =============================================================================
# 1. 预检
# =============================================================================
if [ "$SKIP_PRE" -eq 0 ]; then
  step "1/7 预检"
  PRE_ARGS=(--mode "$MODE")
  if [ "$MOCK" -eq 1 ]; then PRE_ARGS+=(--mock); else PRE_ARGS+=(--scan); fi
  if "$WS/tools/hw-preflight.sh" "${PRE_ARGS[@]}" > "$LOGDIR/preflight.log" 2>&1; then
    ok "预检通过（$(grep -c '✓' "$LOGDIR/preflight.log") 项）"
  else
    rc=$?
    bad "预检未通过（$rc 项阻塞），完整输出："
    sed -n '/需要处理/,$p' "$LOGDIR/preflight.log" | sed 's/^/    /'
    say ""
    say "  完整日志：$LOGDIR/preflight.log"
    exit 1
  fi
else
  step "1/7 预检（已按 --skip-preflight 跳过）"
fi

# =============================================================================
# 2. 起底层
# =============================================================================
step "2/7 启动底层 lite_bringup（use_fake_hardware:=$FAKE）"
cd "$WS" || exit 2
# shellcheck disable=SC1091
source "$WS/tools/env.sh" >/dev/null 2>&1
say "  ROS_DOMAIN_ID=${ROS_DOMAIN_ID:-<未设>}"

ros2 launch lite_bringup lite_bringup.launch.py \
  use_fake_hardware:="$FAKE" mode:="$MODE" \
  can_interface_left:="$CAN_L" can_interface_right:="$CAN_R" \
  controller:=modes control_mode:=mit source_names:=lite_move_controller \
  start_rviz:="$RVIZ" > "$LOGDIR/bringup.log" 2>&1 &
BRINGUP_PID=$!
STACK_UP=1
note "pid=$BRINGUP_PID  日志 $LOGDIR/bringup.log"

sleep 3
if ! kill -0 "$BRINGUP_PID" 2>/dev/null; then
  # launch 本身可能还活着而节点已 abort，这里两种都查
  grep -qE "process has died|Aborted|terminate called" "$LOGDIR/bringup.log" && \
    show_died=1 || show_died=0
  if [ "$show_died" -eq 1 ]; then
    bad "底层起不来，关键日志："
    grep -E "SIOCGIFINDEX|Failed to open SocketCAN|Failed to 'configure'|process has died|terminate called" \
      "$LOGDIR/bringup.log" | tail -6 | sed 's/^/    /'
    abort 3 "启动失败（多半是 CAN 口/接线）"
  fi
fi

# =============================================================================
# 3. 等就绪
# =============================================================================
step "3/7 等控制器加载 + /joint_states ≥20 Hz"
if "$WS/tools/wait_stack_ready.sh" --timeout 90 > "$LOGDIR/ready.log" 2>&1; then
  ok "$(tail -3 "$LOGDIR/ready.log" | tr '\n' ' ' | sed 's/[✓ ]\{1,\}/ /g; s/^ *//; s/  */ /g' | cut -c1-140)"
else
  bad "90 秒内未就绪："
  tail -12 "$LOGDIR/ready.log" | sed 's/^/    /'
  abort 4 "栈未就绪（不要在这状态下继续）"
fi

# 控制器状态（本机没有 ros2controlcli 时它也不可用，统一走服务调用）
ros2 service call /controller_manager/list_controllers \
  controller_manager_msgs/srv/ListControllers "{}" > "$LOGDIR/controllers.yml" 2>/dev/null
CTRL="$(/usr/bin/python3 - "$LOGDIR/controllers.yml" <<'PY'
import re, sys
txt = open(sys.argv[1], encoding='utf-8', errors='replace').read()
# ros2 service call 打的是 Python repr: ControllerState(name='x', state='active', ...)
# 某些版本会渲染成 YAML，两种都兼容
pairs = re.findall(r"name=['\"]?([A-Za-z0-9_]+)['\"]?[^\n]*?state=['\"]?([a-z]+)", txt)
if not pairs:
    pairs = list(zip(re.findall(r"name:\s*['\"]?([A-Za-z0-9_]+)", txt),
                     re.findall(r"state:\s*['\"]?([a-z]+)", txt)))
d = dict(pairs)
want = ('zero_torque_controller', 'hold_controller', 'tracking_controller', 'joint_state_broadcaster')
print('|'.join(f"{n}={d.get(n, '缺失')}" for n in want))
PY
)"
IFS='|' read -r z h t b <<< "$CTRL"
say "  $z"
say "  $h"
say "  $t"
say "  $b"
case "$z" in
  *active) ok "零力控制器已激活（可以用手推动关节）" ;;
  *) abort 4 "zero_torque_controller 未激活：$z" ;;
esac
case "$b" in
  *active) ok "joint_state_broadcaster 已激活" ;;
  *) abort 4 "joint_state_broadcaster 未激活：$b" ;;
esac

# =============================================================================
# 4. 零力姿态核对（人工闸门——唯一能判"标定是不是这台机器"的办法）
# =============================================================================
step "4/7 零力姿态核对（标定归属）"
say "  现在电机是${C_B}零力${C_0}状态：能用手慢速推动，但仍在通电。"
say "  请用手把双臂摆成与 RViz 里模型相同的姿势（比如都朝前伸直），然后看两边是否一致。"
say "    · 一致 → 标定属于这台机器，继续"
say "    · 明显不一致 / 某个关节角度差很多 → 标定是别的机器的，退出后按 README 2.2 重新标定"
say "    · 推不动或听到啸叫 → 立刻按急停并 Ctrl-C"
if [ "$POSE_WAIT" -gt 0 ] 2>/dev/null; then
  say ""
  say "  ${POSE_WAIT} 秒后自动继续…"
  if [ -t 1 ]; then
    for i in $(seq "$POSE_WAIT" -1 1); do printf '\r  倒计时 %2d s ' "$i"; sleep 1; done
    printf '\r              \r'
  else
    sleep "$POSE_WAIT"
  fi
  ok "倒计时结束"
elif [ "$YES" -eq 0 ]; then
  printf '\n  核对完成按回车继续（输入 n 中止）：'
  read -r ans
  [ "${ans:-y}" = "n" ] && abort 7 "用户中止"
  ok "已确认姿态一致"
else
  note "按 --yes 跳过人工核对（只允许在已确认标定的复跑中使用）"
fi

# =============================================================================
# 5. 起 Move
# =============================================================================
step "5/7 启动 Move 层"
ros2 launch lite_move_controller move_controller.launch.py \
  mode:=regular joint_mode:="$MODE" task_target_format:=tf2 \
  > "$LOGDIR/move.log" 2>&1 &
MOVE_PID=$!
note "pid=$MOVE_PID  日志 $LOGDIR/move.log"

STANDBY=0
for i in $(seq 1 40); do
  st="$(timeout 6 ros2 topic echo /lite_move_controller/status --once 2>/dev/null | head -c 500)"
  if printf '%s' "$st" | grep -q "STANDBY"; then STANDBY=1; break; fi
  sleep 1
done
if [ "$STANDBY" -ne 1 ]; then
  bad "未进入 STANDBY，move 日志尾部："
  tail -15 "$LOGDIR/move.log" | sed 's/^/    /'
  abort 5 "Move 未就绪"
fi
ok "已进入 STANDBY"
printf '%s' "$st" | grep -E "state_name|bridge_authorized" | head -3 | sed 's/^/    /'

# =============================================================================
# 6. 低速短跑
# =============================================================================
step "6/7 低速轨迹 ${DURATION}s @ ${SPEED} m/s"
# shellcheck disable=SC2086
timeout $((DURATION + 120)) ros2 run lite_move_controller run_circle_square.py \
  $GRIP_ARG --duration "$DURATION" --speed "$SPEED" --stats-file "$CSV" \
  > "$LOGDIR/run.log" 2>&1
RUN_RC=$?
grep -E "最大关节误差|预摆位|已受理|IK 预检|失败|FAULT" "$LOGDIR/run.log" | tail -8 | sed 's/^/    /'
if [ "$RUN_RC" -ne 0 ]; then
  abort 6 "轨迹运行返回 $RUN_RC（日志 $LOGDIR/run.log）"
fi
ok "轨迹跑完"
N_ROWS=$(( $(wc -l < "$CSV" 2>/dev/null || echo 1) - 1 ))
note "统计 $N_ROWS 行 → $CSV"

# =============================================================================
# 7. 收尾
# =============================================================================
step "7/7 安全停止"
stop_stack

say ""
say "${C_G}──────── 阶段 3 短跑通过 ────────${C_0}"
say "  日志目录  $LOGDIR"
say "  统计文件  $CSV"
say ""
say "  下一步（正式 45 秒验收）："
say "    tools/hw-bringup.sh --mode $MODE --duration 45 --speed 0.08 --yes --pose-wait 5"
say "  看轨迹："
say "    tools/demo-mock-rviz.sh --no-run   # mock 下复看"
say "    rviz2 -d lite_ws/install/lite_description/share/lite_description/config/view_lite.rviz"
exit 0
