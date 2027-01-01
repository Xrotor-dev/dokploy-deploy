#!/usr/bin/env bash
# =============================================================================
#  deploy.sh — Dokploy 部署
#  项目地址：https://github.com/Xrotor-dev/dokploy-deploy
#
#  内容：拦截公网访问 Dokploy 面板（3000 端口）；本机 UFW / firewalld 已启用时放行 80、443；
#        安装 Dokploy；面板经 SSH 隧道访问
#  支持系统：Debian 12 / 13，Ubuntu 22.04 / 24.04 / 26.04，AlmaLinux 9 / 10
#
#  用法：以 root 运行：bash deploy.sh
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
OS_SUPPORTED="Debian 12 / 13，Ubuntu 22.04 / 24.04 / 26.04，AlmaLinux 9 / 10"
APT_OPTS=(-q -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
# 拦截公网访问 3000 端口：Docker 发布的端口会绕过 UFW 与 firewalld，因此使用独立的 nftables 表，
# 在 Docker 转发端口之前丢弃来自公网网卡的连接。规则由 systemd 服务在 Docker 启动前加载，
# 不受 UFW、firewalld 与 Docker 重新加载的影响。SSH 隧道从本机访问 3000，不经过公网网卡。
GUARD_TABLE="dokploy_guard"
GUARD_RULES="/etc/dokploy-guard.nft"
GUARD_UNIT="/etc/systemd/system/dokploy-guard.service"
# Dokploy 与 Docker Swarm 使用的端口，SSH 不能占用
RESERVED_PORTS=(80 443 3000 2377 7946 4789)

# ----------------------------- 运行状态 ---------------------------------------
OS_FAMILY=""
OS_PRETTY=""
SERVER_IP=""
SSH_PORT="22"
FW_MODE="none"
DOKPLOY_STATE=""
DOKPLOY_FAIL=""
TIME_SYNCED=false
LOG_PID=""

# ----------------------------- 输出与交互 -------------------------------------
# 输出风格：[信息] 蓝、[完成] 绿、[注意] 黄、[错误] 红；「==> 标题」为步骤；「? 」开头为需要输入
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
BLUE=$'\033[0;34m'; BOLD=$'\033[1m'; NC=$'\033[0m'
LINE='------------------------------------------------------------'
banner() { printf '\n%s%s==\n   %s\n%s==%s\n' "$BOLD" "${LINE//-/=}" "$*" "${LINE//-/=}" "$NC"; }
# sub 标题：步骤内的小标题
sub()   { printf '\n  %s：\n' "$*"; }
step()  { printf '\n%s==> %s%s\n' "$BLUE$BOLD" "$*" "$NC"; }
# hint 文本：步骤内的说明（缩进两格，不带标签）
hint()  { printf '  %s\n' "$*"; }
info()  { printf '%s %s\n' "${BLUE}[信息]${NC}" "$*"; }
# 摘要框：frame_open 标题 [颜色]、frame_close [颜色]
frame_open()  { printf '\n%s==================== %s ====================%s\n' "${2:-$BOLD}" "$1" "$NC"; }
frame_close() { printf '%s==================================================%s\n' "${1:-$BOLD}" "$NC"; }
ok()    { printf '%s %s\n' "${GREEN}[完成]${NC}" "$*"; }
warn()  { printf '%s %s\n' "${YELLOW}[注意]${NC}" "$*" >&2; }
err()   { printf '%s %s\n' "${RED}[错误]${NC}" "$*" >&2; }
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
  if ! IFS= read -rp "${BOLD}?${NC} $1" __reply </dev/tty; then
    echo
    die "输入已中断。"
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
      y|yes|是) return 0 ;;
      n|no|否) return 1 ;;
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
  err "脚本在第 ${line} 行出错（状态码 ${code}）：${command}"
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
  LOG_PID=$!
}

# 等待日志进程写完剩余输出，避免结尾内容在脚本退出后才显示（最多等待 2 秒）
flush_log() {
  local i
  if [[ -z "$LOG_PID" ]]; then
    return 0
  fi
  exec >/dev/null 2>&1
  for (( i = 0; i < 20; i++ )); do
    if ! kill -0 "$LOG_PID" 2>/dev/null; then
      break
    fi
    sleep 0.1
  done
}

