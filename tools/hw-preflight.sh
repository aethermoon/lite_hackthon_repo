#!/usr/bin/env bash
# =============================================================================
# hw-preflight.sh —— 阶段 3 上机前只读体检（不使能电机、不发一帧指令）
# =============================================================================
# 为什么需要它：这台驱动在 CAN 口不存在时**不是优雅报错，而是 abort**。
#   [lite_driver]: SIOCGIFINDEX failed for 'can0': No such device
#   [resource_manager]: Failed to 'configure' hardware 'LiteLeftArm'
#   terminate ... Failed to set the initial state of the component : LiteLeftArm to active
#   [ERROR]: process has died [exit code -6]
# 而且 ros2_control_node 死了，launch 里其余节点还活着 —— 表面上"在跑"，实际没有关节数据，
# 接着起 Move 只会卡在 STANDBY 之前。所以上机前必须先把这些问题在这里挡掉。
#
# 本脚本做 7 组检查：主机内核 / USB 适配器 / CAN 接口 / 标定文件 / 模型与映射 /
# 运行时配置 / 电机扫描（可选）。全部只读。
#
# 用法：
#   tools/hw-preflight.sh                          # 默认 mode:=arms_grippers（16 轴）
#   tools/hw-preflight.sh --mode arms              # 14 轴（没装夹爪）
#   tools/hw-preflight.sh --scan                   # 额外扫电机（需要 CAN 已拉起）
#   tools/hw-preflight.sh --json                   # 机器可读输出
#   tools/hw-preflight.sh --mock                   # 跳过硬件两项（配合 hw-bringup.sh --mock）
#   tools/hw-preflight.sh --selftest               # 只跑内置解析自测
#
# 退出码：0 = 全部通过（可有警告）；N = 有 N 项失败（上限 120）；2 = 用法错误
# =============================================================================
set -uo pipefail

WS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="arms_grippers"
DO_SCAN=0
JSON=0
MOCK=0
BITRATE="${BITRATE:-1000000}"
CAN_L="${CAN_L:-can0}"
CAN_R="${CAN_R:-can1}"

usage() { sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --mode)     MODE="${2:-}"; shift 2 ;;
    --mode=*)   MODE="${1#*=}"; shift ;;
    --scan)     DO_SCAN=1; shift ;;
    --mock)     MOCK=1; shift ;;
    --json)     JSON=1; shift ;;
    --selftest) SELFTEST=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "✗ 未知参数：$1（--help 看用法）" >&2; exit 2 ;;
  esac
done

case "$MODE" in
  arms_grippers) EXPECT_N=16; IDS_L="11 12 13 14 15 16 17 18"; IDS_R="21 22 23 24 25 26 27 28" ;;
  arms)          EXPECT_N=14; IDS_L="11 12 13 14 15 16 17";    IDS_R="21 22 23 24 25 26 27" ;;
  *) echo "✗ --mode 只能是 arms_grippers 或 arms，收到：$MODE" >&2; exit 2 ;;
esac

# ---------- 输出与计数 ----------
if [ -t 1 ] && [ "$JSON" -eq 0 ]; then
  C_R=$'\e[31m'; C_Y=$'\e[33m'; C_G=$'\e[32m'; C_D=$'\e[2m'; C_B=$'\e[1m'; C_0=$'\e[0m'
else
  C_R=''; C_Y=''; C_G=''; C_D=''; C_B=''; C_0=''
fi
N_PASS=0; N_WARN=0; N_FAIL=0
ISSUES=()       # 每条 "级别|项|细节|提示"
JSON_ROWS=()

esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

