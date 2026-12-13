#!/usr/bin/env bash
# =============================================================================
# ros2-bootstrap.sh —— 一条命令配好 ROS 2 Jazzy + 本工作区（面向 Ubuntu 24.04 noble）
# =============================================================================
# 这个脚本只负责"把仓库自带的安装器喂到位"，不重复实现它们：
#   ① 系统层：apt 源 / ROS 2 apt 仓库 / 签名密钥（本机已预置，绕开 GitHub 不可达）
#   ② 仓库层：调用官方 ./tools/install_deps.sh（rosdep 44 包 + 7 个补充包）
#   ③ 兼容层：./tools/setup_pinocchio_compat.sh（4.0.0 SONAME 修正）
#   ④ 构建层：./tools/build.sh + ./tools/check_build.sh
#   ⑤ 组态：./tools/select_domain.sh（指定 --domain 时）
#
# 用法（**不要加 sudo**，脚本会自己按需提权）：
#   ./tools/ros2-bootstrap.sh                  # 全流程
#   ./tools/ros2-bootstrap.sh --domain 13      # 全流程 + 直接写入组域号
#   ./tools/ros2-bootstrap.sh --ros-only       # 只装 ROS 2 与系统依赖，不编译
#   ./tools/ros2-bootstrap.sh --skip-build     # 装依赖 + 兼容层，跳过编译
#   ./tools/ros2-bootstrap.sh --dry-run        # 只打印将执行的动作，不改系统
#   ./tools/ros2-bootstrap.sh --verify         # 只读体检（等价于 ./tools/ros2-verify.sh）
#
# 设计约束：
#   · 全程以**你自己的账户**运行，只有 apt/写 /etc 这些动作走 sudo ——
#     这样 rosdep 缓存落在 ~/.ros 而不是 /root/.ros（后者是最常见的"装完却用不了"）
#   · 密钥、镜像、Release 签名都做真实验证，验证不过就停，不会"装一半再说"
#   · 不删除任何现有文件；只在 /etc/apt/sources.list.d 增加 ros2.list
# =============================================================================
set -euo pipefail

WORKSPACE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CODENAME=noble
ROS_SETUP=/opt/ros/jazzy/setup.bash
KEYRING=/usr/share/keyrings/ros-archive-keyring.gpg
ROSLIST=/etc/apt/sources.list.d/ros2.list
KEY_SRC="$WORKSPACE/tools/keyrings/ros-archive-keyring.gpg"
TMP=$(mktemp -d)
LOG=/tmp/ros2-bootstrap-$(date +%Y%m%d-%H%M%S).log

MODE=full
DOMAIN=""
DRY=0

for a in "$@"; do
  case "$a" in
    --ros-only)    MODE=ros ;;
    --skip-build)  MODE=nobuild ;;
    --dry-run)     DRY=1 ;;
    --verify)      exec "$WORKSPACE/tools/ros2-verify.sh" ;;
    --domain)      DOMAIN="__NEXT__" ;;
    -h|--help)     sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) if [[ $DOMAIN == "__NEXT__" ]]; then DOMAIN="$a"; else echo "未知参数: $a" >&2; exit 2; fi ;;
  esac
done

log()  { printf '%s\n' "$*" | tee -a "$LOG"; }
step() { printf '\n\033[1m== %s ==\033[0m\n' "$*" | tee -a "$LOG"; }
info() { printf '   %s\n' "$*" | tee -a "$LOG"; }
run()  { if (( DRY )); then printf '   [dry-run] %s\n' "$*" | tee -a "$LOG"; else eval "$@" 2>&1 | tee -a "$LOG"; fi; }
die()  { printf '\n\033[31m[停止]\033[0m %s\n' "$*" | tee -a "$LOG" >&2; exit 1; }

printf '日志：%s\n' "$LOG"

# ---------------------------------------------------------------------------
step "0/6 前置检查"
# ---------------------------------------------------------------------------
if (( EUID == 0 )); then
  die "请用你自己的账户运行（不要 sudo）。
     原因：以 root 跑会让 rosdep 缓存落到 /root/.ros，之后普通用户反而找不到。
     正确用法：./tools/ros2-bootstrap.sh"
fi

[[ -f /etc/os-release ]] || die "读不到 /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
[[ ${VERSION_CODENAME:-} == "$CODENAME" ]] || die "本脚本只支持 Ubuntu 24.04 (noble)，当前：${PRETTY_NAME:-未知}"
[[ $(uname -m) == x86_64 ]] || die "本包只支持 x86_64，当前：$(uname -m)"
[[ -d $WORKSPACE/lite_ws/src ]] || die "工作区结构不对：$WORKSPACE/lite_ws/src 不存在"

PYV=$(/usr/bin/python3 -V 2>&1 | awk '{print $2}')
case "$PYV" in
  3.12.*) info "系统 Python $PYV ✓" ;;
  *) die "系统 Python 需为 3.12，当前 $PYV（本包禁止使用 conda）" ;;
