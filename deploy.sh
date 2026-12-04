#!/usr/bin/env bash
# =============================================================================
#  deploy.sh — VPS 初始化与 Dokploy 部署脚本
#  支持系统：Debian / Ubuntu
#
#  内容：
#    1. 系统检测与更新
#    2. 防火墙：云防火墙 / UFW / 两者同时使用
#    3. SSH：端口设置；密钥登录（验证后关闭密码登录）或 root 密码登录
#    4. Fail2Ban（按登录方式采用不同配置）
#    5. 自动安全更新；云防火墙模式下使用 KVM 宿主机时钟同步时间
#    6. 安装 Dokploy
#
#  用法（root）：bash deploy.sh
#  不支持 curl ... | bash 方式执行（交互输入需要终端）。
# =============================================================================

set -euo pipefail
trap 'echo -e "\n\033[0;31m[错误]\033[0m 脚本在第 ${LINENO} 行异常退出，命令：${BASH_COMMAND}" >&2' ERR

# ============================ 固定配置（不交互）=============================
# Fail2Ban 白名单 IP，多个 IP 用空格分隔
F2B_WHITELIST=""
# 密码登录可用期间的 Fail2Ban 严格配置：maxretry findtime bantime maxtime
F2B_STRICT=(3 1h 1d 4w)
# ============================================================================

# ----------------------------- 输出格式 ---------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'

info()  { echo -e "${BLUE}[信息]${NC} $*"; }
ok()    { echo -e "${GREEN}[完成]${NC} $*"; }
warn()  { echo -e "${YELLOW}[注意]${NC} $*"; }
err()   { echo -e "${RED}[错误]${NC} $*" >&2; }
step()  { echo -e "\n${BOLD}${BLUE}==> $*${NC}"; }
die()   { err "$*"; exit 1; }
# 输出一行供复制执行的命令（原样输出）
cmd()   { printf '      %s\n' "$1"; }

# 读取输入（带默认值）。用法：ask "提示" "默认值" 变量名
ask() {
  local prompt="$1" default="$2" __var="$3" reply
  read -rp "$(echo -e "${BOLD}?${NC} ${prompt} [默认: ${default}]: ")" reply </dev/tty || true
  printf -v "$__var" '%s' "${reply:-$default}"
}

# 是/否选择，返回 0 表示是。用法：ask_yn "提示" Y|N
ask_yn() {
  local prompt="$1" default="$2" reply hint
  if [[ "$default" == "Y" ]]; then hint="Y/n"; else hint="y/N"; fi
  read -rp "$(echo -e "${BOLD}?${NC} ${prompt} [${hint}]: ")" reply </dev/tty || true
  reply="${reply:-$default}"
  [[ "$reply" =~ ^[Yy]$ ]]
}

# Fail2Ban 时间格式转中文，例如 1h → 1 小时
human_time() {
  local v="$1" n="${1%[smhdw]}" u="${1: -1}"
  case "$u" in
    s) echo "${n} 秒" ;; m) echo "${n} 分钟" ;; h) echo "${n} 小时" ;;
    d) echo "${n} 天" ;; w) echo "${n} 周" ;; *) echo "${v} 秒" ;;
  esac
}

# TCP 端口是否处于监听状态
port_listening() { [[ -n "$(ss -ltnH "sport = :$1" 2>/dev/null)" ]]; }

# sshd 配置中的全部端口（Port 可重复出现，sshd 会同时监听）
sshd_ports() { { sshd -T 2>/dev/null || true; } | awk '/^port /{print $2}' | sort -un | xargs; }

# 查找 KVM 虚拟 PTP 时钟设备（读取宿主机时间，不使用网络端口）
find_kvm_ptp() {
  local d
  for d in /sys/class/ptp/ptp*; do
    [[ -r "$d/clock_name" && -e "/dev/${d##*/}" ]] || continue
    if [[ "$(cat "$d/clock_name")" == *KVM* ]]; then
      echo "/dev/${d##*/}"
      return 0
    fi
  done
  return 1
}

LOG_FILE="/var/log/deploy-$(date +%Y%m%d-%H%M%S).log"

# ----------------------------- 前置检查 ---------------------------------------
[[ $EUID -eq 0 ]] || die "请使用 root 执行：bash deploy.sh"
[[ -e /dev/tty ]] || die "未检测到交互终端。请将脚本保存到服务器后执行：bash deploy.sh"
[[ -r /etc/os-release ]] || die "无法识别操作系统"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
OS_VER="${VERSION_ID:-unknown}"

clear || true
echo -e "${BOLD}"
echo "=============================================================="
echo "   VPS 初始化 + Dokploy 部署"
echo "=============================================================="
echo -e "${NC}"

# ----------------------------- 系统检测 ---------------------------------------
# Dokploy 测试系统列表依据 Dokploy 文档（2026 年 12 月）
step "系统检测"
echo "  当前系统：${PRETTY_NAME:-未知}"
echo "  Dokploy 测试系统：Ubuntu 24.04 / 23.10 / 22.04 / 20.04 / 18.04，Debian 12 / 11 / 10"
echo -e "  推荐系统：${BOLD}Ubuntu 24.04 LTS${NC}"
echo

OS_OK=true
case "$OS_ID" in
  ubuntu)
    case "$OS_VER" in
      24.04) ok "Ubuntu 24.04 LTS：推荐版本" ;;
      22.04) ok "Ubuntu 22.04 LTS：受支持，标准维护至 2027 年 4 月" ;;
      26.04) warn "Ubuntu 26.04 LTS：未列入 Dokploy 测试系统，可能存在兼容性问题"; OS_OK=false ;;
      23.10) warn "Ubuntu 23.10：已停止维护"; OS_OK=false ;;
      20.04|18.04) warn "Ubuntu ${OS_VER}：标准维护已结束"; OS_OK=false ;;
      *) warn "Ubuntu ${OS_VER}：未列入 Dokploy 测试系统，可能存在兼容性问题"; OS_OK=false ;;
    esac
    ;;
  debian)
    case "$OS_VER" in
      12) ok "Debian 12：受支持，常规安全支持已结束，LTS 维护至 2028 年 6 月" ;;
      13) warn "Debian 13：未列入 Dokploy 测试系统，可能存在兼容性问题"; OS_OK=false ;;
      11|10) warn "Debian ${OS_VER}：已停止维护"; OS_OK=false ;;
      *) warn "Debian ${OS_VER}：未列入 Dokploy 测试系统，可能存在兼容性问题"; OS_OK=false ;;
    esac
    ;;
  *)
    die "仅支持 Debian / Ubuntu，当前系统：${PRETTY_NAME:-未知}"
    ;;
esac

if [[ "$OS_OK" != true ]]; then
  echo "  建议在服务商控制台中重装为 Ubuntu 24.04 LTS。"
  ask_yn "是否在当前系统上继续？" N || exit 1
fi

# sshd -T / sshd -t 需要此目录
mkdir -p /run/sshd
# 当前 SSH 端口，用于配置失败时回退
ORIG_SSH_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | head -n1 || true)"
ORIG_SSH_PORT="${ORIG_SSH_PORT:-22}"