emit() {        # emit LEVEL ITEM DETAIL HINT
  local lvl="$1" item="$2" detail="$3" hint="${4:-}"
  case "$lvl" in
    pass) N_PASS=$((N_PASS+1)); local tag="${C_G}✓${C_0}";;
    warn) N_WARN=$((N_WARN+1)); tag="${C_Y}!${C_0}"; ISSUES+=("warn|$item|$detail|$hint");;
    fail) N_FAIL=$((N_FAIL+1)); tag="${C_R}✗${C_0}"; ISSUES+=("fail|$item|$detail|$hint");;
  esac
  if [ "$JSON" -eq 0 ]; then
    printf '  %s %s%s\n' "$tag" "$(pad "$item" 30)" "$detail"
    [ -n "$hint" ] && printf '      %s↳ %s%s\n' "$C_D" "$hint" "$C_0"
  fi
  JSON_ROWS+=("$(printf '{"level":"%s","item":"%s","detail":"%s","hint":"%s"}' \
      "$lvl" "$(esc "$item")" "$(esc "$detail")" "$(esc "$hint")")")
}

section() { [ "$JSON" -eq 0 ] && { printf '\n%s%s%s\n' "$C_B" "$1" "$C_0"; }; }

# 中文字符占两列，printf 的 %-Ns 按字节算会错位，这里按显示宽度补空格
dwidth() { local s="$1" b c; b=$(LC_ALL=C printf '%s' "$s" | wc -c); c=$(printf '%s' "$s" | wc -m); echo $(( c + (b - c) / 2 )); }
pad() { local s="$1" w="$2" n sp; n=$(dwidth "$s"); sp=$(( w - n )); [ "$sp" -lt 1 ] && sp=1; printf '%s%*s' "$s" "$sp" ''; }

# 可选地把 ROS 与工作区加进环境（缺失不算失败，后面会单独判定）
quiet_source() { set +u; [ -f "$1" ] && . "$1" >/dev/null 2>&1; set -u; }
quiet_source /opt/ros/jazzy/setup.bash
quiet_source "$WS/lite_ws/install/setup.bash"

# ---------- 解析辅助（必须在自测之前定义） ----------
parse_bitrate()  { printf '%s\n' "$1" | sed -n 's/.*bitrate \([0-9]\{1,9\}\).*/\1/p' | head -1; }
parse_canstate() { printf '%s\n' "$1" | sed -n 's/.*can state \([A-Z-]\{3,\}\).*/\1/p' | head -1; }
parse_restart()  { printf '%s\n' "$1" | sed -n 's/.*restart-ms \([0-9]\{1,6\}\).*/\1/p' | head -1; }
parse_linkstate(){ printf '%s\n' "$1" | sed -n 's/.*state \([A-Z]\{2,\}\) .*/\1/p' | head -1; }

match_adapter() {   # 从 lsusb 一行判定适配器类型，认不出返回空
  local line="$1" id drv=""
  id="$(printf '%s' "$line" | sed -n 's/.*ID \([0-9a-fA-F]\{4\}:[0-9a-fA-F]\{4\}\).*/\1/p' | tr 'A-F' 'a-f')"
  case "$id" in
    1d50:606f|1209:2323) drv="gs_usb:candleLight/ CANable" ;;
    0c72:000c|0c72:000d) drv="peak_usb:PCAN-USB" ;;
    1a86:7523|10c4:ea60|0403:6001|067b:2303) drv="slcan:串口转 CAN" ;;
    *) drv="" ;;
  esac
  printf '%s' "$drv"
}