esac

AVAIL_GB=$(df -Pk / | awk 'NR==2{print int($4/1024/1024)}')
(( AVAIL_GB >= 8 )) || die "根分区可用 ${AVAIL_GB}G，至少需要 8G（ROS 桌面版 + 依赖约 4G）"
info "根分区可用 ${AVAIL_GB}G ✓"

if [[ -f $ROS_SETUP ]]; then
  info "已检测到 ROS 2 Jazzy，跳过系统安装阶段"
  HAVE_ROS=1
else
  info "未安装 ROS 2 Jazzy，将先配置 apt 仓库"
  HAVE_ROS=0
fi

(( DRY )) && info "dry-run 模式：不会修改系统"

# ---------------------------------------------------------------------------
step "1/6 取得管理员权限（只需输入一次密码）"
# ---------------------------------------------------------------------------
if (( DRY )); then
  info "[dry-run] 跳过 sudo"
  SUDO="echo [dry-run] sudo"
elif (( HAVE_ROS == 0 )); then
  if ! sudo -v; then
    die "无法取得管理员权限。
     若报 'no new privileges'：说明当前 shell 处于受限容器中，
     请在**你自己的终端**里重新执行本脚本，而不是在沙箱/受限会话中运行。"
  fi
  SUDO=sudo
  ( while true; do sudo -n true 2>/dev/null || exit; sleep 50; done ) &
  KEEPALIVE=$!
  # shellcheck disable=SC2064
  trap "kill $KEEPALIVE 2>/dev/null || true" EXIT
  info "sudo 凭证已缓存 ✓"
else
  SUDO="echo [跳过]"
fi

# ---------------------------------------------------------------------------
step "2/6 安装基础工具（curl / gnupg / ca-certificates）"
# ---------------------------------------------------------------------------
if (( HAVE_ROS == 0 )); then
  $SUDO apt-get update -qq || die "apt-get update 失败 —— 先确认 Ubuntu 源可用（当前：$( . /etc/os-release; echo "${PRETTY_NAME}" )）"
  $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates gnupg || die "安装 curl/gnupg 失败"
  info "基础工具就绪 ✓"
fi

# ---------------------------------------------------------------------------
step "3/6 配置 ROS 2 apt 仓库（密钥已预置，无需访问 GitHub）"
# ---------------------------------------------------------------------------
mirror_ok() {
  local m=$1 r="$TMP/Release" g="$TMP/Release.gpg"
  curl -fsS --max-time 20 -o "$r" "$m/dists/$CODENAME/Release" 2>/dev/null || return 1
  curl -fsS --max-time 20 -o "$g" "$m/dists/$CODENAME/Release.gpg" 2>/dev/null || return 1
  gpgv --keyring "$TMP/ros.gpg" "$g" "$r" >/dev/null 2>&1
}

if (( HAVE_ROS == 0 || DRY )); then
  # 3.1 准备可信 keyring：优先用随包预置的（已续期到 2030-06-01）
  if [[ -s $KEY_SRC ]]; then
    cp -f "$KEY_SRC" "$TMP/ros.gpg"
    info "使用预置密钥：tools/keyrings/ros-archive-keyring.gpg"
  else
    info "预置密钥缺失，从公钥服务器获取"
    curl -fsS --max-time 30 \
      "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0xF42ED6FBAB17C654" \
      -o "$TMP/ros.asc" || die "公钥服务器不可达，且本机没有预置密钥"
    gpg --dearmor < "$TMP/ros.asc" > "$TMP/ros.gpg" 2>/dev/null || die "密钥转换失败"
  fi
  # 3.2 校验密钥本身是否过期
  if ! gpg --show-keys --with-colons "$TMP/ros.gpg" 2>/dev/null | awk -F: '/^pub/{print $7}' | head -1 | grep -qE '[0-9]+' ; then
    die "keyring 无有效公钥，键文件可能损坏"
  fi
  EXP=$(gpg --show-keys --with-colons "$TMP/ros.gpg" 2>/dev/null | awk -F: '/^pub/{print $7; exit}')
  if [[ $EXP == 0 ]]; then
    info "密钥有效期：永不过期"
  else
    (( EXP > $(date +%s) )) || die "密钥已过期（到期 $(date -d @"$EXP" +%F)）—— 需要更新密钥后再装"
    info "密钥有效期至 $(date -d @"$EXP" +%F) ✓"
  fi

  # 3.3 选一个"签名能被这把密钥验证通过"的镜像
  MIRROR=""
  for cand in \
    "https://mirrors.ustc.edu.cn/ros2/ubuntu" \
    "https://mirrors.tuna.tsinghua.edu.cn/ros2/ubuntu" \
    "https://mirrors.aliyun.com/ros2/ubuntu" \
    "http://packages.ros.org/ros2/ubuntu"; do
    if (( DRY )); then info "[dry-run] 尝试镜像 $cand"; continue; fi
    if mirror_ok "$cand"; then MIRROR=$cand; info "镜像可用且签名验证通过：$cand"; break; fi
    info "跳过（不可达或签名不符）：$cand"
  done
  (( DRY )) && MIRROR="https://mirrors.ustc.edu.cn/ros2/ubuntu"
  [[ -n $MIRROR ]] || die "所有 ROS 镜像都不可用 —— 检查网络/DNS/代理后重试"

  # 3.4 落盘 keyring 与源
  if (( DRY )); then
    info "[dry-run] 将写入 $KEYRING 与 $ROSLIST"
  else
    $SUDO install -m 0644 "$TMP/ros.gpg" "$KEYRING"
    printf 'deb [arch=amd64 signed-by=%s] %s %s main\n' "$KEYRING" "$MIRROR" "$CODENAME" | $SUDO tee "$ROSLIST" >/dev/null
    info "已写入 $ROSLIST"
    # 3.5 用 apt 自己验证一次，失败立即停
    if ! $SUDO apt-get update -qq 2>&1 | tee -a "$LOG"; then
      die "apt-get update 失败。若看到 EXPKEYSIG/NO_PUBKEY，说明签名密钥与源不匹配。
     排查：sudo apt-get update 2>&1 | grep -Ei 'expkey|nopubkey|signature'
     修复：删掉 $ROSLIST 与 $KEYRING 后重跑本脚本。"
    fi
    info "apt 索引更新通过 ✓"
  fi