# ----------------------------- 系统检测 ---------------------------------------
require_root_tty() {
  [[ $EUID -eq 0 ]] || die "请以 root 身份运行（可先执行 sudo -i 切换到 root）。"
  { true </dev/tty; } 2>/dev/null || die "请在交互式终端中运行：将脚本保存到服务器后执行 bash deploy.sh。"
}

detect_os() {
  local info id ver
  # shellcheck disable=SC1091
  info="$(. /etc/os-release 2>/dev/null; printf '%s|%s|%s' "${ID:-}" "${VERSION_ID:-}" "${PRETTY_NAME:-未知系统}")" || info=""
  IFS='|' read -r id ver OS_PRETTY <<< "$info"
  case "${id}:${ver}" in
    debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) OS_FAMILY=debian ;;
    almalinux:9|almalinux:9.*|almalinux:10|almalinux:10.*) OS_FAMILY=rhel ;;
    *) die "不支持当前系统：${OS_PRETTY}。支持：${OS_SUPPORTED}。" ;;
  esac
  command -v systemctl >/dev/null 2>&1 || die "需要由 systemd 管理的系统。"
  info "系统：${OS_PRETTY}"
}

pkg_installed() {
  if [[ "$OS_FAMILY" == rhel ]]; then
    # --whatprovides：AlmaLinux 默认安装的 curl-minimal 也算已安装
    rpm -q --whatprovides "$1" >/dev/null 2>&1
  else
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == "install ok installed" ]]
  fi
}

# 系统后台更新（apt-daily、unattended-upgrades）或其他 apt / dpkg 进程是否在运行
apt_busy() {
  local unit state
  for unit in apt-daily.service apt-daily-upgrade.service; do
    state="$(systemctl show -p ActiveState --value "$unit" 2>/dev/null)" || state=""
    case "$state" in active|activating|deactivating|reloading) return 0 ;; esac
  done
  command -v pgrep >/dev/null 2>&1 && pgrep -x 'apt|apt-get|dpkg' >/dev/null 2>&1
}

# 刚开机的系统常在后台更新软件源，等它结束后再操作，避免 apt 因锁定而失败
wait_apt_idle() {
  local waited=0
  if ! apt_busy; then
    return 0
  fi
  info "系统正在后台更新软件包，等待结束（最长 15 分钟）……"
  while apt_busy; do
    if (( waited >= 900 )); then
      die "后台更新超过 15 分钟仍未结束，系统未修改。请稍后重新执行 bash deploy.sh。"
    fi
    sleep 5
    waited=$(( waited + 5 ))
  done
  ok "后台更新已结束"
}

# 安装尚未安装的软件包
install_missing() {
  local p
  local -a missing=()
  for p in "$@"; do
    if ! pkg_installed "$p"; then missing+=("$p"); fi
  done
  if (( ${#missing[@]} == 0 )); then
    ok "依赖已就绪"
    return 0
  fi
  info "安装依赖：${missing[*]}"
  if [[ "$OS_FAMILY" == rhel ]]; then
    dnf -y --setopt=install_weak_deps=False install "${missing[@]}" </dev/null || die "依赖安装失败（见上方 dnf 输出）。"
  else
    wait_apt_idle
    apt-get "${APT_OPTS[@]}" update </dev/null || warn "软件源更新失败（见上方 apt 输出），继续尝试安装。"
    apt-get "${APT_OPTS[@]}" install -y --no-install-recommends "${missing[@]}" </dev/null || die "依赖安装失败（见上方 apt 输出）。"
  fi
  ok "依赖已安装"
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
      [[ "$p" != "$r" ]] || die "SSH 端口 ${p} 与 Dokploy / Docker 使用的端口冲突，请先更换 SSH 端口。"
    done
  done
}

# 是否为公网 IPv4（排除内网、CGNAT、回环、链路本地、组播与保留地址）
is_public_v4() {
  local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])' a b c
  [[ "$1" =~ ^${o}\.${o}\.${o}\.${o}$ ]] || return 1
  a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}; c=${BASH_REMATCH[3]}
  if (( a == 0 || a == 10 || a == 127 || a >= 224 )); then return 1; fi
  case "${a}.${b}" in
    169.254|192.168|198.18|198.19) return 1 ;;
    100.*) if (( b >= 64 && b <= 127 )); then return 1; fi ;;
    172.*) if (( b >= 16 && b <= 31 )); then return 1; fi ;;
  esac
  case "${a}.${b}.${c}" in
    192.0.0|192.0.2|192.88.99|198.51.100|203.0.113) return 1 ;;
  esac
  return 0
}