# =============================================================================
# 自测：把解析函数喂样例文本，确认状态机/位率解析不会静默出错
# =============================================================================
if [ "${SELFTEST:-0}" -eq 1 ]; then
  failn=0
  t() { if [ "$2" = "$3" ]; then echo "  ✓ $1"; else echo "  ✗ $1  期望[$3] 实际[$2]"; failn=$((failn+1)); fi; }

  S1='4: can0: <NOARP,UP,LOWER_UP,ECHO> mtu 16 qdisc pfifo_fast state UP mode DEFAULT group default qlen 10
    link/can  promiscuity 0 allmulti 0 minmtu 0 maxmtu 0
    can state ERROR-ACTIVE (berr-counter tx 0 rx 0) restart-ms 100
	  bitrate 1000000 sample-point 0.875
	  tq 62 prop-seg 6 phase-seg1 7 phase-seg2 4 sjw 1'
  t "bitrate 解析"        "$(parse_bitrate "$S1")" "1000000"
  t "can state 解析"      "$(parse_canstate "$S1")" "ERROR-ACTIVE"
  t "restart-ms 解析"     "$(parse_restart "$S1")" "100"

  S2='4: can1: <NOARP,ECHO> mtu 16 qdisc pfifo_fast state DOWN mode DEFAULT group default qlen 10
    link/can
    can state BUS-OFF (berr-counter tx 255 rx 0) restart-ms 0'
  t "DOWN 状态位"         "$(parse_linkstate "$S2")" "DOWN"
  t "BUS-OFF 识别"        "$(parse_canstate "$S2")" "BUS-OFF"
  t "缺失 bitrate 回空"   "$(parse_bitrate "$S2")" ""

  S3='Bus 003 Device 005: ID 1d50:606f Geschwister Schneider Technology candleLight_fw'
  t "适配器命中 candleLight" "$(match_adapter "$S3")" "gs_usb:candleLight/ CANable"
  S4='Bus 001 Device 002: ID 1c4f:0034 SiGma Micro XM102K Optical Wheel Mouse'
  t "鼠标不误判"          "$(match_adapter "$S4")" ""

  [ "$failn" -eq 0 ] && echo "自测全部通过" || echo "自测失败 $failn 项"
  exit "$failn"
fi

# ---------- 解析辅助在上面已定义 ----------

# =============================================================================
section "1/7 主机与内核"
# =============================================================================
DISTRO="$(. /etc/os-release 2>/dev/null && printf '%s' "${PRETTY_NAME:-unknown}")"
case "$(uname -m)" in
  x86_64|aarch64) emit pass "架构" "$(uname -m) · $DISTRO · $(uname -r)" ;;
  *) emit warn "架构" "$(uname -m)" "发布包按 x86_64 预编译，其他架构需自行编译 third_party" ;;
esac

if grep -q 'CAN_RAW' /proc/net/protocols 2>/dev/null; then
  emit pass "SocketCAN 内核栈" "CAN_RAW 已注册（can / can_raw 已加载）"
else
  emit fail "SocketCAN 内核栈" "未发现 CAN_RAW 协议" \
    "sudo modprobe can can_raw；若内核未编 CAN 需换内核"
fi

if /usr/bin/python3 -c 'import socket;s=socket.socket(socket.AF_CAN,socket.SOCK_RAW,socket.CAN_RAW);s.close()' 2>/dev/null; then
  emit pass "AF_CAN 套接字权限" "普通用户可创建（socketcan 读写不需要 root）"
else
  emit fail "AF_CAN 套接字权限" "创建失败" "多因容器/seccomp 限制；请在本机原生终端运行"
fi

if [ -f /opt/ros/jazzy/setup.bash ]; then
  emit pass "ROS 2 Jazzy" "/opt/ros/jazzy 已安装"
else
  emit fail "ROS 2 Jazzy" "/opt/ros/jazzy/setup.bash 不存在" "先跑 ~/ros2-offline/install-ros2-offline.sh"
fi

if [ -d "$WS/lite_ws/install" ]; then
  emit pass "工作区安装树" "lite_ws/install 存在（$(du -sh "$WS/lite_ws/install" 2>/dev/null | cut -f1)）"
else
  emit fail "工作区安装树" "lite_ws/install 不存在" "./tools/build.sh"
fi

# =============================================================================
section "2/7 USB-CAN 适配器"
# =============================================================================
if [ "${MOCK:-0}" -eq 1 ]; then
  emit pass "USB-CAN 适配器" "跳过（--mock：只验软件链路）"
else
if ! command -v lsusb >/dev/null 2>&1; then
  emit warn "lsusb" "未安装，跳过 USB 枚举" "sudo apt install usbutils（不装也能靠 canX 判定）"
