#!/usr/bin/env bash
# =============================================================================
#  deploy.sh — Dokploy 部署
#  项目地址：https://github.com/Xrotor-dev/dokploy-deploy
#
#  内容：检测系统与防火墙；UFW 已启用时放行 80/443，并拦截公网访问 Dokploy 面板
#        （Docker 发布的 3000 端口会绕过 UFW）；安装 Dokploy；面板经 SSH 隧道访问
#  支持系统：Debian / Ubuntu（推荐 Ubuntu 24.04 LTS）
#  本脚本只部署 Dokploy，不做系统更新、SSH、Fail2ban 等系统加固。
#
#  用法：以 root 运行：bash deploy.sh
#  不支持 curl ... | bash 方式执行（交互输入需要终端）。
# =============================================================================

if [ -z "${BASH_VERSION:-}" ]; then
  echo "请使用 bash 运行：bash deploy.sh" >&2
  exit 1
fi

set -Eeuo pipefail
umask 022

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export DEBIAN_FRONTEND=noninteractive

DOKPLOY_URL="https://dokploy.com/install.sh"
LOG_FILE="/var/log/dokploy-deploy.log"
# Docker 发布的端口会绕过 UFW：在 UFW 的 after.rules / after6.rules 中加入 DOCKER-USER 规则，
# 拦截公网网卡访问 3000 端口的流量。UFW 先于 Docker 加载，Docker 启动时保留 DOCKER-USER 链中
# 已有的规则，因此规则从 Docker 首次启动起即生效。SSH 隧道从本机访问 3000，不经过该链。
UFW_DOCKER_FILES=(/etc/ufw/after.rules /etc/ufw/after6.rules)
# Dokploy 与 Docker Swarm 使用的端口，SSH 不能占用
RESERVED_PORTS=(80 443 3000 2377 7946 4789)

# ----------------------------- 运行状态 ---------------------------------------
OS_ID=""
OS_VER=""
OS_PRETTY=""
SERVER_IP=""
SSH_PORT="22"
FW_MODE="cloud"
EXT_IF=""
DOCKER_BLOCK=false
DOCKER_BLOCK_LOST=false
DOKPLOY_STATE=""
DOKPLOY_FAIL=""
DOKPLOY_RETRY=false
DOKPLOY_HINT=""
TIME_SYNCED=false

# ----------------------------- 输出与交互 -------------------------------------
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; BOLD='\033[1m'; NC='\033[0m'

info()  { printf '%b %s\n' "${BLUE}[信息]${NC}" "$*"; }
ok()    { printf '%b %s\n' "${GREEN}[完成]${NC}" "$*"; }
warn()  { printf '%b %s\n' "${YELLOW}[注意]${NC}" "$*"; }
err()   { printf '%b %s\n' "${RED}[错误]${NC}" "$*" >&2; }
step()  { printf '\n%b%s%b\n' "${BLUE}${BOLD}" "==> $*" "${NC}"; }
die()   { err "$*"; exit 1; }
# 输出一行供复制执行的命令
cmd()   { printf '      %s\n' "$1"; }

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# 读取一行终端输入（去掉回车与首尾空白）。用法：read_line 提示 变量名
read_line() {
  local __reply=""
  if ! IFS= read -rp "$(printf '%b ' "${BOLD}?${NC}")$1" __reply </dev/tty; then
    echo
    die "无法读取终端输入。"
  fi
  __reply="${__reply//$'\r'/}"
  printf -v "$2" '%s' "$(trim "$__reply")"
}

# 是/否选择，返回 0 表示是。用法：ask_yn 提示 Y|N
ask_yn() {
  local reply hint
  if [[ "$2" == Y ]]; then hint="Y/n"; else hint="y/N"; fi
  while true; do
    read_line "$1 [${hint}]: " reply
    reply="${reply:-$2}"
    case "${reply,,}" in
      y|yes) return 0 ;;
      n|no) return 1 ;;
    esac
    warn "请输入 y 或 n"
  done
}

# ----------------------------- 错误与中断 -------------------------------------
on_error() {
  local code=$? line="$1" command="$2"
  trap - ERR
  if (( BASH_SUBSHELL > 0 )); then
    exit "$code"
  fi
  err "脚本在第 ${line} 行出错（退出码 ${code}）：${command}"
  exit "$code"
}

on_interrupt() {
  echo >&2
  warn "操作已中断。"
  exit 130
}