# 本机网卡上的公网 IPv4：默认路由使用的地址优先，其次是其他网卡上的地址；没有时返回 1
nic_public_v4() {
  local ip
  while read -r ip; do
    if is_public_v4 "$ip"; then
      printf '%s' "$ip"
      return 0
    fi
  done < <(
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}' || true
    ip -4 -o addr show scope global 2>/dev/null | awk '{split($4, p, "/"); print p[1]}' || true
  )
  return 1
}

# 公网出口 IPv4（云服务器常见 NAT，网卡上只有内网地址）：依次查询多个外部服务，
# 其中 4.ipw.cn、myip.ipip.net 在中国大陆可用；全部失败时返回 1
query_public_v4() {
  local url text ip
  for url in https://api.ipify.org https://4.ipw.cn https://myip.ipip.net https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    if command -v curl >/dev/null 2>&1; then
      text="$(curl --noproxy '*' -4 -fsS --connect-timeout 3 --max-time 5 "$url" 2>/dev/null)" || continue
    elif command -v wget >/dev/null 2>&1; then
      text="$(wget --no-proxy -4 -qO- -T 5 -t 1 "$url" 2>/dev/null)" || continue
    else
      return 1
    fi
    while read -r ip; do
      if is_public_v4 "$ip"; then
        printf '%s' "$ip"
        return 0
      fi
    done < <(grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' <<< "$text" || true)
  done
  return 1
}

# 服务器公网 IPv4，用于生成在本地电脑执行的 SSH 隧道命令
resolve_server_ip() {
  if SERVER_IP="$(nic_public_v4)"; then
    return 0
  fi
  info "本机网卡无公网 IPv4，正在查询公网出口地址……"
  if SERVER_IP="$(query_public_v4)"; then
    info "公网出口地址：${SERVER_IP}"
    return 0
  fi
  warn "公网出口地址查询失败，请手动输入。"
  while true; do
    read_line "服务器公网 IPv4（请与服务商控制台核对）: " SERVER_IP
    if is_public_v4 "$SERVER_IP"; then
      break
    fi
    warn "请输入有效的公网 IPv4 地址。"
  done
}

# Dokploy 是否已安装（重新运行脚本时跳过安装）：Docker Swarm 中存在 dokploy 服务
dokploy_installed() {
  command -v docker >/dev/null 2>&1 || return 1
  docker service ls --format '{{.Name}}' 2>/dev/null | grep -x dokploy >/dev/null
}

# ----------------------------- 防火墙 -----------------------------------------
detect_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep "^Status: active" >/dev/null; then
    FW_MODE=UFW
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    FW_MODE=firewalld
  fi
}

print_cloud_rules() {
  echo
  hint "服务商云防火墙 / 安全组需放行的入站规则："
  hint "协议   端口    要求 / 用途"
  printf '  %-6s %-7s %s\n' TCP "$SSH_PORT" "必须：SSH" TCP 80 "必须：HTTP" TCP 443 "必须：HTTPS" UDP 443 "可选：HTTP/3"
  hint "不要放行 TCP 3000：首个访问 Dokploy 面板的用户将成为管理员。"
}

# 公网网卡：IPv4 与 IPv6 默认路由所在的网卡（去重）
public_interfaces() {
  { ip -4 route show default 2>/dev/null; ip -6 route show default 2>/dev/null; } \
    | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u
}

render_guard_rules() {
  local nic list=""
  while read -r nic; do
    list+="${list:+, }\"${nic}\""
  done < <(public_interfaces)
  [[ -n "$list" ]] || return 1
  cat <<EOF
# 由 deploy.sh 管理：拦截公网访问 Dokploy 面板（3000 端口）
table inet ${GUARD_TABLE}
delete table inet ${GUARD_TABLE}
table inet ${GUARD_TABLE} {
  chain prerouting {
    type filter hook prerouting priority raw; policy accept;
    iifname { ${list} } tcp dport 3000 drop
  }
}
EOF
}