fi

# ---------------------------------------------------------------------------
step "4/6 安装 ROS 2 Jazzy（ros-jazzy-desktop + ros-dev-tools，约 1.5 GB）"
# ---------------------------------------------------------------------------
if (( HAVE_ROS == 0 )); then
  if (( DRY )); then
    info "[dry-run] sudo apt-get install ros-jazzy-desktop ros-dev-tools"
  else
    $SUDO env DEBIAN_FRONTEND=noninteractive apt-get install -y ros-jazzy-desktop ros-dev-tools \
      || die "ROS 安装失败（见 $LOG）"
    [[ -f $ROS_SETUP ]] || die "装完但 $ROS_SETUP 仍不存在，安装不完整"
    info "ROS 2 Jazzy 安装完成 ✓"
  fi
else
  info "已安装，跳过"
fi

# ---------------------------------------------------------------------------
step "5/6 仓库依赖 + pinocchio 兼容层"
# ---------------------------------------------------------------------------
# 官方脚本自己会算 SUDO：sudo 凭证已缓存时它走 sudo，rosdep update 以你的账户执行
if (( DRY )); then
  info "[dry-run] $WORKSPACE/tools/install_deps.sh --install-ros"
  info "[dry-run] $WORKSPACE/tools/setup_pinocchio_compat.sh"
else
  ( cd "$WORKSPACE" && ./tools/install_deps.sh --install-ros ) || die "install_deps.sh 失败（见 $LOG）"
  if [[ -x $WORKSPACE/tools/setup_pinocchio_compat.sh ]]; then
    ( cd "$WORKSPACE" && ./tools/setup_pinocchio_compat.sh ) || info "pinocchio 兼容层有告警，构建后再验证一次"
  fi
fi

# ---------------------------------------------------------------------------
step "6/6 构建与组态"
# ---------------------------------------------------------------------------
if [[ -n $DOMAIN ]]; then
  if (( DRY )); then
    info "[dry-run] ./tools/select_domain.sh $DOMAIN"
  else
    ( cd "$WORKSPACE" && ./tools/select_domain.sh "$DOMAIN" ) || die "域号写入失败（组号 1-10 或域号 0-101）"
  fi
else
  info "未指定 --domain，跳过（可稍后运行 ./tools/select_domain.sh <组号>）"
fi

if [[ $MODE == full ]]; then
  if (( DRY )); then
    info "[dry-run] ./tools/build.sh && ./tools/check_build.sh"
  else
    ( cd "$WORKSPACE" && ./tools/build.sh ) || die "colcon build 失败（见 $LOG）"
    ( cd "$WORKSPACE" && ./tools/check_build.sh ) || die "check_build 未通过（见 $LOG）"
  fi
elif [[ $MODE == nobuild ]]; then
  info "已按 --skip-build 跳过编译"
fi

# ---------------------------------------------------------------------------
step "验收"
# ---------------------------------------------------------------------------
if (( DRY )); then
  info "[dry-run] 不执行体检"
else
  ( cd "$WORKSPACE" && ./tools/ros2-verify.sh ) || true
fi

printf '\n完成。日志：%s\n' "$LOG"
printf '下一步：source %s/tools/env.sh 后按工作流进入阶段 2（模拟硬件）。\n' "$WORKSPACE"