# 当前会话的客户端 IP：密钥登录测试期间临时加入 Fail2Ban 白名单
CLIENT_IP="${SSH_CONNECTION:-}"
CLIENT_IP="${CLIENT_IP%% *}"
[[ "$CLIENT_IP" =~ ^[0-9a-fA-F.:]+$ ]] || CLIENT_IP=""

# 服务器公网 IPv4（用于默认本地名称和登录命令）
SERVER_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' || true)"
[[ -n "$SERVER_IP" ]] || SERVER_IP="$(hostname -I | awk '{print $1}')"

# 本地 known_hosts 中的主机记录名：22 端口为 IP，其他端口为 [IP]:端口
known_host_ref() {
  if [[ "$1" == "22" ]]; then echo "${SERVER_IP}"; else echo "[${SERVER_IP}]:$1"; fi
}

echo
echo "共 4 项设置，按 Enter 使用默认值。确认配置摘要之前不会修改系统。"

# ----------------------------- 交互设置 ---------------------------------------
step "1/4 防火墙"
echo "  1) 云防火墙（推荐）：服务商控制台中的防火墙 / 安全组，Docker 无法绕过"
echo "  2) UFW：适用于服务商不提供云防火墙的情况，另行拦截 Docker 发布的 3000 端口"
echo "  3) 云防火墙 + UFW：修改端口时需同时修改两处"
while true; do
  ask "请选择" "1" FW_MODE
  case "$FW_MODE" in
    1) USE_CLOUD_FW=true;  USE_UFW=false; break ;;
    2) USE_CLOUD_FW=false; USE_UFW=true;  break ;;
    3) USE_CLOUD_FW=true;  USE_UFW=true;  break ;;
    *) warn "无效选项：$FW_MODE" ;;
  esac
done

step "2/4 SSH 端口"
echo "  使用非 22 端口可减少自动化扫描，建议范围 10000–65000。"
ask "SSH 端口" "$ORIG_SSH_PORT" SSH_PORT
if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
  die "无效端口：$SSH_PORT"
fi
if [[ "$SSH_PORT" =~ ^(80|443|3000|2377|7946|4789)$ ]]; then
  die "端口 $SSH_PORT 为 Dokploy / Docker 保留端口"
fi

# 读取并校验粘贴的公钥
read_pubkey() {
  local tmp
  while true; do
    read -rp "$(echo -e "${BOLD}?${NC} 粘贴公钥（单行）: ")" USER_PUBKEY </dev/tty || true
    USER_PUBKEY="$(printf '%s' "$USER_PUBKEY" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    if [[ -z "$USER_PUBKEY" ]]; then
      warn "未输入公钥"
      continue
    fi
    if [[ "$USER_PUBKEY" == *"PRIVATE KEY"* ]]; then
      warn "输入内容为私钥，请粘贴 .pub 文件中的公钥"
      continue
    fi
    tmp="$(mktemp)"
    printf '%s\n' "$USER_PUBKEY" > "$tmp"
    if ssh-keygen -l -f "$tmp" >/dev/null 2>&1; then
      KEY_FP="$(ssh-keygen -l -f "$tmp" | awk '{print $2}')"
      USER_PUBKEY_DESC="$(ssh-keygen -l -f "$tmp" | awk '{print $2, $NF}')"
      rm -f "$tmp"
      break
    fi
    rm -f "$tmp"
    warn "公钥格式无效（示例：ssh-ed25519 AAAA... comment）"
  done
  # 按密钥类型推测本地私钥的默认文件名，用于生成登录命令
  case "$(awk '{print $1}' <<<"$USER_PUBKEY")" in
    ssh-rsa)                    LOCAL_KEY_FILE="id_rsa" ;;
    ecdsa-sha2-*)               LOCAL_KEY_FILE="id_ecdsa" ;;
    sk-ssh-ed25519@openssh.com) LOCAL_KEY_FILE="id_ed25519_sk" ;;
    sk-ecdsa-sha2-*)            LOCAL_KEY_FILE="id_ecdsa_sk" ;;
    *)                          LOCAL_KEY_FILE="id_ed25519" ;;
  esac
}

step "3/4 SSH 登录方式"
echo "  1) 密钥登录（推荐）：验证密钥可用后关闭密码登录"
echo "  2) 密码登录：保留 root 密码登录，由 Fail2Ban 限制尝试次数"
while true; do
  ask "请选择" "1" LOGIN_MODE
  case "$LOGIN_MODE" in
    1) USE_KEY=true;  break ;;
    2) USE_KEY=false; break ;;
    *) warn "无效选项：$LOGIN_MODE" ;;
  esac
done