# 之后的输出同时写入日志
start_logging() {
  touch "$LOG_FILE"
  chmod 600 "$LOG_FILE"
  printf '\n===== %s deploy.sh =====\n' "$(date '+%F %T')" >> "$LOG_FILE"
  exec > >(tee -i -a "$LOG_FILE") 2>&1
}

# ----------------------------- 系统检测 ---------------------------------------
require_root_tty() {
  [[ $EUID -eq 0 ]] || die "请使用 root 执行（可先执行 sudo -i 切换到 root）。"
  { true </dev/tty; } 2>/dev/null || die "未检测到交互终端。请将脚本保存到服务器后执行：bash deploy.sh"
}

# Dokploy 测试系统列表依据 Dokploy 文档（2026 年 12 月）
detect_os() {
  local os_ok=true
  [[ -r /etc/os-release ]] || die "无法识别操作系统（缺少 /etc/os-release）"
  # shellcheck disable=SC1091
  OS_ID="$(. /etc/os-release && printf '%s' "${ID:-unknown}")"
  OS_VER="$(. /etc/os-release && printf '%s' "${VERSION_ID:-unknown}")"
  OS_PRETTY="$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-未知}")"
  command -v apt-get >/dev/null 2>&1 || die "仅支持 Debian / Ubuntu，当前系统：${OS_PRETTY}"

  step "系统检测"
  echo "  当前系统：${OS_PRETTY}"
  echo "  Dokploy 测试系统：Ubuntu 24.04 / 23.10 / 22.04 / 20.04 / 18.04，Debian 12 / 11 / 10"
  echo "  推荐系统：Ubuntu 24.04 LTS"
  case "$OS_ID" in
    ubuntu)
      case "$OS_VER" in
        24.04) ok "Ubuntu 24.04 LTS：推荐版本" ;;
        22.04) ok "Ubuntu 22.04 LTS：受支持，标准维护至 2027 年 4 月" ;;
        23.10) warn "Ubuntu 23.10：已停止维护"; os_ok=false ;;
        20.04|18.04) warn "Ubuntu ${OS_VER}：标准维护已结束"; os_ok=false ;;
        *) warn "Ubuntu ${OS_VER}：未列入 Dokploy 测试系统，可能存在兼容性问题"; os_ok=false ;;
      esac
      ;;
    debian)
      case "$OS_VER" in
        12) ok "Debian 12：受支持，常规安全支持已结束，LTS 维护至 2028 年 6 月" ;;
        11|10) warn "Debian ${OS_VER}：已停止维护"; os_ok=false ;;
        *) warn "Debian ${OS_VER}：未列入 Dokploy 测试系统，可能存在兼容性问题"; os_ok=false ;;
      esac
      ;;
    *) die "仅支持 Debian / Ubuntu，当前系统：${OS_PRETTY}" ;;
  esac
  if [[ "$os_ok" != true ]]; then
    echo "  建议在服务商控制台中重装为 Ubuntu 24.04 LTS。"
    ask_yn "是否在当前系统上继续？" N || exit 1
  fi
}

# TCP 端口是否处于监听状态
port_listening() { [[ -n "$(ss -ltnH "sport = :$1" 2>/dev/null)" ]]; }

# 当前 SSH 端口（用于 SSH 隧道命令）；与 Dokploy / Docker Swarm 的端口冲突时退出
detect_ssh_port() {
  local ports p r
  mkdir -p /run/sshd
  ports="$( { sshd -T 2>/dev/null || true; } | awk '/^port /{print $2}' | sort -un | xargs)"
  SSH_PORT="${ports%% *}"
  SSH_PORT="${SSH_PORT:-22}"
  for p in $ports; do
    for r in "${RESERVED_PORTS[@]}"; do
      [[ "$p" != "$r" ]] || die "SSH 端口 ${p} 与 Dokploy / Docker 使用的端口冲突，请先把 SSH 改到其它端口。"
    done
  done
}

# 是否为公网 IPv4（排除内网、回环、链路本地、CGNAT、组播等地址）
is_public_v4() {
  local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])' a b
  [[ "$1" =~ ^${o}\.${o}\.${o}\.${o}$ ]] || return 1
  a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
  if (( a == 0 || a == 10 || a == 127 || a >= 224 )); then return 1; fi
  if (( a == 100 && b >= 64 && b <= 127 )); then return 1; fi
  if (( (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) )); then return 1; fi
  return 0
}