else
  FOUND_ADP=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    kind="$(match_adapter "$line")"
    if [ -n "$kind" ]; then
      emit pass "适配器" "$kind · $(printf '%s' "$line" | sed 's/.*ID //')"
      FOUND_ADP=1
    fi
  done <<< "$(lsusb 2>/dev/null)"
  if [ "$FOUND_ADP" -eq 0 ]; then
    if [ -e "/sys/class/net/$CAN_L" ]; then
      emit warn "适配器" "USB 里没认出已知型号，但 $CAN_L 存在" \
        "可能是非 USB 适配器（PCI/板载）或已由别的方式创建，以接口检查为准"
    else
      emit fail "适配器" "未发现已知 USB-CAN 适配器" \
        "插上 gs_usb(candleLight/CANable) 或 PEAK/串口转 CAN；插好后 lsusb 应多出一行"
    fi
  fi
fi

LOADED="$(lsmod 2>/dev/null | awk 'NR>1{print $1}' | grep -xE 'gs_usb|peak_usb|slcan' | paste -sd, -)"
if [ -n "$LOADED" ]; then
  emit pass "驱动模块已加载" "$LOADED"
else
  if [ -e "/sys/class/net/$CAN_L" ]; then
    emit pass "驱动模块" "模块未在 lsmod 中，但 $CAN_L 已存在（可能已内建）"
  else
    HINT="插上适配器后内核应自动加载；未加载则 sudo modprobe gs_usb"
    emit warn "驱动模块" "gs_usb / peak_usb / slcan 均未加载" "$HINT"
  fi
fi
fi   # /MOCK

# =============================================================================
section "3/7 CAN 接口状态"
# =============================================================================
UP_IFACES=()
if [ "${MOCK:-0}" -eq 1 ]; then
  emit pass "CAN 接口" "跳过（--mock）"
else
for ifc in "$CAN_L" "$CAN_R"; do
  role="左臂"; [ "$ifc" = "$CAN_R" ] && role="右臂"
  if [ ! -e "/sys/class/net/$ifc" ]; then
    emit fail "$ifc（$role）" "接口不存在" "sudo ip link set $ifc up type can bitrate $BITRATE（适配器未插时先把硬件接好）"
    continue
  fi
  DET="$(ip -details link show "$ifc" 2>/dev/null)"
  LST="$(parse_linkstate "$DET")"
  BR="$(parse_bitrate "$DET")"
  CS="$(parse_canstate "$DET")"
  RS="$(parse_restart "$DET")"

  if [ "$LST" = "UP" ]; then
    emit pass "$ifc（$role）" "UP"
    UP_IFACES+=("$ifc")
  else
    emit fail "$ifc（$role）" "状态 ${LST:-未知}（需每次开机/插拔后拉起）" "sudo ip link set $ifc up type can bitrate $BITRATE"
  fi

  if [ -n "$BR" ]; then
    if [ "$BR" = "$BITRATE" ]; then
      emit pass "$ifc 位率" "$BR"
    else
      emit fail "$ifc 位率" "$BR ≠ $BITRATE" "sudo ip link set $ifc down && sudo ip link set $ifc up type can bitrate $BITRATE"
    fi
  elif [ "$LST" = "UP" ]; then
    emit warn "$ifc 位率" "读不到 bitrate" "确认是用 type can bitrate … 拉起的，不是普通 ethernet"
  fi

  if [ -n "$CS" ]; then
    case "$CS" in
      ERROR-ACTIVE) emit pass "$ifc 总线状态" "$CS" ;;
      BUS-OFF)      emit fail "$ifc 总线状态" "BUS-OFF" "查终端电阻(120Ω)/CANH-CANL 接反/波特率不一致；重启接口复位" ;;
      *)            emit warn "$ifc 总线状态" "$CS" "错误计数在涨说明物理层有问题" ;;
    esac
  fi

  if [ -n "$RS" ] && [ "$RS" != "0" ]; then
    emit pass "$ifc 自动恢复" "restart-ms $RS"
  else
    emit warn "$ifc 自动恢复" "restart-ms=0（总线进 BUS-OFF 后不会自动恢复）" \
      "sudo ip link set $ifc type can restart-ms 100"
  fi

  rxerr=$(cat "/sys/class/net/$ifc/statistics/rx_errors" 2>/dev/null || echo 0)
  txerr=$(cat "/sys/class/net/$ifc/statistics/tx_errors" 2>/dev/null || echo 0)
  if [ "${rxerr:-0}" -eq 0 ] && [ "${txerr:-0}" -eq 0 ]; then
    emit pass "$ifc 错误计数" "rx 0 / tx 0"
  else
    emit warn "$ifc 错误计数" "rx $rxerr / tx $txerr" "持续增长多半是接线/终端电阻/地线问题"
  fi