GEN_KEY=false
USER_PUBKEY=""
USER_PUBKEY_DESC=""
KEY_FP=""
LOCAL_KEY_FILE=""
SSH_ALIAS=""
if [[ "$USE_KEY" == true ]]; then
  echo
  echo "  密钥来源："
  echo "    1) 服务器生成（推荐）：部署过程中提供私钥下载命令"
  echo "    2) 已有密钥：粘贴公钥（.pub 文件内容，以 ssh-ed25519、ssh-rsa 等开头）"
  while true; do
    ask "请选择" "1" KEY_SOURCE
    case "$KEY_SOURCE" in
      1) GEN_KEY=true;  break ;;
      2) GEN_KEY=false; break ;;
      *) warn "无效选项：$KEY_SOURCE" ;;
    esac
  done
  if [[ "$GEN_KEY" == false ]]; then
    read_pubkey
    ok "公钥有效：${USER_PUBKEY_DESC}"
  fi

  # 本地名称：用作 SSH 别名；服务器生成密钥时，私钥文件名为 <名称>-ed25519。
  # 默认取服务器 IP（如 188_68_32_173），部署多台服务器时不会重名
  DEFAULT_NAME="$(printf '%s' "$SERVER_IP" | tr -c 'A-Za-z0-9' '_')"
  [[ -n "$DEFAULT_NAME" ]] || DEFAULT_NAME="server"
  if [[ "$GEN_KEY" == true ]]; then
    NAME_LABEL="本地名称（用于 SSH 别名与私钥文件名）"
  else
    NAME_LABEL="本地名称（用于 SSH 别名）"
  fi
  while true; do
    ask "$NAME_LABEL" "$DEFAULT_NAME" SSH_ALIAS
    [[ "$SSH_ALIAS" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] && break
    warn "名称仅限字母、数字、.、_、-，且须以字母或数字开头"
  done
  if [[ "$GEN_KEY" == true ]]; then
    LOCAL_KEY_FILE="${SSH_ALIAS}-ed25519"
  fi
  echo
  echo "  - 密钥登录验证成功前，密码登录保持可用。"
  echo "  - 关闭密码登录后，root 密码仍用于服务商控制台的 VNC 登录。"
fi

step "4/4 Fail2Ban"
if [[ "$USE_KEY" == true ]]; then
  F2B_MAXRETRY=5
  F2B_FINDTIME="10m"
  F2B_BANTIME="1h"
  F2B_MAXTIME="1w"
  echo "  默认配置（密钥登录，用于拦截扫描）："
else
  F2B_MAXRETRY="${F2B_STRICT[0]}"
  F2B_FINDTIME="${F2B_STRICT[1]}"
  F2B_BANTIME="${F2B_STRICT[2]}"
  F2B_MAXTIME="${F2B_STRICT[3]}"
  echo "  默认配置（密码登录，用于防止暴力破解）："
fi
echo "    - $(human_time "$F2B_FINDTIME")内认证失败 ${F2B_MAXRETRY} 次，封禁 IP $(human_time "$F2B_BANTIME")"
echo "    - 重复违规时封禁时长翻倍，最长 $(human_time "$F2B_MAXTIME")"
if [[ "$USE_KEY" == true ]]; then
  echo "    - 密码登录关闭前，临时使用严格配置"
fi
if ! ask_yn "使用默认配置？" Y; then
  ask "maxretry（失败次数）" "$F2B_MAXRETRY" F2B_MAXRETRY
  ask "findtime（统计时间窗，单位 s/m/h/d/w）" "$F2B_FINDTIME" F2B_FINDTIME
  ask "bantime（封禁时长，单位 s/m/h/d/w）" "$F2B_BANTIME" F2B_BANTIME
  [[ "$F2B_MAXRETRY" =~ ^[1-9][0-9]*$ ]] || die "无效的 maxretry：$F2B_MAXRETRY"
  [[ "$F2B_FINDTIME" =~ ^[0-9]+[smhdw]?$ ]] || die "无效的 findtime：$F2B_FINDTIME"
  [[ "$F2B_BANTIME"  =~ ^[0-9]+[smhdw]?$ ]] || die "无效的 bantime：$F2B_BANTIME"
fi

# ----------------------------- 云防火墙规则 -----------------------------------
print_cloud_rules() {
  local fmt='  %-3s %-12s %-10s %-9s %-10s %s\n'
  echo -e "${BOLD}  云防火墙入站规则：${NC}"
  echo
  # shellcheck disable=SC2059
  printf "$fmt" "#" "Description" "Direction" "Protocol" "Port" "级别"
  echo "  ------------------------------------------------------------"
  # shellcheck disable=SC2059
  {
  printf "$fmt" "1" "SSH"     "Inbound" "TCP" "$SSH_PORT" "必需"
  printf "$fmt" "2" "HTTP"    "Inbound" "TCP" "80"        "必需"
  printf "$fmt" "3" "HTTPS"   "Inbound" "TCP" "443"       "必需"
  printf "$fmt" "4" "HTTP3"   "Inbound" "UDP" "443"       "可选"
  if [[ "$SSH_PORT" != "$ORIG_SSH_PORT" ]]; then
  printf "$fmt" "5" "SSH-old" "Inbound" "TCP" "$ORIG_SSH_PORT" "临时（新端口验证后删除）"
  fi
  }
  echo
  echo "  - 来源 0.0.0.0/0 与 ::/0，动作 Allow；其余入站拒绝，出站全部放行"
  echo "  - 无需开放：TCP 3000、UDP 123（NTP）、ICMP"
  echo "  - 规则须应用到本服务器并处于启用状态"
}

# ----------------------------- 配置摘要 ---------------------------------------
echo
echo -e "${BOLD}==================== 配置摘要 ====================${NC}"
echo "  系统         : ${PRETTY_NAME}"
echo "  系统更新     : 升级全部软件包，开启自动安全更新"
case "$FW_MODE" in
  1) echo "  防火墙       : 云防火墙（规则见下表）" ;;
  2) echo "  防火墙       : UFW（放行 ${SSH_PORT}/tcp、80/tcp、443/tcp，拦截公网访问 3000/tcp）" ;;
  3) echo "  防火墙       : 云防火墙 + UFW（放行 ${SSH_PORT}/tcp、80/tcp、443/tcp，拦截公网访问 3000/tcp）" ;;
esac
if [[ "$SSH_PORT" == "$ORIG_SSH_PORT" ]]; then
  echo "  SSH 端口     : ${SSH_PORT}"
else
  echo "  SSH 端口     : ${ORIG_SSH_PORT} → ${SSH_PORT}"
fi
if [[ "$USE_KEY" == true ]]; then
  if [[ "$GEN_KEY" == true ]]; then
    echo "  SSH 登录     : 密钥登录（服务器生成密钥），验证后关闭密码登录"
  else
    echo "  SSH 登录     : 密钥登录（${USER_PUBKEY_DESC}），验证后关闭密码登录"
  fi
  if [[ "$GEN_KEY" == true ]]; then
    echo "  本地名称     : ${SSH_ALIAS}（ssh ${SSH_ALIAS}；私钥 ~/.ssh/${LOCAL_KEY_FILE}）"
  else
    echo "  本地名称     : ${SSH_ALIAS}（ssh ${SSH_ALIAS}）"
  fi
else
  echo "  SSH 登录     : root 密码登录（每次连接最多尝试 3 次）"
fi
echo "  Fail2Ban     : $(human_time "$F2B_FINDTIME")内失败 ${F2B_MAXRETRY} 次封禁 $(human_time "$F2B_BANTIME")，重复违规翻倍，最长 $(human_time "$F2B_MAXTIME")"
if [[ "$USE_KEY" == true ]]; then
  echo "                 密码登录关闭前：$(human_time "${F2B_STRICT[1]}")内失败 ${F2B_STRICT[0]} 次封禁 $(human_time "${F2B_STRICT[2]}")"
fi
if [[ -n "$F2B_WHITELIST" ]]; then
  echo "  白名单       : ${F2B_WHITELIST}"
fi
if [[ "$USE_CLOUD_FW" == true ]]; then
  echo "  时间同步     : KVM 宿主机时钟（如可用）"
fi
echo -e "${BOLD}==================================================${NC}"

# 使用云防火墙时，须在修改系统前完成配置：Dokploy 安装后，首个访问 3000 端口的用户即成为管理员
if [[ "$USE_CLOUD_FW" == true ]]; then
  echo
  print_cloud_rules
  echo
  echo -e "${RED}${BOLD}  Dokploy 安装后，首个访问 3000 端口的用户将成为管理员。云防火墙须在安装前生效。${NC}"
  if [[ "$SSH_PORT" != "$ORIG_SSH_PORT" ]]; then
    echo -e "${RED}  SSH 端口将改为 ${SSH_PORT}；云防火墙未放行该端口时，当前连接断开后将无法登录。${NC}"
  fi
  ask_yn "云防火墙是否已按上表配置并应用到本服务器？" N \
    || { info "已取消，系统未修改。"; exit 0; }
fi

echo
ask_yn "开始部署？" Y || { info "已取消，系统未修改。"; exit 0; }

# 以下输出同时写入日志
exec > >(tee -a "$LOG_FILE") 2>&1
info "日志文件：$LOG_FILE"

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

# ----------------------------- 1. 系统更新 ------------------------------------
step "系统更新"
PKGS=(curl ca-certificates fail2ban python3-systemd nftables unattended-upgrades)
if [[ "$USE_UFW" == true ]]; then
  PKGS+=(ufw)