guard_active() {
  nft list table inet "$GUARD_TABLE" 2>/dev/null | grep 'tcp dport 3000 drop' >/dev/null
}

setup_guard() {
  local nft_bin
  step "拦截公网访问 3000 端口"
  render_guard_rules > "$GUARD_RULES" || die "未识别到公网网卡，无法拦截 3000 端口，未安装 Dokploy。"
  nft_bin="$(command -v nft)" || die "缺少 nft，无法拦截 3000 端口，未安装 Dokploy。"
  cat > "$GUARD_UNIT" <<EOF
[Unit]
Description=Block public access to the Dokploy panel (deploy.sh)
DefaultDependencies=no
After=local-fs.target nftables.service
Before=network-pre.target docker.service shutdown.target
Wants=network-pre.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${nft_bin} -f ${GUARD_RULES}
ExecStop=${nft_bin} delete table inet ${GUARD_TABLE}

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$GUARD_RULES" "$GUARD_UNIT"
  if command -v restorecon >/dev/null 2>&1; then restorecon "$GUARD_RULES" "$GUARD_UNIT" || true; fi
  systemctl daemon-reload
  systemctl enable dokploy-guard.service >/dev/null 2>&1 || die "无法设置 dokploy-guard 开机启动，未安装 Dokploy。"
  systemctl restart dokploy-guard.service || die "3000 端口拦截规则加载失败，未安装 Dokploy。查看日志：journalctl -u dokploy-guard -n 50。"
  guard_active || die "3000 端口拦截规则未生效，未安装 Dokploy。"
  ok "已拦截公网访问 3000 端口，重启后仍然有效"
}

# 本机防火墙已启用时放行 80、443
setup_firewall() {
  if [[ "$FW_MODE" == none ]]; then
    return 0
  fi
  step "配置防火墙（${FW_MODE}）"
  if [[ "$FW_MODE" == UFW ]]; then
    ufw allow 80/tcp comment 'HTTP (Dokploy)' >/dev/null
    ufw allow 443/tcp comment 'HTTPS (Dokploy)' >/dev/null
    ufw allow 443/udp comment 'HTTP/3 (Dokploy)' >/dev/null
  else
    firewall-cmd --permanent --add-service=http --add-service=https --add-port=443/udp >/dev/null
    firewall-cmd --reload >/dev/null
  fi
  ok "${FW_MODE} 已放行：TCP 80、443，UDP 443"
}

# ----------------------------- 配置摘要 ---------------------------------------
print_plan() {
  frame_open "配置摘要"
  echo "  系统         : ${OS_PRETTY}"
  echo "  服务器地址   : ${SERVER_IP}（用于生成 SSH 隧道命令）"
  echo "  面板保护     : 拦截公网访问 3000 端口"
  if [[ "$FW_MODE" == none ]]; then
    echo "  本机防火墙   : 未启用"
  else
    echo "  本机防火墙   : ${FW_MODE} 已启用，放行 TCP 80、443，UDP 443"
  fi
  echo "  Dokploy      : 官方安装脚本 ${DOKPLOY_URL}"
  echo "  面板访问     : SSH 隧道，本地浏览器打开 http://localhost:3000"
  frame_close
  print_cloud_rules
}

install_packages() {
  step "安装依赖"
  if [[ "$OS_FAMILY" == rhel ]]; then
    install_missing curl ca-certificates nftables iproute
  else
    install_missing curl ca-certificates nftables iproute2
  fi
}

install_dokploy() {
  local busy="" p
  step "安装 Dokploy"
  if dokploy_installed; then
    DOKPLOY_STATE=existing
    ok "Dokploy 已安装，跳过安装"
    return 0
  fi
  for p in 80 443 3000; do
    if port_listening "$p"; then busy+="${busy:+、}${p}"; fi
  done
  if [[ -n "$busy" ]]; then
    DOKPLOY_FAIL="端口 ${busy} 已被其他程序占用"
  elif curl -fsSL "$DOKPLOY_URL" | sh; then
    DOKPLOY_STATE=installed
    ok "Dokploy 已安装"
  else
    DOKPLOY_FAIL="官方安装脚本执行失败（见上方输出）"
  fi
  if [[ -n "$DOKPLOY_FAIL" ]]; then
    DOKPLOY_STATE=failed
    warn "Dokploy 未安装：${DOKPLOY_FAIL}。"
    return 0
  fi
  guard_active || warn "3000 端口拦截规则未生效，请执行 systemctl restart dokploy-guard。"
}