done
fi   # /MOCK

# =============================================================================
section "4/7 标定文件"
# =============================================================================
CAL_INSTALL="$WS/lite_ws/install/lite_calibration/share/lite_calibration/config/calibration.yaml"
CAL_SRC="$WS/lite_ws/src/lite_motor_controller/lite_calibration/config/calibration.yaml"
CAL=""
if [ -f "$CAL_INSTALL" ]; then CAL="$CAL_INSTALL"
elif [ -f "$CAL_SRC" ]; then CAL="$CAL_SRC"
fi

if [ -z "$CAL" ]; then
  emit fail "标定文件" "两处都不存在" "先编译 lite_calibration，或按 README 2.2 人工标定"
else
  emit pass "标定文件" "$CAL"
  if [ -f "$CAL_INSTALL" ] && [ -f "$CAL_SRC" ]; then
    if cmp -s "$CAL_INSTALL" "$CAL_SRC"; then
      emit pass "安装副本同步" "与源码树逐字节一致"
    else
      emit fail "安装副本同步" "install 副本与 src 不一致（改动没重新编译）" \
        "./tools/build.sh --packages-select lite_calibration（或用 --symlink-install）"
    fi
  fi

  CALCHK="$(/usr/bin/python3 - "$CAL" "$IDS_L" "$IDS_R" <<'PY'
import re, sys, math
path, ids_l, ids_r = sys.argv[1], sys.argv[2].split(), sys.argv[3].split()
txt = open(path, encoding='utf-8', errors='replace').read()
cur, data = None, {}
for line in txt.splitlines():
    m = re.match(r'^([A-Za-z_]\w*):\s*$', line)
    if m: cur = m.group(1); data[cur] = {}; continue
    m = re.match(r'^\s+([A-Za-z_]\w*):\s*(\S+)\s*$', line)
    if m and cur: data[cur][m.group(1)] = m.group(2)
prob = []
ids = {}
for n, v in data.items():
    try: i = int(v.get('id', 'x'))
    except ValueError: prob.append(f'{n}: id 非整数'); continue
    if i in ids: prob.append(f'id {i} 重复：{ids[i]} / {n}')
    ids[i] = n
    d = v.get('direction', '1')
    if d not in ('1', '-1'): prob.append(f'{n}: direction={d} 不是 ±1')
    try:
        off = float(v.get('homing_offset', '0'))
        if abs(off) > 6.2832: prob.append(f'{n}: |offset|={abs(off):.2f} 超过 2π')
    except ValueError: prob.append(f'{n}: homing_offset 非数值')
want = set(map(int, ids_l + ids_r))
have = set(ids)
missing = sorted(want - have); extra = sorted(have - want)
if missing: prob.append('缺 id ' + ','.join(map(str, missing)))
if extra:   prob.append('多出 id ' + ','.join(map(str, extra)))
zeros = [n for n, v in data.items() if all(float(v.get(k, 0)) == 0 for k in ('homing_offset',))]
print(f'{len(data)}|{len(ids)}|{"; ".join(prob)}|{",".join(zeros)}')
PY
)"
  IFS='|' read -r n_joints n_ids cal_prob zero_joints <<< "$CALCHK"
  if [ -z "${cal_prob:-}" ]; then
    emit pass "标定完整性" "$n_joints 关节 / $n_ids 个唯一 id，id 集合与 mode 匹配"
  else
    emit fail "标定完整性" "$n_joints 关节，问题：$cal_prob" "按 README 2.2 重新标定"
  fi
  if [ -n "${zero_joints:-}" ]; then
    emit warn "零偏置关节" "offset 全 0：$zero_joints" "夹爪属正常（端点由 closed/open 定义）；若出现在臂关节说明该关节未标定"
  fi
fi