fi
VIRT="$(systemd-detect-virt 2>/dev/null || true)"
# KVM 上安装 Guest Agent，供服务商控制台执行正常关机与一致性快照
if [[ "$VIRT" == "kvm" ]]; then
  PKGS+=(qemu-guest-agent)
fi

# 部分云防火墙会拦截 NTP 回包：KVM 上通过 ptp_kvm 读取宿主机时钟（chrony），不使用网络端口
PTP_DEV=""
if [[ "$USE_CLOUD_FW" == true && "$VIRT" == "kvm" ]]; then
  modprobe ptp_kvm 2>/dev/null || true
  PTP_DEV="$(find_kvm_ptp || true)"
  if [[ -n "$PTP_DEV" ]]; then
    PKGS+=(chrony)
  fi
fi

apt-get update
apt-get "${APT_OPTS[@]}" full-upgrade
apt-get "${APT_OPTS[@]}" install "${PKGS[@]}"
systemctl enable --now qemu-guest-agent >/dev/null 2>&1 || true
ok "系统更新完成"

if [[ -n "$PTP_DEV" ]]; then
  step "时间同步（KVM 宿主机时钟）"
  PTP_LINE="refclock PHC ${PTP_DEV} poll 2"
  echo "ptp_kvm" > /etc/modules-load.d/ptp_kvm.conf
  if grep -qE '^\s*confdir\s+/etc/chrony/conf\.d' /etc/chrony/chrony.conf 2>/dev/null; then
    mkdir -p /etc/chrony/conf.d
    printf '# 由 deploy.sh 生成：从 KVM 宿主机时钟同步时间\n%s\n' "$PTP_LINE" \
      > /etc/chrony/conf.d/ptp-kvm.conf
  elif ! grep -qF "$PTP_LINE" /etc/chrony/chrony.conf 2>/dev/null; then
    printf '\n# 由 deploy.sh 添加：从 KVM 宿主机时钟同步时间\n%s\n' "$PTP_LINE" \
      >> /etc/chrony/chrony.conf
  fi
  systemctl enable chrony >/dev/null 2>&1 || true
  if systemctl restart chrony; then
    ok "chrony 已配置为从宿主机时钟同步（${PTP_DEV}）"
  else
    warn "chrony 启动失败，查看日志：journalctl -u chrony -n 50"
  fi
fi

# ----------------------------- 2. 防火墙 --------------------------------------
# Docker 发布的端口会绕过 UFW。在 UFW 的 after.rules / after6.rules 中加入 DOCKER-USER 规则，
# 拦截公网网卡访问 3000 端口的流量。UFW 先于 Docker 加载，Docker 启动时保留 DOCKER-USER 链中
# 已有的规则，因此规则从 Docker 首次启动起即生效。SSH 隧道从本机访问 3000，不经过该链。
UFW_DOCKER_FILES=(/etc/ufw/after.rules /etc/ufw/after6.rules)

remove_docker_block() {
  local f
  for f in "${UFW_DOCKER_FILES[@]}"; do
    if [[ -f "$f" ]]; then
      sed -i '/^# BEGIN deploy.sh dokploy-3000$/,/^# END deploy.sh dokploy-3000$/d' "$f"
    fi
  done
}

add_docker_block() {
  local ext_if="$1" f
  remove_docker_block
  for f in "${UFW_DOCKER_FILES[@]}"; do
    [[ -f "$f" ]] || continue
    cat >> "$f" <<EOF
# BEGIN deploy.sh dokploy-3000
# Docker published ports bypass UFW: drop public access to the Dokploy panel (port 3000).
# The SSH tunnel reaches port 3000 from the server itself and is not affected.
*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -i ${ext_if} -p tcp -m conntrack --ctorigdstport 3000 --ctdir ORIGINAL -j DROP
COMMIT
# END deploy.sh dokploy-3000
EOF
  done
}

# 拦截规则是否已加载；FORWARD 链是否已跳转到 DOCKER-USER（Docker 安装后才有此跳转）
docker_block_loaded() {
  local rules
  rules="$(iptables -S DOCKER-USER 2>/dev/null || true)"
  grep -q -- '--ctorigdstport 3000' <<<"$rules"
}
docker_block_effective() {
  local fwd
  fwd="$(iptables -S FORWARD 2>/dev/null || true)"
  docker_block_loaded && grep -q -- '-j DOCKER-USER' <<<"$fwd"
}

DOCKER_BLOCK=false
DOCKER_BLOCK_LOST=false
if [[ "$USE_UFW" == true ]]; then
  # 须在修改 SSH 端口之前放行新端口
  step "UFW"
  ufw --force reset >/dev/null
  ufw default deny incoming
  ufw default allow outgoing
  ufw limit "${SSH_PORT}/tcp" comment 'SSH'
  if [[ "$SSH_PORT" != "$ORIG_SSH_PORT" ]]; then
    ufw allow "${ORIG_SSH_PORT}/tcp" comment 'old SSH (temporary)'
  fi
  ufw allow 80/tcp  comment 'HTTP (Traefik)'
  ufw allow 443/tcp comment 'HTTPS (Traefik)'

  BLOCK_WRITTEN=false
  EXT_IF="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}' || true)"
  if [[ -n "$EXT_IF" ]]; then
    add_docker_block "$EXT_IF"
    BLOCK_WRITTEN=true
  else
    warn "未识别到公网网卡，未添加 3000 端口拦截规则"
  fi

  if ! ufw --force enable; then
    [[ "$BLOCK_WRITTEN" == true ]] || die "UFW 启用失败"
    warn "UFW 无法加载 3000 端口拦截规则，已移除该规则后重新启用"
    remove_docker_block
    BLOCK_WRITTEN=false
    ufw --force enable
  fi
  ok "UFW 已启用"

  if [[ "$BLOCK_WRITTEN" == true ]]; then
    if docker_block_loaded; then
      DOCKER_BLOCK=true
      ok "已拦截公网访问 3000 端口（网卡 ${EXT_IF}）"
    else
      warn "3000 端口拦截规则未加载"
    fi
  fi
else
  # 未选择 UFW，但 UFW 已处于启用状态：保留现有规则，放行新的 SSH 端口
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep "Status: active" >/dev/null; then
    warn "UFW 已处于启用状态：保留现有规则，放行 ${SSH_PORT}/tcp"
    ufw allow "${SSH_PORT}/tcp" comment 'SSH' >/dev/null
  fi
fi

# ----------------------------- 3. SSH -----------------------------------------
step "SSH"
SSHD_DROPIN="/etc/ssh/sshd_config.d/00-deploy.conf"
# 服务器生成私钥的临时位置（固定文件名，重复执行时可清理上次遗留；启用密钥登录后删除）
SERVER_KEY="/root/deploy_ed25519"
mkdir -p /etc/ssh/sshd_config.d
if ! grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
  # 旧版系统可能缺少 Include 指令，须加在文件开头才能优先生效
  sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
fi