# Dokploy 的 2FA 与 HTTPS 证书依赖准确的系统时间
check_time_sync() {
  local status
  step "检查时间同步"
  for _ in $(seq 1 15); do
    status="$(timedatectl status 2>/dev/null || true)"
    if grep -qiE '(System clock|NTP) synchronized: yes' <<<"$status"; then
      TIME_SYNCED=true
      ok "系统时间已同步"
      return 0
    fi
    sleep 2
  done
  warn "系统时间尚未同步，处理方法见部署结束时的说明。"
}

print_summary() {
  local port_opt="" title="部署完成" color="$GREEN$BOLD"
  if [[ "$SSH_PORT" != 22 ]]; then port_opt="-p ${SSH_PORT} "; fi
  if [[ "$DOKPLOY_STATE" == failed ]]; then title="部署未完成"; color="$YELLOW$BOLD"; fi

  frame_open "$title" "$color"
  if [[ "$DOKPLOY_STATE" == failed ]]; then
    echo "  Dokploy      : 未安装（${DOKPLOY_FAIL}）"
  else
    echo "  Dokploy      : 已安装"
  fi
  echo "  面板保护     : 已拦截公网访问 3000 端口（查看规则：nft list table inet ${GUARD_TABLE}）"
  case "$FW_MODE" in
    UFW) echo "  本机防火墙   : UFW（查看规则：ufw status）" ;;
    firewalld) echo "  本机防火墙   : firewalld（查看规则：firewall-cmd --list-all）" ;;
    *) echo "  本机防火墙   : 未启用" ;;
  esac
  if [[ "$TIME_SYNCED" == true ]]; then
    echo "  时间同步     : 正常"
  else
    echo "  时间同步     : 未同步"
  fi
  echo "  日志文件     : ${LOG_FILE}"
  print_cloud_rules

  echo
  echo "下一步："
  if [[ "$DOKPLOY_STATE" == failed ]]; then
    hint "1. 排除上述问题后，重新执行 bash deploy.sh。"
  else
    hint "1. 在服务商云防火墙 / 安全组按上表放行入站端口。"
    hint "2. 在本地电脑执行以下命令，使用面板期间保持该窗口开启："
    cmd "ssh ${port_opt}-L 3000:localhost:3000 root@${SERVER_IP}"
    hint "3. 在本地浏览器打开 http://localhost:3000，创建管理员账号。"
    hint "4. 在面板的 Profile 中开启 2FA。"
    sub "使用限制"
    hint "- 不要为面板绑定域名，否则面板会经 443 端口对公网开放"
    hint "- 不要在面板中执行 Disable Port 3000，否则 SSH 隧道无法访问面板"
    hint "- 应用可正常绑定域名并启用 HTTPS"
    hint "- Webhook 自动部署不可用，需在面板中手动部署"
    hint "- 创建数据库时 External Port 须留空：Docker 发布的端口不受 UFW / firewalld 限制"
  fi
  if [[ "$TIME_SYNCED" != true ]]; then
    echo
    warn "系统时间尚未同步。Dokploy 的 2FA 与 HTTPS 证书依赖准确的系统时间。"
    hint "- 稍后执行 timedatectl 检查，System clock synchronized 应为 yes"
    hint "- 仍未同步时，检查服务商云防火墙 / 安全组是否拦截 NTP 响应（入站 UDP，源端口 123）"
  fi
  frame_close "$color"
}

# ----------------------------- 主流程 -----------------------------------------
main() {
  banner "Dokploy 一键部署"

  step "准备工作"
  detect_os
  detect_ssh_port
  resolve_server_ip
  detect_firewall
  print_plan
  ask_yn "开始部署？" Y || { info "已取消，系统未修改"; exit 0; }

  start_logging
  install_packages
  setup_guard
  setup_firewall
  install_dokploy
  check_time_sync
  print_summary
}

trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR
trap on_interrupt INT TERM
trap flush_log EXIT

if [[ "${DEPLOY_LIB:-0}" != 1 ]]; then
  require_root_tty
  main
fi