# 标定来源可信度：发布包自带的标定是参考机的，不能证明是本机
if git -C "$WS" rev-parse --git-dir >/dev/null 2>&1; then
  if git -C "$WS" ls-files --error-unmatch \
       lite_ws/src/lite_motor_controller/lite_calibration/config/calibration.yaml >/dev/null 2>&1; then
    if git -C "$WS" diff --quiet -- \
        lite_ws/src/lite_motor_controller/lite_calibration/config/calibration.yaml; then
      emit warn "标定来源" "当前标定 = 发布包自带版本（git 未修改）" \
        "这不一定是你这台机器的标定：首次上机务必在零力模式下核对 RViz 姿态与实机是否一致"
    else
      emit pass "标定来源" "相对发布包已修改（像是本机标定）"
    fi
  fi
else
  emit warn "标定来源" "工作区不是 git 仓库，无法判断是否为本机标定" \
    "首次上机在零力模式下核对姿态一致性"
fi

# =============================================================================
section "5/7 模型与驱动映射"
# =============================================================================
if ! command -v xacro >/dev/null 2>&1; then
  emit fail "xacro" "不可用" "source /opt/ros/jazzy/setup.bash"
else
  TMPU="$(mktemp /tmp/hwpre.XXXXXX.urdf)"
  if xacro "$WS/lite_ws/src/lite_motor_controller/lite_description/urdf/lite.urdf.xacro" \
       use_fake_hardware:=false use_sim:=false "mode:=$MODE" \
       "can_interface_left:=$CAN_L" "can_interface_right:=$CAN_R" \
       "calibration_file:=${CAL:-}" control_mode:=mit > "$TMPU" 2>/tmp/hwpre.xacro.err; then
    MAPCHK="$(/usr/bin/python3 - "$TMPU" "$MODE" "$CAN_L" "$CAN_R" <<'PY'
import re, sys
u = open(sys.argv[1], encoding='utf-8', errors='replace').read()
mode, cl, cr = sys.argv[2], sys.argv[3], sys.argv[4]
blocks = re.findall(r'<ros2_control\b.*?</ros2_control>', u, re.S)
info, probs = [], []
ids_all = []
for b in blocks:
    ifc = (re.search(r'<param name="can_interface">([^<]*)<', b) or [None, '?'])[1]
    cal = (re.search(r'<param name="calibration_file">([^<]*)<', b) or [None, ''])[1]
    cm  = (re.search(r'<param name="control_mode">([^<]*)<', b) or [None, ''])[1]
    js = re.findall(r'<joint name="([^"]+)">(.*?)</joint>', b, re.S)
    for n, jb in js:
        ids_all.append(int((re.search(r'name="can_id">(\d+)<', jb)).group(1)))
    info.append((ifc, len(js), bool(cal.strip()), cm))
    if not cal.strip(): probs.append(f'{ifc} 的 calibration_file 为空串（恒等标定）')
    if cm.strip() and cm.strip() != 'mit': probs.append(f'{ifc} control_mode={cm} 与 mit 不一致')
if len(blocks) != 2: probs.append(f'ros2_control 块数={len(blocks)}，真机应为 2')
imap = {i[0]: i[1] for i in info}
for want, name in ((cl, '左臂'), (cr, '右臂')):
    if want not in imap: probs.append(f'{name}未绑定到 {want}（实际 {list(imap)}）')
if len(set(ids_all)) != len(ids_all): probs.append('can_id 有重复')
print(f'{len(blocks)}|{len(ids_all)}|{",".join(sorted(map(str,ids_all)))}|{"; ".join(probs)}')
PY
)"
    IFS='|' read -r nb nj ids_s prob_s <<< "$MAPCHK"
    if [ "$nj" = "$EXPECT_N" ]; then
      emit pass "关节映射" "$nj 关节 / $nb 块（$CAN_L + $CAN_R），ids $ids_s"
    else
      emit fail "关节映射" "$nj 关节 ≠ mode:=$MODE 期望的 $EXPECT_N" \
        "mode 与实际是否装夹爪不一致：装了夹爪用 arms_grippers，没装用 arms"
    fi
    if [ -n "$prob_s" ]; then
      emit fail "驱动参数" "$prob_s" "检查 bringup 的 calibration_file / control_mode 传参"
    else
      emit pass "驱动参数" "calibration_file 非空、control_mode=mit、两臂分块正确"
    fi
  else
    emit fail "xacro 生成" "失败：$(tail -1 /tmp/hwpre.xacro.err 2>/dev/null)" "检查 lite_description 是否编译完整"
  fi
  rm -f "$TMPU"