# 生成 sshd 配置。sshd 以首次出现的设置为准，00- 前缀确保本文件优先
write_sshd_config() {
  # $1 = password：允许 root 密码登录（密码模式，及密钥模式验证前的过渡期）
  #      key     ：仅允许密钥登录
  local mode="$1"
  {
    echo "# 由 deploy.sh 生成于 $(date '+%F %T')"
    echo "Port ${SSH_PORT}"
    echo
    if [[ "$mode" == key ]]; then
      echo "# 仅允许密钥登录"
      echo "PermitRootLogin prohibit-password"
      echo "PasswordAuthentication no"
    else
      echo "# 允许 root 密码登录"
      echo "PermitRootLogin yes"
      echo "PasswordAuthentication yes"
    fi
    echo "PubkeyAuthentication yes"
    echo "KbdInteractiveAuthentication no"
    echo "PermitEmptyPasswords no"
    echo
    echo "# 限制暴力破解"
    if [[ "$mode" == password ]]; then
      # 密钥模式不限制，避免本地有多把密钥时未轮到正确密钥即被断开
      echo "MaxAuthTries 3"
    fi
    echo "LoginGraceTime 60"
    echo "MaxStartups 10:30:60"
    echo
    echo "# 关闭不需要的功能（保留端口转发，供 SSH 隧道使用）"
    echo "X11Forwarding no"
    echo "AllowAgentForwarding no"
    echo
    echo "# 空闲连接检测"
    echo "ClientAliveInterval 300"
    echo "ClientAliveCountMax 2"
  } > "$SSHD_DROPIN"
}

restart_ssh() {
  # $1 = 期望监听的端口。重启只结束 sshd 主进程，已建立的会话不受影响
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    # Ubuntu 22.10 及以上默认由 ssh.socket 监听端口：先停止 ssh.service，再重启 socket，
    # 下一个连接到来时 sshd 以新配置启动
    systemctl daemon-reload
    systemctl stop ssh.service 2>/dev/null || true
    systemctl restart ssh.socket
  else
    systemctl restart ssh
  fi
  sleep 2
  if ! port_listening "$1" && systemctl is-active --quiet ssh.socket 2>/dev/null; then
    warn "SSH 未监听新端口，切换为 ssh.service 启动后重试"
    systemctl disable --now ssh.socket
    systemctl enable ssh.service >/dev/null 2>&1 || true
    systemctl restart ssh.service
    sleep 2
  fi
  port_listening "$1"
}

# 将公钥加入 authorized_keys（已存在则跳过）
install_pubkey() {
  local key="$1" f=/root/.ssh/authorized_keys
  install -d -m 700 /root/.ssh
  touch "$f"
  chmod 600 "$f"
  if grep -qxF -- "$key" "$f"; then
    return 0
  fi
  # 原文件末尾缺少换行时先补上
  if [[ -s "$f" && -n "$(tail -c1 "$f")" ]]; then
    echo >> "$f"
  fi
  printf '%s\n' "$key" >> "$f"
}

# 从 authorized_keys 中移除指定公钥
remove_pubkey() {
  local key="$1" f=/root/.ssh/authorized_keys tmp
  [[ -f "$f" ]] || return 0
  tmp="$(mktemp)"
  grep -vxF -- "$key" "$f" > "$tmp" || true
  cat "$tmp" > "$f"
  rm -f "$tmp"
}

# 密钥登录：先安装公钥，密码登录暂时保留，验证成功后再关闭
KEY_READY=false
if [[ "$USE_KEY" == true ]]; then
  if [[ "$GEN_KEY" == true ]]; then
    # 重复执行时，先移除上次生成但未启用的公钥
    if [[ -f "${SERVER_KEY}.pub" ]]; then
      remove_pubkey "$(cat "${SERVER_KEY}.pub")"
    fi
    rm -f "$SERVER_KEY" "${SERVER_KEY}.pub"
    ssh-keygen -q -t ed25519 -N "" -C "${SSH_ALIAS}-$(hostname)" -f "$SERVER_KEY"
    chmod 600 "$SERVER_KEY"
    KEY_FP="$(ssh-keygen -l -f "${SERVER_KEY}.pub" | awk '{print $2}')"
    install_pubkey "$(cat "${SERVER_KEY}.pub")"
    ok "已生成密钥（${KEY_FP}），公钥已写入 /root/.ssh/authorized_keys"
  else
    install_pubkey "$USER_PUBKEY"
    ok "公钥已写入 /root/.ssh/authorized_keys"
  fi
  KEY_READY=true
fi

SSHD_APPLIED=false
write_sshd_config password
if sshd -t && restart_ssh "$SSH_PORT"; then
  SSHD_APPLIED=true
  ok "SSH 配置已生效，端口 ${SSH_PORT}"
  SSHD_PORTS="$(sshd_ports)"
  if [[ -n "$SSHD_PORTS" && "$SSHD_PORTS" != "$SSH_PORT" ]]; then
    warn "sshd 同时监听多个端口（${SSHD_PORTS}）"
    warn "删除 /etc/ssh/sshd_config 及 /etc/ssh/sshd_config.d/ 中其他 Port 行后，重新执行本脚本"
  fi
else
  warn "SSH 新配置未生效，正在还原"
  rm -f "$SSHD_DROPIN"
  restart_ssh "$ORIG_SSH_PORT" || true
  SSH_PORT="$ORIG_SSH_PORT"
  warn "已还原，SSH 端口保持 ${SSH_PORT}"
fi

# ----------------------------- 4. Fail2Ban ------------------------------------
step "Fail2Ban"
write_f2b_config() {
  # 用法：write_f2b_config maxretry findtime bantime maxtime [临时白名单 IP]
  local maxretry="$1" findtime="$2" bantime="$3" maxtime="$4" extra_ignore="${5:-}"
  cat > /etc/fail2ban/jail.local <<EOF
# 由 deploy.sh 生成于 $(date '+%F %T')
[DEFAULT]
bantime  = ${bantime}
findtime = ${findtime}
maxretry = ${maxretry}

# 重复违规时封禁时长翻倍，最长不超过 maxtime
bantime.increment = true
bantime.maxtime   = ${maxtime}

# 使用 nftables 封禁，不依赖 UFW
banaction          = nftables-multiport
banaction_allports = nftables-allports

ignoreip = 127.0.0.1/8 ::1 ${F2B_WHITELIST} ${extra_ignore}

[sshd]
enabled = true
port    = ${SSH_PORT}
# 登录记录位于 systemd journal
backend = systemd
mode    = aggressive
EOF
}

# 封禁记录保留 4 周（默认 1 天），使间隔数天的重复违规仍能累加封禁时长
cat > /etc/fail2ban/fail2ban.local <<'EOF'
# 由 deploy.sh 生成
[DEFINITION]
dbpurgeage = 4w
EOF

if [[ "$KEY_READY" == true ]]; then
  # 密码登录关闭前使用严格配置，并临时放行当前会话 IP
  write_f2b_config "${F2B_STRICT[@]}" "$CLIENT_IP"
else
  write_f2b_config "$F2B_MAXRETRY" "$F2B_FINDTIME" "$F2B_BANTIME" "$F2B_MAXTIME"
fi

systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban || true
sleep 2
if fail2ban-client status sshd >/dev/null 2>&1; then
  ok "Fail2Ban 已启动"
else
  warn "Fail2Ban 状态异常，查看日志：journalctl -u fail2ban -n 50"
fi

# OpenSSH 9.8 起由 sshd-session 记录登录日志，旧版 Fail2Ban 规则可能无法识别
F2B_FILTER_WARN=false
if [[ -e /usr/lib/openssh/sshd-session ]] \
   && ! grep -qs 'sshd-session' /etc/fail2ban/filter.d/sshd.conf /etc/fail2ban/filter.d/sshd.local; then
  F2B_FILTER_WARN=true
  warn "当前 Fail2Ban 规则可能无法识别 sshd-session 日志（详见部署结束时的说明）"
fi

# ----------------------------- 5. 自动安全更新 --------------------------------
step "自动安全更新"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
ok "自动安全更新已开启"

# ----------------------------- 6. Dokploy -------------------------------------
DOKPLOY_URL="https://dokploy.com/install.sh"
DOKPLOY_OK=false
DOKPLOY_FAIL=""
DOKPLOY_RETRY=false
step "Dokploy"
if [[ "$USE_CLOUD_FW" != true && "$DOCKER_BLOCK" != true ]]; then
  # 仅使用 UFW 时，3000 端口只能依靠 Docker 拦截规则保护；规则未生效则不安装
  DOKPLOY_FAIL="未使用云防火墙，且 3000 端口拦截规则未生效"
else
  BUSY=""
  for p in 80 443 3000; do
    if port_listening "$p"; then BUSY+="${p} "; fi
  done
  if [[ -n "$BUSY" ]]; then
    DOKPLOY_FAIL="端口 ${BUSY% }已被占用"
    DOKPLOY_RETRY=true
  elif curl -fsSL "$DOKPLOY_URL" | sh; then
    DOKPLOY_OK=true
    ok "Dokploy 安装完成"
    if [[ "$DOCKER_BLOCK" == true ]]; then
      # 确认 Docker 启动后拦截规则仍然有效；未生效时重新加载 UFW 后再检查
      if ! docker_block_effective; then
        ufw reload >/dev/null 2>&1 || true
      fi
      if docker_block_effective; then
        ok "3000 端口拦截规则已生效"
      else
        DOCKER_BLOCK_LOST=true
        warn "未检测到 3000 端口拦截规则（详见部署结束时的说明）"
      fi
    fi
  else
    DOKPLOY_FAIL="安装脚本执行失败"
    DOKPLOY_RETRY=true
  fi
fi
if [[ "$DOKPLOY_OK" != true ]]; then
  warn "Dokploy 未安装：${DOKPLOY_FAIL}"
fi

# ----------------------------- 7. 启用密钥登录 --------------------------------
# 输出私钥下载与密钥登录测试命令
print_key_steps() {
  local win_dir='$env:USERPROFILE\.ssh'
  local win_key="${win_dir}\\${LOCAL_KEY_FILE}"
  local unix_key="~/.ssh/${LOCAL_KEY_FILE}"
  local remote="root@${SERVER_IP}:${SERVER_KEY}"
  local login="-p ${SSH_PORT} root@${SERVER_IP}"
  # accept-new：首次连接自动记录服务器指纹，不再询问 yes/no；指纹变化时仍拒绝连接
  local hk_opt="-o StrictHostKeyChecking=accept-new"
  local test_opts="-o IdentitiesOnly=yes -o PreferredAuthentications=publickey ${hk_opt}"
  local host_ref
  host_ref="$(known_host_ref "$SSH_PORT")"

  echo
  echo -e "${BOLD}  在本地电脑打开新的终端窗口执行以下命令（保持当前窗口开启）。${NC}"
  echo
  if [[ "$GEN_KEY" == true ]]; then
    echo -e "${BOLD}  ■ Windows（PowerShell）${NC}"
    echo "    ① 下载私钥：输入服务器 root 密码（输入时不显示字符），按 Enter"
    cmd "New-Item -ItemType Directory -Force \"${win_dir}\" | Out-Null"
    cmd "scp -P ${SSH_PORT} ${hk_opt} -o PreferredAuthentications=password ${remote} \"${win_key}\""
    echo "    ② 测试密钥登录：应直接登录，不要求输入服务器密码"
    cmd "ssh -i \"${win_key}\" ${test_opts} ${login}"
    echo
    echo -e "${BOLD}  ■ macOS / Linux（终端）${NC}"
    echo "    ① 下载私钥：输入服务器 root 密码（输入时不显示字符），按 Enter"
    cmd "mkdir -p ~/.ssh && scp -P ${SSH_PORT} ${hk_opt} -o PreferredAuthentications=password ${remote} ${unix_key} && chmod 600 ${unix_key}"
    echo "    ② 测试密钥登录：应直接登录，不要求输入服务器密码"
    cmd "ssh -i ${unix_key} ${test_opts} ${login}"
  else
    echo -e "${BOLD}  ■ Windows（PowerShell）${NC}"
    cmd "ssh -i \"${win_key}\" ${test_opts} ${login}"
    echo -e "${BOLD}  ■ macOS / Linux（终端）${NC}"
    cmd "ssh -i ${unix_key} ${test_opts} ${login}"
    echo
    echo "  - 应直接登录，不要求输入服务器密码"
    echo "  - 私钥文件名不是 ${LOCAL_KEY_FILE} 时，替换为实际文件名"
    echo "  - 提示 Enter passphrase 时，输入本地私钥的保护口令，而非服务器密码"
  fi
  echo
  echo "  常见问题："
  echo "  - 提示 REMOTE HOST IDENTIFICATION HAS CHANGED（服务器重装后常见）：执行以下命令后重试"
  cmd "ssh-keygen -R \"${host_ref}\""
  if [[ "$GEN_KEY" == true ]]; then
    echo "  - Windows 提示 Permissions ... are too open：执行以下命令后重试 ②"
    cmd "icacls \"${win_key}\" /inheritance:r /grant:r \"\${env:USERNAME}:F\""
  fi
  echo
  echo "  登录成功后执行 exit，返回本窗口继续。"
  echo
}

# 系统日志中是否有使用该密钥的成功登录记录
key_login_seen() {
  local log
  log="$(journalctl --since "$KEY_STEP_SINCE" -o cat 2>/dev/null || true)"
  awk -v fp="$KEY_FP" 'index($0, "Accepted publickey for root") && index($0, fp) {found = 1} END {exit !found}' <<<"$log"
}

# 从本机连接 SSH，查看服务器提供的认证方式。返回 0：仅密钥；1：仍提供密码；2：无法判断
check_password_disabled() {
  local out methods re='Permission denied \(([^)]*)\)'
  out="$(ssh -F /dev/null -o BatchMode=yes -o PubkeyAuthentication=no -o StrictHostKeyChecking=no \
         -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -p "$SSH_PORT" root@127.0.0.1 true 2>&1 || true)"
  [[ "$out" =~ $re ]] || return 2
  methods="${BASH_REMATCH[1]}"
  if [[ "$methods" == *password* || "$methods" == *keyboard-interactive* ]]; then
    return 1
  fi
  return 0
}