# 服务器公网 IP，用于生成在本地执行的 SSH 隧道命令
resolve_server_ip() {
  local ip url got
  ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')" || ip=""
  if is_public_v4 "$ip"; then
    SERVER_IP="$ip"
    return 0
  fi
  # 云服务器常见 NAT：本机只有内网地址，向外部服务查询公网 IP（多个来源，兼顾中国大陆网络）
  if command -v curl >/dev/null 2>&1; then
    info "本机网卡只有内网地址 ${ip:-（无 IPv4）}，正在查询服务器公网 IP..."
    for url in https://api.ipify.org https://4.ipw.cn https://myip.ipip.net https://ifconfig.me/ip; do
      got="$(curl -4 -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n 1)" || got=""
      if is_public_v4 "$got"; then
        SERVER_IP="$got"
        ok "服务器公网 IP：${SERVER_IP}"
        return 0
      fi
    done
  fi
  warn "无法自动取得服务器公网 IP（本机只有内网地址 ${ip:-（无）}）。"
  while true; do
    read_line "服务器公网 IP（本地电脑 SSH 连接时使用的地址）: " SERVER_IP
    if is_public_v4 "$SERVER_IP" || [[ "$SERVER_IP" =~ ^[0-9A-Fa-f:]+:[0-9A-Fa-f:]*$ || "$SERVER_IP" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,}$ ]]; then
      break
    fi
    warn "请输入公网 IP 或域名（不能是 10.x、172.16～31.x、192.168.x 等内网地址）"
  done
}

ufw_active() {
  command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "^Status: active"
}

# Dokploy 是否已安装（重新运行脚本时跳过安装）：Docker Swarm 中存在 dokploy 服务
dokploy_installed() {
  command -v docker >/dev/null 2>&1 || return 1
  docker service ls --format '{{.Name}}' 2>/dev/null | grep -qx dokploy
}

# ----------------------------- 防火墙 -----------------------------------------
detect_firewall() {
  step "防火墙检测"
  if ufw_active; then
    FW_MODE=ufw
    EXT_IF="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')" || EXT_IF=""
    ok "UFW 已启用：将放行 80、443，并拦截公网访问 Docker 发布的 3000 端口（保留现有规则）"
    [[ -n "$EXT_IF" ]] || die "未识别到公网网卡，无法添加 3000 端口拦截规则。"
  else
    FW_MODE=cloud
    warn "UFW 未启用：Dokploy 面板（3000 端口）需由服务商的云防火墙保护。"
  fi
}

print_cloud_rules() {
  echo "  云防火墙入站规则（来源 0.0.0.0/0 与 ::/0，动作允许；其余入站拒绝，出站全部放行）："
  printf '    %-5s %-6s %s\n' TCP "$SSH_PORT" "必需：SSH" TCP 80 "必需：HTTP" TCP 443 "必需：HTTPS" UDP 443 "可选：HTTP/3"
  echo "  - 不要开放 TCP 3000（Dokploy 面板经 SSH 隧道访问）"
  echo "  - 规则须应用到本服务器并处于启用状态"
}

remove_docker_block() {
  local f
  for f in "${UFW_DOCKER_FILES[@]}"; do
    if [[ -f "$f" ]]; then
      sed -i '/^# BEGIN deploy.sh dokploy-3000$/,/^# END deploy.sh dokploy-3000$/d' "$f"
    fi
  done
}