fi

# =============================================================================
section "6/7 运行时配置"
# =============================================================================
# 注意：不能用 pgrep -f "ros2_control_node|..." —— 调用它的那条 shell 命令行本身就含这些
# 字样，会把"自己"数成残留进程。这里按 comm（可执行名，内核截断到 15 字符）匹配，
# 并排除自身与父进程。
RESID="$(ps -eo pid=,comm= 2>/dev/null | awk -v me="$$" -v pp="${PPID:-0}" '
  $1 == me || $1 == pp { next }
  $2 ~ /^(ros2_control_no|move_controller|bridge_node)/ { n++ }
  END { print n + 0 }')"
if [ "${RESID:-0}" -eq 0 ]; then
  emit pass "残留进程" "无（CAN 不会被抢占）"
else
  emit fail "残留进程" "$RESID 个相关进程在跑" "./tools/safe_stop.sh 后再上机；同一 CAN 口两个驱动会互相抢帧"
fi

if [ -f "$WS/tools/domain.env" ]; then
  DOM_FILE="$(sed -n 's/.*ROS_DOMAIN_ID[=" ]*\([0-9]\{1,3\}\).*/\1/p' "$WS/tools/domain.env" | head -1)"
  DOM_ENV="${ROS_DOMAIN_ID:-<未设>}"
  if [ -n "$DOM_FILE" ] && [ "$DOM_FILE" != "0" ]; then
    if [ "$DOM_FILE" = "$DOM_ENV" ]; then
      emit pass "DDS 域号" "ROS_DOMAIN_ID=$DOM_FILE（与其他组隔离）"
    else
      emit warn "DDS 域号" "domain.env=$DOM_FILE 但当前环境=$DOM_ENV" \
        "新开终端会自动生效；当前终端执行 source tools/env.sh"
    fi
  else
    emit warn "DDS 域号" "domain.env 未设或为 0" "多组同网时用 ./tools/select_domain.sh <组号> 隔离"
  fi
else
  emit warn "DDS 域号" "没有 tools/domain.env" "./tools/select_domain.sh <组号>"
fi

RT="$(ulimit -r 2>/dev/null || echo 0)"
case "$RT" in
  ''|*[!0-9]*) RT_N=9999 ;;   # unlimited 之类
  *)           RT_N="$RT" ;;
esac
if [ "$RT_N" -ge 40 ]; then
  emit pass "实时优先级上限" "ulimit -r = $RT（可申请 RT 调度）"
else
  emit warn "实时优先级上限" "ulimit -r = ${RT:-0}（控制环只能走普通调度，抖动更大）" \
    "日志里 'Could not enable FIFO RT scheduling' 就是它；真机跑高速轨迹前建议配 rtprio 限制"
fi

SHM="$(ls /dev/shm 2>/dev/null | grep -c '^fastrtps\|^sem.fastrtps\|^fast_datasharing' || true)"
if [ "${SHM:-0}" -gt 0 ] && [ "$RESID" -eq 0 ]; then
  emit warn "/dev/shm 残留" "$SHM 个 FastDDS 段（上次异常退出）" "./tools/cleanup_ros_processes.sh --all 清理"
else
  emit pass "/dev/shm" "无残留 FastDDS 段"
fi