# 关闭密码登录，仅保留密钥登录
KEY_VERIFY_UNKNOWN=false
enable_key_login() {
  local rc=0
  write_sshd_config key
  if sshd -t && restart_ssh "$SSH_PORT"; then
    check_password_disabled || rc=$?
    if [[ $rc -eq 1 ]]; then
      warn "关闭密码登录后仍检测到密码认证（可能被其他配置覆盖），正在还原"
    else
      [[ $rc -eq 2 ]] && KEY_VERIFY_UNKNOWN=true
      ok "已关闭 SSH 密码登录，仅允许密钥登录"
      write_f2b_config "$F2B_MAXRETRY" "$F2B_FINDTIME" "$F2B_BANTIME" "$F2B_MAXTIME"
      systemctl restart fail2ban || warn "Fail2Ban 重启失败，查看日志：journalctl -u fail2ban -n 50"
      if [[ "$GEN_KEY" == true ]]; then
        shred -u "$SERVER_KEY" 2>/dev/null || rm -f "$SERVER_KEY"
        rm -f "${SERVER_KEY}.pub"
        ok "已删除服务器上的私钥副本"
      fi
      return 0
    fi
  else
    warn "密钥登录配置未生效，正在还原为密码登录"
  fi
  if [[ "$SSHD_APPLIED" == true ]]; then
    write_sshd_config password
  else
    rm -f "$SSHD_DROPIN"
  fi
  restart_ssh "$SSH_PORT" || true
  return 1
}

KEY_LOGIN_ON=false
if [[ "$KEY_READY" == true ]]; then
  step "启用密钥登录"
  KEY_STEP_SINCE="$(date '+%F %T')"
  print_key_steps
  while true; do
    if ask_yn "新窗口中是否已使用密钥登录成功（未要求输入服务器密码）？" N; then
      if key_login_seen \
         || ask_yn "系统日志中未找到该密钥的登录记录。仍要关闭密码登录？" N; then
        if enable_key_login; then
          KEY_LOGIN_ON=true
        fi
        break
      fi
    fi
    ask_yn "重新测试？（n：放弃密钥登录，保留密码登录）" Y || break
  done

  if [[ "$KEY_LOGIN_ON" != true ]]; then
    if [[ "$GEN_KEY" == true ]]; then
      remove_pubkey "$(cat "${SERVER_KEY}.pub")"
      shred -u "$SERVER_KEY" 2>/dev/null || rm -f "$SERVER_KEY"
      rm -f "${SERVER_KEY}.pub"
      warn "密钥登录未启用，已删除本次生成的密钥"
    else
      warn "密钥登录未启用，公钥保留在 /root/.ssh/authorized_keys"
    fi
    warn "SSH 保留 root 密码登录，Fail2Ban 使用严格配置"
    write_f2b_config "${F2B_STRICT[@]}"
    systemctl restart fail2ban || true
  fi
fi

# ----------------------------- 8. 时间同步检查 --------------------------------
step "时间同步检查"
TIME_SYNCED=false
for _ in $(seq 1 15); do
  TD_STATUS="$(timedatectl status 2>/dev/null || true)"
  if grep -qiE '(System clock|NTP) synchronized: yes' <<<"$TD_STATUS"; then
    TIME_SYNCED=true
    break
  fi
  sleep 2
done
if [[ "$TIME_SYNCED" == true ]]; then
  ok "系统时间已同步"
else
  warn "系统时间尚未同步（详见部署结束时的说明）"
fi

# ----------------------------- 完成摘要 ---------------------------------------
if [[ "$KEY_LOGIN_ON" == true ]]; then
  SSH_CMD="ssh ${SSH_ALIAS}"
  TUNNEL_CMD="ssh -L 3000:localhost:3000 ${SSH_ALIAS}"
else
  PORT_OPT=""
  [[ "$SSH_PORT" == "22" ]] || PORT_OPT="-p ${SSH_PORT} "
  SSH_CMD="ssh ${PORT_OPT}root@${SERVER_IP}"
  TUNNEL_CMD="ssh ${PORT_OPT}-L 3000:localhost:3000 root@${SERVER_IP}"
fi

# 本地 SSH 配置（主机别名）
print_ssh_config() {
  local block
  block="$(printf 'Host %s\n    HostName %s\n    Port %s\n    User root\n    IdentityFile ~/.ssh/%s\n    IdentitiesOnly yes' \
    "$SSH_ALIAS" "$SERVER_IP" "$SSH_PORT" "$LOCAL_KEY_FILE")"
  echo -e "${BOLD}  本地 SSH 配置（执行一次，之后使用 ssh ${SSH_ALIAS} 登录）：${NC}"
  echo "  - 已存在 Host ${SSH_ALIAS} 时，先删除原有配置段"
  if [[ "$GEN_KEY" != true ]]; then
    echo "  - 私钥文件名不同时，修改 IdentityFile 行"
  fi
  echo
  echo -e "${BOLD}  ■ Windows（PowerShell）：复制 @\" 至 Add-Content 整段执行${NC}"
  echo '@"'
  echo
  echo "$block"
  echo '"@ | Add-Content "$env:USERPROFILE\.ssh\config"'
  echo
  echo -e "${BOLD}  ■ macOS / Linux（终端）：复制 cat 至 EOF 整段执行${NC}"
  echo "cat >> ~/.ssh/config <<'EOF'"
  echo
  echo "$block"
  echo "EOF"
}

print_key_summary() {
  local win_key='$env:USERPROFILE\.ssh\'"${LOCAL_KEY_FILE}"
  echo -e "${BOLD}  私钥：${NC}"
  echo "  - 位置：Windows %USERPROFILE%\\.ssh\\${LOCAL_KEY_FILE}；macOS / Linux ~/.ssh/${LOCAL_KEY_FILE}"
  if [[ "$GEN_KEY" == true ]]; then
    echo "  - 服务器上的副本已删除，请另行备份本地私钥"
  fi
  echo "  - 丢失时：通过服务商控制台 VNC 以 root 密码登录，重新执行本脚本"
  if [[ "$GEN_KEY" == true ]]; then
    echo "  - 设置私钥保护口令（可选，设置后每次登录需输入）："
    echo "    Windows（PowerShell）："
    cmd "ssh-keygen -p -f \"${win_key}\""
    echo "    macOS / Linux："
    cmd "ssh-keygen -p -f ~/.ssh/${LOCAL_KEY_FILE}"
  fi
  echo
  print_ssh_config
}

# 是否需要重启（内核已更新但尚未加载）
NEED_REBOOT=false
if [[ -f /var/run/reboot-required ]]; then
  NEED_REBOOT=true
else
  LATEST_KERNEL="$(find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null \
    | sed 's/^vmlinuz-//' | sort -V | tail -n1 || true)"
  if [[ -n "$LATEST_KERNEL" && "$LATEST_KERNEL" != "$(uname -r)" ]]; then
    NEED_REBOOT=true
  fi
fi