add_docker_block() {
  local f
  remove_docker_block
  for f in "${UFW_DOCKER_FILES[@]}"; do
    [[ -f "$f" ]] || continue
    cat >> "$f" <<EOF
# BEGIN deploy.sh dokploy-3000
# Docker published ports bypass UFW: drop public access to the Dokploy panel (port 3000).
# The SSH tunnel reaches port 3000 from the server itself and is not affected.
*filter
:DOCKER-USER - [0:0]
-A DOCKER-USER -i ${EXT_IF} -p tcp -m conntrack --ctorigdstport 3000 --ctdir ORIGINAL -j DROP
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

# UFW 已启用时：只追加规则，不重置、不修改现有规则
setup_ufw() {
  step "防火墙（UFW）"
  ufw allow 80/tcp  comment 'HTTP (Dokploy)' >/dev/null
  ufw allow 443/tcp comment 'HTTPS (Dokploy)' >/dev/null
  ok "已放行 80/tcp、443/tcp"
  add_docker_block
  if ! ufw reload >/dev/null; then
    warn "UFW 无法加载 3000 端口拦截规则，已移除该规则"
    remove_docker_block
    ufw reload >/dev/null || die "UFW 重新加载失败，请检查 /etc/ufw/after.rules"
    return 0
  fi
  if docker_block_loaded; then
    DOCKER_BLOCK=true
    ok "已拦截公网访问 3000 端口（网卡 ${EXT_IF}）"
  else
    warn "3000 端口拦截规则未加载"
  fi
}

# ----------------------------- 配置摘要 ---------------------------------------
print_plan() {
  echo
  printf '%b\n' "${BOLD}==================== 配置摘要 ====================${NC}"
  echo "  系统         : ${OS_PRETTY}"
  echo "  服务器 IP    : ${SERVER_IP}（用于生成 SSH 隧道命令）"
  if [[ "$FW_MODE" == ufw ]]; then
    echo "  防火墙       : UFW（追加：放行 80/tcp、443/tcp，拦截公网访问 3000/tcp）"
  else
    echo "  防火墙       : 云防火墙（规则见下表）"
  fi
  echo "  Dokploy      : 官方安装脚本 ${DOKPLOY_URL}"
  echo "  面板访问     : SSH 隧道（本地浏览器 http://localhost:3000）"
  printf '%b\n' "${BOLD}==================================================${NC}"
}

confirm_plan() {
  if [[ "$FW_MODE" == cloud ]]; then
    echo
    print_cloud_rules
    echo
    printf '%b\n' "${RED}${BOLD}  Dokploy 安装后，首个访问 3000 端口的用户将成为管理员。云防火墙须在安装前生效。${NC}"
    ask_yn "云防火墙是否已按上表配置并应用到本服务器？" N \
      || { info "已取消，系统未修改。"; exit 0; }
  fi
  echo
  ask_yn "开始部署？" Y || { info "已取消，系统未修改。"; exit 0; }
}

# ----------------------------- 部署 -------------------------------------------
install_packages() {
  local p
  local -a missing=()
  step "安装依赖"
  for p in curl ca-certificates; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
  done
  if (( ${#missing[@]} == 0 )); then
    ok "依赖已就绪"
    return 0
  fi
  apt-get update
  apt-get install -y "${missing[@]}"
  ok "已安装：${missing[*]}"
}

install_dokploy() {
  local busy="" p
  step "Dokploy"
  if dokploy_installed; then
    DOKPLOY_STATE=existing
    ok "Dokploy 已安装，跳过安装"
  elif [[ "$FW_MODE" == ufw && "$DOCKER_BLOCK" != true ]]; then
    # 只有 UFW 时，3000 端口只能依靠 Docker 拦截规则保护；规则未生效则不安装
    DOKPLOY_STATE=failed
    DOKPLOY_FAIL="3000 端口拦截规则未生效，安装后面板会对公网开放"
    DOKPLOY_HINT="检查 /etc/ufw/after.rules（执行 ufw reload 查看报错）后重新运行 bash deploy.sh；或停用 UFW、改用云防火墙后重新运行"
  else
    for p in 80 443 3000; do
      if port_listening "$p"; then busy+="${p} "; fi
    done
    if [[ -n "$busy" ]]; then
      DOKPLOY_STATE=failed
      DOKPLOY_FAIL="端口 ${busy% } 已被占用"
      DOKPLOY_RETRY=true
    elif curl -fsSL "$DOKPLOY_URL" | sh; then
      DOKPLOY_STATE=installed
      ok "Dokploy 安装完成"
    else
      DOKPLOY_STATE=failed
      DOKPLOY_FAIL="安装脚本执行失败"
      DOKPLOY_RETRY=true
    fi
  fi
  if [[ "$DOKPLOY_STATE" == failed ]]; then
    warn "Dokploy 未安装：${DOKPLOY_FAIL}"
    return 0
  fi
  # 确认 Docker 启动后拦截规则仍然有效；未生效时重新加载 UFW 后再检查
  if [[ "$DOCKER_BLOCK" == true ]]; then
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
}

# Dokploy 的 2FA 与 HTTPS 证书依赖准确的系统时间（只检查，不修改时间同步设置）
check_time_sync() {
  local status
  step "时间同步检查"
  for _ in $(seq 1 15); do
    status="$(timedatectl status 2>/dev/null || true)"
    if grep -qiE '(System clock|NTP) synchronized: yes' <<<"$status"; then
      TIME_SYNCED=true
      ok "系统时间已同步"
      return 0
    fi
    sleep 2
  done
  warn "系统时间尚未同步（详见部署结束时的说明）"
}

# ----------------------------- 完成摘要 ---------------------------------------
print_summary() {
  local port_opt="" tunnel title='部署完成' color="${GREEN}${BOLD}" width=50 line
  if [[ "$SSH_PORT" != 22 ]]; then port_opt="-p ${SSH_PORT} "; fi
  tunnel="ssh ${port_opt}-L 3000:localhost:3000 root@${SERVER_IP}"
  if [[ "$DOKPLOY_STATE" == failed ]]; then title='部署未完成'; color="${YELLOW}${BOLD}"; width=52; fi
  # 底边与标题行等宽
  printf -v line '%*s' "$width" ''

  echo
  printf '%b\n' "${color}==================== ${title} ====================${NC}"
  if [[ "$FW_MODE" == ufw ]]; then
    echo "  防火墙       : UFW（查看规则：ufw status；iptables -S DOCKER-USER）"
  else
    echo "  防火墙       : 服务商云防火墙"
  fi
  echo "  日志文件     : ${LOG_FILE}"
  echo

  if [[ "$DOKPLOY_STATE" == failed ]]; then
    printf '%b\n' "${RED}${BOLD}  Dokploy 未安装：${DOKPLOY_FAIL}${NC}"
    if [[ "$DOKPLOY_RETRY" == true ]]; then
      echo "  排除问题后重新运行 bash deploy.sh，或手动安装："
      cmd "curl -fsSL ${DOKPLOY_URL} | sh"
    elif [[ -n "$DOKPLOY_HINT" ]]; then
      echo "  ${DOKPLOY_HINT}。"
    fi
  else
    printf '%b\n' "${BOLD}  打开 Dokploy 面板：${NC}"
    echo "  1. 在本地电脑执行（使用面板期间保持该窗口开启）："
    cmd "$tunnel"
    echo "     已在本地 ~/.ssh/config 配置主机别名时，可改用：ssh -L 3000:localhost:3000 <别名>"
    echo "  2. 浏览器访问 http://localhost:3000，创建管理员账号"
    echo "  3. 在 Profile 中开启 2FA"
    echo
    echo "  注意："
    echo "  - 面板不要绑定域名（会经 443 对公网开放）；不要执行 Disable Port 3000（SSH 隧道将无法访问面板）"
    echo "  - 应用可正常绑定域名并启用 HTTPS"
    echo "  - Webhook 自动部署不可用，需在面板中手动部署"
    echo "  - 创建数据库时 External Port 保持为空（Docker 发布的端口不受 UFW 限制）"
    if [[ "$DOCKER_BLOCK_LOST" == true ]]; then
      echo
      printf '%b\n' "${RED}${BOLD}  警告：未检测到 3000 端口拦截规则，Dokploy 面板可能对公网开放。${NC}"
      printf '%b\n' "${RED}  请立即通过 SSH 隧道创建管理员账号，并确认以下命令的输出包含 ctorigdstport 3000：${NC}"
      cmd "iptables -S DOCKER-USER"
      printf '%b\n' "${RED}  规则无法生效时，改用云防火墙。${NC}"
    fi
  fi

  echo
  if [[ "$TIME_SYNCED" == true ]]; then
    echo "  时间同步     : 正常"
  else
    printf '%b\n' "${YELLOW}  时间同步     : 未同步（Dokploy 的 2FA 与 HTTPS 证书依赖准确时间）${NC}"
    echo "                 稍后执行 timedatectl，System clock synchronized 应为 yes；"
    echo "                 持续为 no 时，检查云防火墙是否拦截了 NTP（UDP 123）回包"
  fi
  printf '%b\n' "${color}${line// /=}${NC}"
}

# ----------------------------- 主流程 -----------------------------------------
main() {
  printf '%b\n' "${BOLD}"
  echo "=============================================================="
  echo "   Dokploy 部署"
  echo "=============================================================="
  printf '%b' "${NC}"
  detect_os
  detect_ssh_port
  resolve_server_ip
  detect_firewall
  echo
  echo "确认配置摘要之前不会修改系统。"
  print_plan
  confirm_plan

  start_logging
  install_packages
  if [[ "$FW_MODE" == ufw ]]; then
    setup_ufw
  fi
  install_dokploy
  check_time_sync
  print_summary
}

trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap on_interrupt INT TERM

if [[ "${DEPLOY_LIB:-0}" != 1 ]]; then
  require_root_tty
  main
fi