# =============================================================================
if [ "$DO_SCAN" -eq 1 ] && [ "${MOCK:-0}" -eq 0 ]; then
section "7/7 电机扫描（会向总线发发现帧，不使能）"
  if [ "${#UP_IFACES[@]}" -eq 0 ]; then
    emit fail "电机扫描" "没有 UP 的 CAN 口，跳过" "先 sudo tools/can_up.sh apply"
  elif ! ros2 pkg prefix lite_driver >/dev/null 2>&1; then
    emit fail "电机扫描" "找不到 lite_driver" "./tools/build.sh"
  else
    for ifc in "${UP_IFACES[@]}"; do
      want_ids="$IDS_L"; [ "$ifc" = "$CAN_R" ] && want_ids="$IDS_R"
      out="$(timeout 30 ros2 run lite_driver robstride_discover --iface "$ifc" 2>&1)"
      n="$(printf '%s\n' "$out" | sed -n 's/.*found *: *\([0-9][0-9]*\) actuator.*/\1/p' | head -1)"
      got="$(printf '%s\n' "$out" | sed -n 's/^ *id=\([0-9][0-9]*\).*/\1/p' | sort -n | paste -sd, -)"
      exp_n="$(printf '%s' "$want_ids" | wc -w)"
      if [ -z "$n" ]; then
        emit fail "$ifc 扫描" "无输出/超时" "接口没起来或适配器不在总线上"
      elif [ "$n" -eq 0 ]; then
        emit fail "$ifc 扫描" "found: 0（没有电机应答）" \
          "查：机械臂上电？CANH-CANL 是否接反？终端电阻 120Ω？波特率 1M？"
      else
        miss="$(/usr/bin/python3 - "$want_ids" "$got" <<'PY'
import sys
want = set(sys.argv[1].split()); got = set(x for x in sys.argv[2].split(',') if x)
print(','.join(sorted(want - got, key=int)))
PY
)"
        if [ -n "$miss" ]; then
          emit fail "$ifc 扫描" "发现 $n 个（ids $got），缺 $miss" \
            "缺的电机没上电 / id 未按标定设置 / 该关节未接线"
        else
          emit pass "$ifc 扫描" "发现 $n 个，id 与标定一致（$exp_n/$exp_n）"
        fi
      fi
    done
  fi
else
  [ "$JSON" -eq 0 ] && printf '\n%s7/7 电机扫描：已跳过（加 --scan 开启，需要 CAN 已拉起）%s\n' "$C_D" "$C_0"
fi

# =============================================================================
# 汇总
# =============================================================================
if [ "$JSON" -eq 1 ]; then
  printf '{"pass":%d,"warn":%d,"fail":%d,"issues":[%s]}\n' \
    "$N_PASS" "$N_WARN" "$N_FAIL" "$(IFS=,; printf '%s' "${JSON_ROWS[*]:-}")"
else
  printf '\n%s──────── 汇总 ────────%s\n' "$C_B" "$C_0"
  printf '  通过 %d   警告 %d   失败 %d\n' "$N_PASS" "$N_WARN" "$N_FAIL"
  if [ "${#ISSUES[@]}" -gt 0 ]; then
    printf '\n%s需要处理：%s\n' "$C_B" "$C_0"
    i=0
    for it in "${ISSUES[@]}"; do
      IFS='|' read -r lvl item detail hint <<< "$it"
      i=$((i+1))
      tag="${C_Y}警告${C_0}"; [ "$lvl" = "fail" ] && tag="${C_R}必须${C_0}"
      printf '  %d. [%s] %s —— %s\n' "$i" "$tag" "$item" "$detail"
      [ -n "$hint" ] && printf '     %s→ %s%s\n' "$C_D" "$hint" "$C_0"
    done
  fi
  if [ "$N_FAIL" -eq 0 ]; then
    if [ "${MOCK:-0}" -eq 1 ]; then
      printf '\n%s✓ 软件侧预检通过（mock：未验硬件）：%s\n  ./tools/hw-bringup.sh --mock --yes\n' "$C_G" "$C_0"
    else
      printf '\n%s✓ 预检通过，可以进入实机流程：%s\n  ./tools/hw-bringup.sh --mode %s\n' "$C_G" "$C_0" "$MODE"
    fi
  else
    printf '\n%s✗ %d 项阻塞，处理后再跑一次本脚本%s\n' "$C_R" "$N_FAIL" "$C_0"
  fi
fi

[ "$N_FAIL" -gt 120 ] && exit 120
exit "$N_FAIL"