echo
echo -e "${GREEN}${BOLD}==================== 部署完成 ====================${NC}"
echo
if [[ "$KEY_LOGIN_ON" == true ]]; then
  echo "  SSH 登录     : ${SSH_CMD}（需先完成下方本地 SSH 配置）"
  echo "  SSH 认证     : 仅密钥；root 密码用于服务商控制台 VNC"
else
  echo "  SSH 登录     : ${SSH_CMD}"
fi
echo "  封禁状态     : fail2ban-client status sshd"
echo "  解除封禁     : fail2ban-client set sshd unbanip <IP>"
echo "  日志文件     : ${LOG_FILE}"

if [[ "$KEY_LOGIN_ON" == true ]]; then
  echo
  echo -e "${GREEN}${BOLD}--------------------------------------------------${NC}"
  print_key_summary
  echo -e "${GREEN}${BOLD}--------------------------------------------------${NC}"
  if [[ "$KEY_VERIFY_UNKNOWN" == true ]]; then
    echo
    echo -e "${YELLOW}  未能自动验证密码登录已关闭。在本地执行以下命令，应返回 Permission denied (publickey)：${NC}"
    cmd "ssh -o PubkeyAuthentication=no -p ${SSH_PORT} root@${SERVER_IP}"
  fi
fi

if [[ "$USE_CLOUD_FW" == true ]]; then
  echo
  echo -e "${GREEN}${BOLD}--------------------------------------------------${NC}"
  print_cloud_rules
  echo -e "${GREEN}${BOLD}--------------------------------------------------${NC}"
fi

echo
if [[ "$DOKPLOY_OK" == true ]]; then
  echo -e "${YELLOW}${BOLD}  Dokploy：${NC}"
  echo "   1. 在本地执行（使用面板期间保持开启）："
  echo "        ${TUNNEL_CMD}"
  echo "   2. 浏览器访问 http://localhost:3000，创建管理员账号"
  echo "   3. 在 Profile 中开启 2FA"
  echo
  echo "  注意："
  echo "   - 不要为面板绑定域名，不要执行 Disable Port 3000，否则 SSH 隧道无法访问面板"
  echo "   - 应用可正常绑定域名并启用 HTTPS"
  echo "   - Webhook 自动部署不可用，需在面板中手动部署"
  if [[ "$USE_CLOUD_FW" == true ]]; then
    echo "   - 创建数据库时 External Port 保持为空"
  else
    echo "   - 创建数据库时 External Port 保持为空（Docker 发布的端口不受 UFW 限制）"
  fi
  if [[ "$DOCKER_BLOCK_LOST" == true ]]; then
    echo
    echo -e "${RED}${BOLD}  警告：未检测到 3000 端口拦截规则，Dokploy 面板可能对公网开放。${NC}"
    echo -e "${RED}  请立即通过 SSH 隧道创建管理员账号，并确认以下命令的输出包含 ctorigdstport 3000：${NC}"
    echo "        iptables -S DOCKER-USER"
    if [[ "$USE_CLOUD_FW" != true ]]; then
      echo -e "${RED}  规则无法生效时，改用云防火墙。${NC}"
    fi
  fi
else
  echo -e "${RED}${BOLD}  Dokploy 未安装：${DOKPLOY_FAIL}${NC}"
  if [[ "$DOKPLOY_RETRY" == true ]]; then
    echo "   排除问题后手动安装："
    cmd "curl -fsSL ${DOKPLOY_URL} | sh"
  fi
fi

if [[ "$F2B_FILTER_WARN" == true ]]; then
  echo
  echo -e "${YELLOW}${BOLD}  Fail2Ban：${NC}"
  echo "   OpenSSH 由 sshd-session 记录登录日志，当前过滤规则可能无法识别登录失败。"
  echo "   运行一段时间后执行 fail2ban-client status sshd：若 Total failed 始终为 0，"
  echo "   而 journalctl -u ssh 中存在失败记录，需升级 Fail2Ban 或调整 sshd 过滤规则。"
fi

echo
if [[ -n "$PTP_DEV" && "$TIME_SYNCED" == true ]]; then
  echo "  时间同步：KVM 宿主机时钟（chrony，${PTP_DEV}）"
elif [[ -n "$PTP_DEV" ]]; then
  echo -e "${YELLOW}  时间同步：已配置 KVM 宿主机时钟，尚未完成。稍后执行 chronyc sources，PHC 行前显示 * 即为正常。${NC}"
elif [[ "$USE_CLOUD_FW" == true && "$TIME_SYNCED" == true ]]; then
  echo "  时间同步：正常（NTP）。云防火墙启用后，执行 timedatectl 复查。"
elif [[ "$USE_CLOUD_FW" == true ]]; then
  echo -e "${YELLOW}${BOLD}  时间同步：未同步，且 KVM PTP 不可用。${NC}"
  echo "   部分云防火墙会拦截 NTP 回包，导致时间偏差，影响 2FA 与 HTTPS 证书。"
  echo "   稍后执行 timedatectl，System clock synchronized 应为 yes；持续为 no 时，"
  echo "   在云防火墙中添加入站 UDP 规则：源端口 123，目标端口 32768-60999。"
elif [[ "$TIME_SYNCED" == true ]]; then
  echo "  时间同步：正常"
else
  echo -e "${YELLOW}  时间同步：未同步，请执行 timedatectl 检查。${NC}"
fi

if [[ "$SSH_PORT" != "$ORIG_SSH_PORT" ]]; then
  echo
  echo -e "${RED}${BOLD}  SSH 端口已由 ${ORIG_SSH_PORT} 改为 ${SSH_PORT}。${NC}"
  if [[ "$KEY_LOGIN_ON" == true ]]; then
    echo "   新端口已通过密钥登录测试验证。"
  else
    echo "   在新窗口执行 ${SSH_CMD} 验证登录后，再关闭当前窗口。"
  fi
  if [[ "$USE_UFW" == true ]]; then
    echo "   验证后删除防火墙中原端口 ${ORIG_SSH_PORT} 的临时规则（UFW：ufw delete allow ${ORIG_SSH_PORT}/tcp）。"
  else
    echo "   验证后删除防火墙中原端口 ${ORIG_SSH_PORT} 的临时规则。"
  fi
  echo "   无法登录时，通过服务商控制台 VNC 恢复。"
fi

# 重装服务器后主机指纹改变，本地 known_hosts 中原端口与新端口的旧记录均会导致连接被拒绝
echo
echo "  重装服务器后，本地连接提示 REMOTE HOST IDENTIFICATION HAS CHANGED 时，在本地终端执行："
cmd "ssh-keygen -R \"$(known_host_ref "$ORIG_SSH_PORT")\""
if [[ "$SSH_PORT" != "$ORIG_SSH_PORT" ]]; then
  cmd "ssh-keygen -R \"$(known_host_ref "$SSH_PORT")\""
fi

if [[ "$NEED_REBOOT" == true ]]; then
  echo
  echo -e "${YELLOW}${BOLD}  内核已更新，完成上述步骤后执行 reboot 重启。${NC}"
fi
echo -e "${GREEN}${BOLD}==================================================${NC}"
