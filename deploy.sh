#!/usr/bin/env bash
# =============================================================================
#  deploy.sh — VPS 一键初始化 + Dokploy 部署脚本
#  支持系统：Debian / Ubuntu（自动检测）
#
#  功能：
#    1. 系统检测与版本建议（基于 Dokploy 官方测试列表）
#    2. 系统更新（更新软件源并升级所有软件包）
#    3. 防火墙：云防火墙（服务商提供，推荐）/ UFW / 两者同时使用
#    4. SSH 加固：密钥登录（推荐，确认密钥可用后关闭密码登录）或 root 密码登录
#    5. Fail2Ban（按登录方式采用不同强度的配置）
#    6. 自动安全更新；云防火墙模式下优先从 KVM 宿主机同步时间
#    7. 安装 Dokploy（面板只通过 SSH 隧道访问，不对公网开放）
#    8. 部署结束后列出云防火墙规则、私钥下载方法与本地 SSH 配置
#
#  用法（以 root 登录后执行）：
#    bash deploy.sh
#  注意：请先将脚本保存到服务器再执行，不支持 curl ... | bash 方式（交互输入会失效）。
# =============================================================================

set -euo pipefail
# 异常退出时显示行号和命令，便于排查
trap 'echo -e "\n\033[0;31m[错误]\033[0m 脚本在第 ${LINENO} 行异常退出，命令：${BASH_COMMAND}" >&2' ERR

# ============================ 固定配置（不交互）=============================
# Fail2Ban 白名单：列表中的 IP 认证失败不会被封禁。多个 IP 用空格分隔，默认为空
F2B_WHITELIST=""
# 本地 SSH 配置中的主机别名：配置完成后用 ssh vps 即可登录
SSH_ALIAS="vps"
# 由服务器生成密钥时的文件名（服务器上临时保存为 /root/<文件名>，启用密钥登录后删除）
KEY_NAME="vps_ed25519"
# 密码登录可用期间使用的 Fail2Ban 严格配置：maxretry findtime bantime maxtime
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
# 输出一行供用户复制执行的命令（原样输出，不解释反斜杠）
cmd()   { printf '      %s\n' "$1"; }

# 读取输入（带默认值）
ask() {
  # 用法：ask "提示文字" "默认值" 变量名
  local prompt="$1" default="$2" __var="$3" reply
  read -rp "$(echo -e "${BOLD}?${NC} ${prompt} [默认: ${default}]: ")" reply </dev/tty || true
  printf -v "$__var" '%s' "${reply:-$default}"
}

# 是/否选择，返回 0 表示是，1 表示否
ask_yn() {
  # 用法：ask_yn "提示文字" Y|N
  local prompt="$1" default="$2" reply hint
  if [[ "$default" == "Y" ]]; then hint="Y/n"; else hint="y/N"; fi
  read -rp "$(echo -e "${BOLD}?${NC} ${prompt} [${hint}]: ")" reply </dev/tty || true
  reply="${reply:-$default}"
  [[ "$reply" =~ ^[Yy]$ ]]
}

# 将 Fail2Ban 时间格式转换为中文显示，例如 1h → 1 小时，1d → 1 天
human_time() {
  local v="$1" n="${1%[smhdw]}" u="${1: -1}"
  case "$u" in
    s) echo "${n} 秒" ;; m) echo "${n} 分钟" ;; h) echo "${n} 小时" ;;
    d) echo "${n} 天" ;; w) echo "${n} 周" ;; *) echo "${v} 秒" ;;
  esac
}

# 检查指定 TCP 端口是否处于监听状态
port_listening() { [[ -n "$(ss -ltnH "sport = :$1" 2>/dev/null)" ]]; }

# sshd 配置中的全部端口（Port 指令可重复出现，sshd 会同时监听所有端口）
sshd_ports() { { sshd -T 2>/dev/null || true; } | awk '/^port /{print $2}' | sort -un | xargs; }

# 查找 KVM 虚拟 PTP 时钟设备（可直接读取宿主机时间，不需要任何网络端口）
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
[[ -e /dev/tty ]] || die "未检测到交互终端，请将脚本保存到服务器后使用 bash deploy.sh 执行。"
[[ -r /etc/os-release ]] || die "无法识别操作系统。"
# shellcheck disable=SC1091
. /etc/os-release
OS_ID="${ID:-unknown}"
OS_VER="${VERSION_ID:-unknown}"

clear || true
echo -e "${BOLD}"
echo "=============================================================="
echo "   VPS 初始化 + Dokploy 一键部署"
echo "=============================================================="
echo -e "${NC}"

# ----------------------------- 系统版本建议 -----------------------------------
step "系统检测"
echo "  当前系统：${PRETTY_NAME:-未知}"
echo
echo "  Dokploy 官方测试过的系统（据 Dokploy 文档，2026 年 12 月查阅）："
echo "    Ubuntu : 24.04 / 23.10 / 22.04 / 20.04 / 18.04"
echo "    Debian : 12 / 11 / 10"
echo
echo -e "  ${BOLD}推荐：Ubuntu 24.04 LTS${NC}（经 Dokploy 官方测试，标准安全维护至 2029 年）"
echo

OS_OK=true
case "$OS_ID" in
  ubuntu)
    case "$OS_VER" in
      24.04) ok "Ubuntu 24.04 LTS：推荐版本。" ;;
      22.04) ok "Ubuntu 22.04 LTS：官方测试版本，标准维护至 2027 年 4 月（新安装建议使用 24.04）。" ;;
      26.04) warn "Ubuntu 26.04 LTS 为较新版本，尚未列入 Dokploy 官方测试列表，可能存在兼容性问题。"; OS_OK=false ;;
      23.10) warn "Ubuntu 23.10 为非 LTS 版本，已停止维护，不再提供安全更新。建议重装为 24.04。"; OS_OK=false ;;
      20.04|18.04) warn "Ubuntu ${OS_VER} 已结束标准维护。建议重装为 24.04。"; OS_OK=false ;;
      *) warn "Ubuntu ${OS_VER} 不在 Dokploy 官方测试列表中，可能存在兼容性问题。"; OS_OK=false ;;
    esac
    ;;
  debian)
    case "$OS_VER" in
      12) ok "Debian 12：官方测试版本。常规安全支持已于 2026 年 6 月结束，现由 Debian LTS 提供安全更新至 2028 年 6 月。" ;;
      13) warn "Debian 13 为当前稳定版，但尚未列入 Dokploy 官方测试列表，可能存在兼容性问题。"; OS_OK=false ;;
      11|10) warn "Debian ${OS_VER} 已结束维护，不再提供安全更新。建议重装为 Ubuntu 24.04。"; OS_OK=false ;;
      *) warn "Debian ${OS_VER} 不在 Dokploy 官方测试列表中，可能存在兼容性问题。"; OS_OK=false ;;
    esac
    ;;
  *)
    die "本脚本仅支持 Debian 和 Ubuntu，当前系统：${PRETTY_NAME:-未知}"
    ;;
esac

if [[ "$OS_OK" != true ]]; then
  echo "  如需重装，请在服务商控制台中将系统重装为推荐版本。"
  ask_yn "是否继续在当前系统上部署？" N || exit 1
fi

# sshd -T / sshd -t 需要此目录存在
mkdir -p /run/sshd
# 记录当前 SSH 端口，用于配置失败时回退
ORIG_SSH_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | head -n1 || true)"
ORIG_SSH_PORT="${ORIG_SSH_PORT:-22}"

# 当前 SSH 会话的客户端 IP：密钥登录测试期间临时加入 Fail2Ban 白名单，避免误封自己
CLIENT_IP="${SSH_CONNECTION:-}"
CLIENT_IP="${CLIENT_IP%% *}"
[[ "$CLIENT_IP" =~ ^[0-9a-fA-F.:]+$ ]] || CLIENT_IP=""

echo
echo "以下共 5 项设置，直接按 Enter 将使用 [默认值]。"
echo "是/否选项中，大写字母为默认值：[Y/n] 默认为是，[y/N] 默认为否。"
echo "设置完成后将显示配置摘要，确认后才会修改系统。"

# ----------------------------- 交互设置 ---------------------------------------
step "1/5 Dokploy"
echo "  Dokploy 面板只通过 SSH 隧道访问，不绑定域名，不对公网开放。"
INSTALL_DOKPLOY=true
ask_yn "是否安装 Dokploy？" Y || INSTALL_DOKPLOY=false

step "2/5 防火墙方式"
echo "  1) 仅使用云防火墙（推荐；即服务商控制台中的防火墙 / 安全组）"
echo "       在 VPS 外部过滤流量，Docker 无法绕过；部署结束后将列出需放行的规则"
if [[ "$INSTALL_DOKPLOY" == true ]]; then
  echo "  2) 仅使用 UFW（服务商不提供云防火墙时选择）"
  echo "       Docker 对外开放的端口会绕过 UFW；脚本会额外拦截公网访问 Dokploy 面板端口 3000"
else
  echo "  2) 仅使用 UFW（服务器内部防火墙）"
  echo "       Docker 容器对外开放的端口会绕过 UFW，UFW 仅对非 Docker 服务（如 SSH）有效"
fi
echo "  3) 两者同时使用（双层防护；修改端口时需同步修改两处）"
while true; do
  ask "请选择" "1" FW_MODE
  case "$FW_MODE" in
    1) USE_CLOUD_FW=true;  USE_UFW=false; break ;;
    2) USE_CLOUD_FW=false; USE_UFW=true;  break ;;
    3) USE_CLOUD_FW=true;  USE_UFW=true;  break ;;
    *) warn "无效的选项：$FW_MODE" ;;
  esac
done

step "3/5 SSH 端口"
echo "  将 SSH 改为非 22 端口可显著减少自动化扫描（非必需）。"
echo "  建议范围：10000–65000。"
ask "SSH 端口" "$ORIG_SSH_PORT" SSH_PORT
if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
  die "无效的端口号：$SSH_PORT"
fi
if [[ "$SSH_PORT" =~ ^(80|443|3000|2377|7946|4789)$ ]]; then
  die "端口 $SSH_PORT 为 Dokploy / Docker 所用，请使用其他端口。"
fi

# 读取并校验用户粘贴的公钥
read_pubkey() {
  local tmp
  while true; do
    read -rp "$(echo -e "${BOLD}?${NC} 请粘贴公钥（一整行）: ")" USER_PUBKEY </dev/tty || true
    USER_PUBKEY="$(printf '%s' "$USER_PUBKEY" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    if [[ -z "$USER_PUBKEY" ]]; then
      warn "未输入公钥。"
      continue
    fi
    if [[ "$USER_PUBKEY" == *"PRIVATE KEY"* ]]; then
      warn "您粘贴的是私钥！私钥不能外传，请粘贴 .pub 文件中的公钥。"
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
    warn "公钥格式无效，请重新粘贴（应为一整行，例如 ssh-ed25519 AAAA... 备注）。"
  done
  # 推测本地私钥的默认文件名，用于显示登录命令
  case "$(awk '{print $1}' <<<"$USER_PUBKEY")" in
    ssh-rsa)                    LOCAL_KEY_FILE="id_rsa" ;;
    ecdsa-sha2-*)               LOCAL_KEY_FILE="id_ecdsa" ;;
    sk-ssh-ed25519@openssh.com) LOCAL_KEY_FILE="id_ed25519_sk" ;;
    sk-ecdsa-sha2-*)            LOCAL_KEY_FILE="id_ecdsa_sk" ;;
    *)                          LOCAL_KEY_FILE="id_ed25519" ;;
  esac
}

step "4/5 SSH 登录方式"
echo "  1) 密钥登录（推荐）：确认密钥可用后关闭 SSH 密码登录，暴力破解将无从下手"
echo "  2) root 密码登录：保留密码登录，依靠 Fail2Ban 限制尝试次数"
while true; do
  ask "请选择" "1" LOGIN_MODE
  case "$LOGIN_MODE" in
    1) USE_KEY=true;  break ;;
    2) USE_KEY=false; break ;;
    *) warn "无效的选项：$LOGIN_MODE" ;;
  esac
done

GEN_KEY=false
USER_PUBKEY=""
USER_PUBKEY_DESC=""
KEY_FP=""
LOCAL_KEY_FILE=""
if [[ "$USE_KEY" == true ]]; then
  echo
  echo "  密钥来源："
  echo "    1) 由服务器生成新密钥（推荐）：部署过程中会显示私钥的下载步骤"
  echo "    2) 使用自己已有的密钥：粘贴公钥内容（.pub 文件中的一行，以 ssh-ed25519、ssh-rsa 等开头）"
  while true; do
    ask "请选择" "1" KEY_SOURCE
    case "$KEY_SOURCE" in
      1) GEN_KEY=true; LOCAL_KEY_FILE="$KEY_NAME"; break ;;
      2) GEN_KEY=false; break ;;
      *) warn "无效的选项：$KEY_SOURCE" ;;
    esac
  done
  if [[ "$GEN_KEY" == false ]]; then
    read_pubkey
    ok "公钥有效：${USER_PUBKEY_DESC}"
  fi
  echo
  echo "  说明："
  echo "    - 在您确认密钥能成功登录之前，密码登录会一直保留，不会把您锁在门外。"
  echo "    - 关闭 SSH 密码登录后，root 密码仍用于服务商控制台的 VNC / 网页控制台登录，请妥善保存。"
fi

step "5/5 Fail2Ban"
if [[ "$USE_KEY" == true ]]; then
  # 密钥登录下暴力破解已无可能，Fail2Ban 主要用于拦截扫描、减少日志噪音
  F2B_MAXRETRY=5
  F2B_FINDTIME="10m"
  F2B_BANTIME="1h"
  F2B_MAXTIME="1w"
  echo "  默认配置（密钥登录下暴力破解已无可能，Fail2Ban 主要用于拦截扫描，采用宽松配置）："
else
  F2B_MAXRETRY="${F2B_STRICT[0]}"
  F2B_FINDTIME="${F2B_STRICT[1]}"
  F2B_BANTIME="${F2B_STRICT[2]}"
  F2B_MAXTIME="${F2B_STRICT[3]}"
  echo "  默认配置（密码登录下 Fail2Ban 是防暴力破解的关键，采用严格配置）："
fi
echo "    - 同一 IP 在 $(human_time "$F2B_FINDTIME")内认证失败 ${F2B_MAXRETRY} 次，封禁该 IP $(human_time "$F2B_BANTIME")"
echo "    - 同一 IP 重复违规时封禁时长翻倍，最长 $(human_time "$F2B_MAXTIME")"
if [[ "$USE_KEY" == true ]]; then
  echo "    - 密码登录关闭之前，临时使用严格配置"
fi
if ! ask_yn "是否使用默认配置？" Y; then
  ask "允许失败次数 maxretry" "$F2B_MAXRETRY" F2B_MAXRETRY
  ask "统计时间窗 findtime（单位 s/m/h/d/w，如 10m、1h）" "$F2B_FINDTIME" F2B_FINDTIME
  ask "封禁时长 bantime（单位 s/m/h/d/w，如 1h、1d）" "$F2B_BANTIME" F2B_BANTIME
  [[ "$F2B_MAXRETRY" =~ ^[1-9][0-9]*$ ]] || die "无效的 maxretry：$F2B_MAXRETRY"
  [[ "$F2B_FINDTIME" =~ ^[0-9]+[smhdw]?$ ]] || die "无效的 findtime：$F2B_FINDTIME"
  [[ "$F2B_BANTIME"  =~ ^[0-9]+[smhdw]?$ ]] || die "无效的 bantime：$F2B_BANTIME"
fi

# ----------------------------- 云防火墙规则 -----------------------------------
print_cloud_rules() {
  local fmt='  %-3s %-12s %-10s %-9s %-10s %s\n'
  echo -e "${BOLD}  云防火墙（服务商控制台中的防火墙 / 安全组）需放行以下入站规则：${NC}"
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
  printf "$fmt" "5" "SSH-old" "Inbound" "TCP" "$ORIG_SSH_PORT" "临时"
  fi
  }
  echo
  echo "  各规则用途："
  echo "    1-3  SSH 登录、HTTP（含 Let's Encrypt 证书验证）、HTTPS 网站访问"
  echo "    4    HTTP/3，仅在启用 HTTP/3 时需要"
  if [[ "$SSH_PORT" != "$ORIG_SSH_PORT" ]]; then
  echo "    5    原 SSH 端口，确认新端口 ${SSH_PORT} 可登录后删除"
  fi
  echo
  echo "  填写说明："
  echo "    - 来源地址填任意（0.0.0.0/0 和 ::/0），规则动作为允许（ACCEPT / Allow）"
  echo "    - 其他入站流量默认拒绝；出站流量需全部放行，否则系统更新和 Docker 镜像下载会失败"
  echo "    - 配置完成后，确认防火墙已应用到本服务器并处于启用状态"
  echo
  echo "  无需开放："
  echo "    - TCP 3000：Dokploy 面板只通过 SSH 隧道访问，不对公网开放"
  echo "    - UDP 123（NTP）：时间同步方式见部署结束时的检查结果"
  echo "    - ICMP（ping）：按需放行，不影响部署"
}

# ----------------------------- 配置摘要 ---------------------------------------
echo
echo -e "${BOLD}==================== 配置摘要 ====================${NC}"
echo "  系统           : ${PRETTY_NAME}"
echo "  系统更新       : 更新软件源并升级所有软件包"
if [[ "$INSTALL_DOKPLOY" == true ]]; then
  echo "  安装 Dokploy   : 是（面板只通过 SSH 隧道访问，不绑定域名）"
else
  echo "  安装 Dokploy   : 否"
fi
case "$FW_MODE" in
  1) echo "  防火墙         : 仅云防火墙（需在服务商控制台中手动配置）" ;;
  2) echo "  防火墙         : 仅 UFW（开放 ${SSH_PORT}/tcp、80/tcp、443/tcp）" ;;
  3) echo "  防火墙         : 云防火墙 + UFW（UFW 开放 ${SSH_PORT}/tcp、80/tcp、443/tcp）" ;;
esac
if [[ "$USE_UFW" == true && "$INSTALL_DOKPLOY" == true ]]; then
  echo "                   并在 UFW 中拦截公网访问 Docker 发布的 3000 端口（Dokploy 面板）"
fi
if [[ "$SSH_PORT" == "$ORIG_SSH_PORT" ]]; then
  echo "  SSH 端口       : ${SSH_PORT}（不变）"
else
  echo "  SSH 端口       : ${ORIG_SSH_PORT} → ${SSH_PORT}"
fi
if [[ "$USE_KEY" == true ]]; then
  if [[ "$GEN_KEY" == true ]]; then
    echo "  SSH 登录方式   : 密钥登录（由服务器生成密钥，部署过程中下载私钥）"
  else
    echo "  SSH 登录方式   : 密钥登录（使用已有公钥 ${USER_PUBKEY_DESC}）"
  fi
  echo "                   确认密钥可登录后关闭 SSH 密码登录；确认之前密码登录保持可用"
else
  echo "  SSH 登录方式   : root + 密码（每次连接最多尝试 3 次密码）"
fi
echo "  Fail2Ban       : 同一 IP 在 $(human_time "$F2B_FINDTIME")内认证失败 ${F2B_MAXRETRY} 次，封禁该 IP $(human_time "$F2B_BANTIME")（重复违规翻倍，最长 $(human_time "$F2B_MAXTIME")）"
if [[ "$USE_KEY" == true ]]; then
  echo "                   密码登录关闭之前临时使用严格配置（$(human_time "${F2B_STRICT[1]}")内失败 ${F2B_STRICT[0]} 次，封禁 $(human_time "${F2B_STRICT[2]}")）"
fi
echo "  白名单         : ${F2B_WHITELIST:-无}"
echo "  自动安全更新   : 开启"
if [[ "$USE_CLOUD_FW" == true ]]; then
  echo "  时间同步       : 若本机支持，从 KVM 宿主机同步时间（不受云防火墙影响）"
fi
echo -e "${BOLD}==================================================${NC}"

if [[ "$USE_CLOUD_FW" == true ]]; then
  echo
  print_cloud_rules
  if [[ "$SSH_PORT" != "$ORIG_SSH_PORT" ]]; then
    echo
    echo -e "${RED}${BOLD}  SSH 端口将修改为 ${SSH_PORT}。${NC}"
    echo -e "${RED}  若云防火墙已启用，须先在云防火墙中放行 TCP ${SSH_PORT}，否则当前连接断开后将无法登录。${NC}"
    ask_yn "是否已在云防火墙中放行 TCP ${SSH_PORT}（或云防火墙尚未启用）？" N \
      || { info "已取消，系统未作任何修改。请完成云防火墙配置后再执行。"; exit 0; }
  fi
fi

# 安装 Dokploy：要求先启用云防火墙，避免 3000 端口在安装后暴露于公网
if [[ "$USE_CLOUD_FW" == true && "$INSTALL_DOKPLOY" == true ]]; then
  echo
  echo -e "${RED}${BOLD}  Dokploy 安装完成后，首个访问 3000 端口的人即可注册为管理员。${NC}"
  echo -e "${RED}  云防火墙生效前，3000 端口对公网开放，因此须先完成云防火墙配置，并确认已应用到本服务器。${NC}"
  ask_yn "云防火墙是否已按上表配置完成并已生效？" N \
    || { info "已取消，系统未作任何修改。请先完成云防火墙配置后再执行。"; exit 0; }
fi

echo
ask_yn "确认开始部署？" Y || { info "已取消，系统未作任何修改。"; exit 0; }

# 以下输出同时写入日志
exec > >(tee -a "$LOG_FILE") 2>&1
info "日志文件：$LOG_FILE"

export DEBIAN_FRONTEND=noninteractive
APT_OPTS=(-y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")

# ----------------------------- 1. 系统更新 ------------------------------------
step "系统更新（可能需要数分钟）"
PKGS=(curl ca-certificates fail2ban python3-systemd nftables unattended-upgrades)
if [[ "$USE_UFW" == true ]]; then
  PKGS+=(ufw)
fi
VIRT="$(systemd-detect-virt 2>/dev/null || true)"
# KVM 虚拟化的 VPS 安装 Guest Agent 后，服务商控制台可执行正常关机与一致性快照（不支持时自动忽略）
if [[ "$VIRT" == "kvm" ]]; then
  PKGS+=(qemu-guest-agent)
fi

# 部分云防火墙会拦截 NTP 回包：在 KVM 上优先通过 ptp_kvm 从宿主机时钟同步时间（chrony），无需网络端口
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
  step "配置时间同步（从 KVM 宿主机时钟同步）"
  PTP_LINE="refclock PHC ${PTP_DEV} poll 2"
  echo "ptp_kvm" > /etc/modules-load.d/ptp_kvm.conf
  if grep -qE '^\s*confdir\s+/etc/chrony/conf\.d' /etc/chrony/chrony.conf 2>/dev/null; then
    mkdir -p /etc/chrony/conf.d
    printf '# 由 deploy.sh 生成：从 KVM 宿主机时钟同步时间，不依赖 NTP 网络流量\n%s\n' "$PTP_LINE" \
      > /etc/chrony/conf.d/ptp-kvm.conf
  elif ! grep -qF "$PTP_LINE" /etc/chrony/chrony.conf 2>/dev/null; then
    printf '\n# 由 deploy.sh 添加：从 KVM 宿主机时钟同步时间，不依赖 NTP 网络流量\n%s\n' "$PTP_LINE" \
      >> /etc/chrony/chrony.conf
  fi
  systemctl enable chrony >/dev/null 2>&1 || true
  if systemctl restart chrony; then
    ok "已配置 chrony 从宿主机时钟同步时间（${PTP_DEV}）"
  else
    warn "chrony 启动失败，请执行 journalctl -u chrony -n 50 查看日志。"
  fi
fi

# ----------------------------- 2. 防火墙 --------------------------------------
# Docker 对外开放的端口会绕过 UFW。在 UFW 的 after.rules / after6.rules 中加入 DOCKER-USER 规则，
# 拦截从公网网卡访问 Dokploy 面板 3000 端口的流量。UFW 开机时先于 Docker 加载，Docker 启动时
# 会保留 DOCKER-USER 链中已有的规则，因此从 Docker 首次启动起即生效。
# SSH 隧道在服务器本机访问 3000，不经过 DOCKER-USER 链，不受影响。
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

# 拦截规则是否已加载，且 FORWARD 链已跳转到 DOCKER-USER（Docker 安装后才有此跳转）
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
  step "配置 UFW 防火墙"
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
  if [[ "$INSTALL_DOKPLOY" == true ]]; then
    EXT_IF="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}' || true)"
    if [[ -n "$EXT_IF" ]]; then
      add_docker_block "$EXT_IF"
      BLOCK_WRITTEN=true
    else
      warn "无法识别公网网卡，未能添加拦截 3000 端口的 Docker 规则。"
    fi
  fi

  if ! ufw --force enable; then
    [[ "$BLOCK_WRITTEN" == true ]] || die "UFW 启用失败。"
    warn "UFW 加载 Docker 规则失败，已移除该规则后重试。"
    remove_docker_block
    BLOCK_WRITTEN=false
    ufw --force enable
  fi
  ok "UFW 已启用"

  if [[ "$BLOCK_WRITTEN" == true ]]; then
    if docker_block_loaded; then
      DOCKER_BLOCK=true
      ok "已在 UFW 中拦截公网访问 3000 端口（网卡 ${EXT_IF}；SSH 隧道不受影响）"
    else
      warn "拦截 3000 端口的 Docker 规则未能加载。"
    fi
  fi
else
  # 未选择 UFW；若系统中 UFW 已处于启用状态，仅放行新的 SSH 端口
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep "Status: active" >/dev/null; then
    warn "检测到 UFW 已启用。脚本保留其现有配置，仅放行 SSH 端口 ${SSH_PORT}。"
    ufw allow "${SSH_PORT}/tcp" comment 'SSH' >/dev/null
  fi
fi

# ----------------------------- 3. SSH 加固 ------------------------------------
step "SSH 加固"
SSHD_DROPIN="/etc/ssh/sshd_config.d/00-deploy.conf"
SERVER_KEY="/root/${KEY_NAME}"
mkdir -p /etc/ssh/sshd_config.d
if ! grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
  # 旧版系统可能缺少 Include 指令，需在文件开头添加才能优先生效
  sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
fi

# 生成 sshd 配置。sshd 以首次出现的设置为准，00- 前缀确保本文件优先于其他配置文件
write_sshd_config() {
  # $1 = password：允许 root 密码登录（密码模式，以及密钥模式确认之前的过渡期）
  #      key     ：仅允许密钥登录
  local mode="$1"
  {
    echo "# 由 deploy.sh 生成于 $(date '+%F %T')"
    echo "Port ${SSH_PORT}"
    echo
    if [[ "$mode" == key ]]; then
      echo "# 仅允许密钥登录：root 不能再使用密码登录"
      echo "PermitRootLogin prohibit-password"
      echo "PasswordAuthentication no"
    else
      echo "# 允许 root 使用密码登录"
      echo "PermitRootLogin yes"
      echo "PasswordAuthentication yes"
    fi
    echo "PubkeyAuthentication yes"
    echo "KbdInteractiveAuthentication no"
    echo "PermitEmptyPasswords no"
    echo
    echo "# 限制暴力破解"
    if [[ "$mode" == password ]]; then
      # 密钥登录时不限制，避免本地有多把密钥时尚未轮到正确密钥就被断开
      echo "MaxAuthTries 3"
    fi
    echo "LoginGraceTime 30"
    echo "MaxStartups 10:30:60"
    echo
    echo "# 关闭不需要的功能（保留端口转发，SSH 隧道访问 Dokploy 面板需要）"
    echo "X11Forwarding no"
    echo "AllowAgentForwarding no"
    echo
    echo "# 空闲连接检测"
    echo "ClientAliveInterval 300"
    echo "ClientAliveCountMax 2"
  } > "$SSHD_DROPIN"
}

restart_ssh() {
  # $1 = 期望监听的端口。重启只结束 sshd 主进程，已建立的会话（包括当前窗口）不受影响
  if systemctl is-active --quiet ssh.socket 2>/dev/null; then
    # Ubuntu 22.10 及以上默认由 ssh.socket 监听端口：先停止 ssh.service，再重启 socket，
    # 下一个连接到来时 sshd 将以新配置启动
    systemctl daemon-reload
    systemctl stop ssh.service 2>/dev/null || true
    systemctl restart ssh.socket
  else
    systemctl restart ssh
  fi
  sleep 2
  if ! port_listening "$1" && systemctl is-active --quiet ssh.socket 2>/dev/null; then
    # socket 模式未监听新端口时，切换为 ssh.service 模式
    warn "SSH 服务未在新端口上启动，正在切换 SSH 启动方式（ssh.socket → ssh.service）后重试。"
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
  # 原文件末尾缺少换行时先补上，避免新公钥与最后一行连在一起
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

# 密钥登录：先安装公钥，密码登录暂时保留，等用户测试成功后再关闭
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
    ok "已生成新密钥（${KEY_FP}），公钥已加入 /root/.ssh/authorized_keys"
  else
    install_pubkey "$USER_PUBKEY"
    ok "公钥已加入 /root/.ssh/authorized_keys"
  fi
  KEY_READY=true
fi

SSHD_APPLIED=false
write_sshd_config password
if sshd -t && restart_ssh "$SSH_PORT"; then
  SSHD_APPLIED=true
  ok "SSH 配置已生效（端口：${SSH_PORT}）"
  SSHD_PORTS="$(sshd_ports)"
  if [[ -n "$SSHD_PORTS" && "$SSHD_PORTS" != "$SSH_PORT" ]]; then
    warn "sshd 配置中存在多个端口（${SSHD_PORTS}），SSH 会同时监听这些端口。"
    warn "请注释掉 /etc/ssh/sshd_config 及 /etc/ssh/sshd_config.d/ 中其他文件里的 Port 行，然后重新执行本脚本。"
  fi
else
  warn "SSH 新配置未生效，正在还原。"
  rm -f "$SSHD_DROPIN"
  restart_ssh "$ORIG_SSH_PORT" || true
  SSH_PORT="$ORIG_SSH_PORT"
  warn "已还原，SSH 保持原端口 ${SSH_PORT}。"
fi

# ----------------------------- 4. Fail2Ban ------------------------------------
step "配置 Fail2Ban"
write_f2b_config() {
  # 用法：write_f2b_config maxretry findtime bantime maxtime [临时白名单 IP]
  local maxretry="$1" findtime="$2" bantime="$3" maxtime="$4" extra_ignore="${5:-}"
  cat > /etc/fail2ban/jail.local <<EOF
# 由 deploy.sh 生成于 $(date '+%F %T')
[DEFAULT]
bantime  = ${bantime}
findtime = ${findtime}
maxretry = ${maxretry}

# 重复违规时封禁时长翻倍（1、2、4、8 倍……），最长不超过 maxtime
bantime.increment = true
bantime.maxtime   = ${maxtime}

# 使用 nftables 封禁，不依赖 UFW
banaction          = nftables-multiport
banaction_allports = nftables-allports

ignoreip = 127.0.0.1/8 ::1 ${F2B_WHITELIST} ${extra_ignore}

[sshd]
enabled = true
port    = ${SSH_PORT}
# 登录记录位于 systemd journal，需使用 systemd 后端
backend = systemd
mode    = aggressive
EOF
}

# 封禁记录保留 4 周（默认仅 1 天），使隔几天再来的 IP 也能继续累加封禁时长
cat > /etc/fail2ban/fail2ban.local <<'EOF'
# 由 deploy.sh 生成
[DEFINITION]
dbpurgeage = 4w
EOF

if [[ "$KEY_READY" == true ]]; then
  # 密码登录关闭前使用严格配置；并临时放行当前会话 IP，避免下载私钥或测试时误封自己
  write_f2b_config "${F2B_STRICT[@]}" "$CLIENT_IP"
else
  write_f2b_config "$F2B_MAXRETRY" "$F2B_FINDTIME" "$F2B_BANTIME" "$F2B_MAXTIME"
fi

systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban || true
sleep 2
if fail2ban-client status sshd >/dev/null 2>&1; then
  ok "Fail2Ban 已启动，正在监控 SSH"
else
  warn "Fail2Ban 状态异常，请执行 journalctl -u fail2ban -n 50 查看日志。"
fi

# OpenSSH 9.8 起由 sshd-session 进程记录登录日志，旧版 Fail2Ban 规则可能识别不到
F2B_FILTER_WARN=false
if [[ -e /usr/lib/openssh/sshd-session ]] \
   && ! grep -qs 'sshd-session' /etc/fail2ban/filter.d/sshd.conf /etc/fail2ban/filter.d/sshd.local; then
  F2B_FILTER_WARN=true
  warn "本系统的 OpenSSH 由 sshd-session 记录登录日志，当前 Fail2Ban 规则可能识别不到登录失败（见部署结束时的说明）。"
fi

# ----------------------------- 5. 自动安全更新 --------------------------------
step "开启自动安全更新"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
ok "自动安全更新已开启"

# ----------------------------- 6. Dokploy -------------------------------------
# 仅使用 UFW 时，3000 端口只能依靠上面的 Docker 规则拦截；规则未生效则不安装，避免面板暴露在公网
if [[ "$INSTALL_DOKPLOY" == true && "$USE_CLOUD_FW" != true && "$DOCKER_BLOCK" != true ]]; then
  warn "未能在 UFW 中拦截 3000 端口，且未使用云防火墙。为避免 Dokploy 面板暴露在公网，已跳过安装。"
  INSTALL_DOKPLOY=false
fi

if [[ "$INSTALL_DOKPLOY" == true ]]; then
  step "安装 Dokploy"
  BUSY=""
  for p in 80 443 3000; do
    if port_listening "$p"; then BUSY+="$p "; fi
  done
  if [[ -n "$BUSY" ]]; then
    warn "以下端口已被占用：${BUSY}。已跳过 Dokploy 安装。"
    warn "释放上述端口后，可手动执行：curl -fsSL https://dokploy.com/install.sh | sh"
    INSTALL_DOKPLOY=false
  elif curl -fsSL https://dokploy.com/install.sh | sh; then
    ok "Dokploy 安装完成"
    if [[ "$DOCKER_BLOCK" == true ]]; then
      # 确认 Docker 启动后拦截规则仍然有效；若未生效，重新加载 UFW 规则后再检查一次
      if ! docker_block_effective; then
        ufw reload >/dev/null 2>&1 || true
      fi
      if docker_block_effective; then
        ok "已确认 Docker 拦截规则生效：公网无法直接访问 3000 端口"
      else
        DOCKER_BLOCK_LOST=true
        warn "未检测到拦截 3000 端口的 Docker 规则，Dokploy 面板可能暴露在公网！（见部署结束时的说明）"
      fi
    fi
  else
    warn "Dokploy 安装失败，可稍后手动重试：curl -fsSL https://dokploy.com/install.sh | sh"
    INSTALL_DOKPLOY=false
  fi
fi

# 服务器公网 IPv4（用于显示登录命令）
SERVER_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}' || true)"
[[ -n "$SERVER_IP" ]] || SERVER_IP="$(hostname -I | awk '{print $1}')"

# ----------------------------- 7. 启用密钥登录 --------------------------------
# 显示私钥下载与密钥登录测试步骤
print_key_steps() {
  local win_dir='$env:USERPROFILE\.ssh'
  local win_key="${win_dir}\\${LOCAL_KEY_FILE}"
  local unix_key="~/.ssh/${LOCAL_KEY_FILE}"
  local remote="root@${SERVER_IP}:${SERVER_KEY}"
  local login="-p ${SSH_PORT} root@${SERVER_IP}"
  local test_opts="-o IdentitiesOnly=yes -o PreferredAuthentications=publickey"

  echo
  echo -e "${BOLD}  请在【本地电脑】打开一个新的终端窗口（当前窗口不要关闭），按您电脑的系统操作：${NC}"
  echo
  if [[ "$GEN_KEY" == true ]]; then
    echo "  私钥相当于登录服务器的钥匙，需要下载到您自己的电脑上妥善保存。"
    echo
    echo -e "${BOLD}  ■ Windows（在开始菜单中搜索并打开 PowerShell）${NC}"
    echo "    ① 下载私钥：依次执行以下两行。提示输入密码时，输入服务器的 root 密码；"
    echo "       首次连接提示 yes/no 时输入 yes"
    cmd "New-Item -ItemType Directory -Force \"${win_dir}\" | Out-Null"
    cmd "scp -P ${SSH_PORT} -o PreferredAuthentications=password ${remote} \"${win_key}\""
    echo "    ② 测试密钥登录：应直接登录成功，不再提示输入服务器密码"
    cmd "ssh -i \"${win_key}\" ${test_opts} ${login}"
    echo "    若 ② 提示 Permissions ... are too open，执行下面一行后重试 ②："
    cmd "icacls \"${win_key}\" /inheritance:r /grant:r \"\${env:USERNAME}:F\""
    echo
    echo -e "${BOLD}  ■ macOS / Linux（打开“终端”）${NC}"
    echo "    ① 下载私钥：提示输入密码时，输入服务器的 root 密码；首次连接提示 yes/no 时输入 yes"
    cmd "mkdir -p ~/.ssh && scp -P ${SSH_PORT} -o PreferredAuthentications=password ${remote} ${unix_key} && chmod 600 ${unix_key}"
    echo "    ② 测试密钥登录：应直接登录成功，不再提示输入服务器密码"
    cmd "ssh -i ${unix_key} ${test_opts} ${login}"
  else
    echo -e "${BOLD}  ■ Windows（PowerShell）${NC}"
    cmd "ssh -i \"${win_key}\" ${test_opts} ${login}"
    echo -e "${BOLD}  ■ macOS / Linux（终端）${NC}"
    cmd "ssh -i ${unix_key} ${test_opts} ${login}"
    echo
    echo "  - 应直接登录成功，不提示输入服务器密码"
    echo "  - 如私钥不是默认文件名，请将命令中的 ${LOCAL_KEY_FILE} 换成实际的私钥文件名"
    echo "  - 若提示 Enter passphrase，那是本地私钥的保护口令，不是服务器密码"
  fi
  echo
  echo "  登录成功后，在新窗口中输入 exit 退出，再回到本窗口继续。"
  echo
}

# 检查系统日志中是否有使用该密钥的成功登录记录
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
      warn "关闭密码登录后，服务器仍提供密码登录（可能有其他配置覆盖），正在还原。"
    else
      [[ $rc -eq 2 ]] && KEY_VERIFY_UNKNOWN=true
      ok "密钥登录已启用，SSH 密码登录已关闭"
      write_f2b_config "$F2B_MAXRETRY" "$F2B_FINDTIME" "$F2B_BANTIME" "$F2B_MAXTIME"
      systemctl restart fail2ban || warn "Fail2Ban 重启失败，请执行 journalctl -u fail2ban -n 50 查看日志。"
      if [[ "$GEN_KEY" == true ]]; then
        shred -u "$SERVER_KEY" 2>/dev/null || rm -f "$SERVER_KEY"
        rm -f "${SERVER_KEY}.pub"
        ok "已删除服务器上的私钥副本"
      fi
      return 0
    fi
  else
    warn "密钥登录配置未生效，正在还原为密码登录。"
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
    if ask_yn "是否已在新窗口中用密钥成功登录（未提示输入服务器密码）？" N; then
      if key_login_seen \
         || ask_yn "系统日志中未找到使用该密钥的登录记录。确定已登录成功，仍要关闭密码登录吗？" N; then
        if enable_key_login; then
          KEY_LOGIN_ON=true
        fi
        break
      fi
    fi
    ask_yn "是否重新测试？（选 n 将放弃密钥登录，保持密码登录）" Y || break
  done

  if [[ "$KEY_LOGIN_ON" != true ]]; then
    if [[ "$GEN_KEY" == true ]]; then
      remove_pubkey "$(cat "${SERVER_KEY}.pub")"
      shred -u "$SERVER_KEY" 2>/dev/null || rm -f "$SERVER_KEY"
      rm -f "${SERVER_KEY}.pub"
      warn "密钥登录未启用，已删除本次生成的密钥。排查问题后可重新执行本脚本。"
    else
      warn "密钥登录未启用，您的公钥仍保留在 /root/.ssh/authorized_keys 中。排查问题后可重新执行本脚本。"
    fi
    warn "SSH 保持 root 密码登录，Fail2Ban 使用严格配置。"
    write_f2b_config "${F2B_STRICT[@]}"
    systemctl restart fail2ban || true
  fi
fi

# ----------------------------- 8. 时间同步检查 --------------------------------
step "检查时间同步"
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
  warn "系统时间尚未同步（见部署结束时的说明）"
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

# 本地 SSH 配置（主机别名），配置后可用 ssh <别名> 登录
print_ssh_config() {
  local block
  block="$(printf 'Host %s\n    HostName %s\n    Port %s\n    User root\n    IdentityFile ~/.ssh/%s\n    IdentitiesOnly yes' \
    "$SSH_ALIAS" "$SERVER_IP" "$SSH_PORT" "$LOCAL_KEY_FILE")"
  echo -e "${BOLD}  本地 SSH 配置（在本地电脑上设置一次，之后用 ssh ${SSH_ALIAS} 即可登录）：${NC}"
  echo "    如之前已添加过 Host ${SSH_ALIAS}，请先删除旧的那一段，再执行下面的命令。"
  if [[ "$GEN_KEY" != true ]]; then
    echo "    如私钥不是默认文件名，请将 IdentityFile 一行改为实际的私钥文件名。"
  fi
  echo
  echo -e "${BOLD}  ■ Windows（PowerShell）：从 @\" 到 Add-Content 整段复制，粘贴后按 Enter${NC}"
  echo '@"'
  echo
  echo "$block"
  echo '"@ | Add-Content "$env:USERPROFILE\.ssh\config"'
  echo
  echo -e "${BOLD}  ■ macOS / Linux（终端）：从 cat 到 EOF 整段复制，粘贴后按 Enter${NC}"
  echo "cat >> ~/.ssh/config <<'EOF'"
  echo
  echo "$block"
  echo "EOF"
}

print_key_summary() {
  local win_key='$env:USERPROFILE\.ssh\'"${LOCAL_KEY_FILE}"
  echo -e "${BOLD}  私钥保管：${NC}"
  echo "    私钥位置：Windows 为 %USERPROFILE%\\.ssh\\${LOCAL_KEY_FILE}，macOS / Linux 为 ~/.ssh/${LOCAL_KEY_FILE}"
  if [[ "$GEN_KEY" == true ]]; then
    echo "    服务器上的私钥副本已删除，本地私钥是唯一一份，请另外备份（如加密 U 盘或密码管理器）。"
  fi
  echo "    私钥丢失时：通过服务商控制台的 VNC / 网页控制台用 root 密码登录，重新执行本脚本即可配置新密钥。"
  if [[ "$GEN_KEY" == true ]]; then
    echo "    建议为私钥设置保护口令（可选；设置后每次登录需输入该口令）："
    echo "      Windows（PowerShell）："
    cmd "  ssh-keygen -p -f \"${win_key}\""
    echo "      macOS / Linux："
    cmd "  ssh-keygen -p -f ~/.ssh/${LOCAL_KEY_FILE}"
  fi
  echo
  print_ssh_config
  echo
  echo "  以后登录：${SSH_CMD}"
}

# 检测是否需要重启（内核已更新但尚未加载）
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
  echo "  SSH 登录方式 : 仅密钥登录（SSH 密码登录已关闭）"
  echo "  root 密码    : 仍用于服务商控制台的 VNC / 网页控制台登录，请妥善保存"
else
  echo "  SSH 登录命令 : ${SSH_CMD}"
fi
echo "  查看封禁状态 : fail2ban-client status sshd"
echo "  解除封禁 IP  : fail2ban-client set sshd unbanip <IP>"
echo "  日志文件     : ${LOG_FILE}"

if [[ "$KEY_LOGIN_ON" == true ]]; then
  echo
  echo -e "${GREEN}${BOLD}--------------------------------------------------${NC}"
  print_key_summary
  echo -e "${GREEN}${BOLD}--------------------------------------------------${NC}"
  if [[ "$KEY_VERIFY_UNKNOWN" == true ]]; then
    echo
    echo -e "${YELLOW}  未能自动验证密码登录已关闭。可在本地执行下面的命令确认，应显示 Permission denied (publickey)：${NC}"
    cmd "ssh -o PubkeyAuthentication=no -p ${SSH_PORT} root@${SERVER_IP}"
  fi
fi

if [[ "$USE_CLOUD_FW" == true ]]; then
  echo
  echo -e "${GREEN}${BOLD}--------------------------------------------------${NC}"
  print_cloud_rules
  echo -e "${GREEN}${BOLD}--------------------------------------------------${NC}"
fi

if [[ "$INSTALL_DOKPLOY" == true ]]; then
  echo
  echo -e "${YELLOW}${BOLD}  Dokploy 后续步骤：${NC}"
  echo "   1. 在本地电脑的终端中执行以下命令（使用面板期间保持该窗口开启）："
  echo "        ${TUNNEL_CMD}"
  echo "      随后在浏览器中访问 http://localhost:3000 并创建管理员账号"
  echo "      （SSH 隧道会把服务器的 3000 端口转接到本地电脑，3000 端口无需对公网开放）"
  echo "   2. 在个人设置（Profile）中开启 2FA 双重验证（多一层保险）"
  echo
  echo "  面板访问说明："
  echo "   - 面板只通过 SSH 隧道访问。请勿为面板绑定域名，也不要在 Dokploy 中执行"
  echo "     Disable Port 3000，否则隧道将无法连接面板。3000 端口已被拦截，公网无法直接访问。"
  echo "   - 部署的应用仍可正常绑定域名并启用 HTTPS（由 Traefik 的 80/443 端口提供），与面板无关。"
  echo "   - 面板不对公网开放，GitHub 等 Webhook 自动部署无法使用，需在面板中手动点击部署。"
  if [[ "$USE_CLOUD_FW" == true ]]; then
    echo "   - 在 Dokploy 中创建数据库时，“External Port” 应保持为空。"
  else
    echo "   - Docker 对外开放的端口会绕过 UFW。在 Dokploy 中创建数据库时，“External Port” 应保持为空，"
    echo "     否则数据库将直接暴露于公网。"
  fi
  if [[ "$DOCKER_BLOCK_LOST" == true ]]; then
    echo
    echo -e "${RED}${BOLD}  警告：未检测到拦截 3000 端口的 Docker 规则，Dokploy 面板可能暴露在公网！${NC}"
    echo -e "${RED}  请立即通过上面的 SSH 隧道注册管理员账号，然后执行以下命令检查（应包含 ctorigdstport 3000）：${NC}"
    echo "        iptables -S DOCKER-USER"
    if [[ "$USE_CLOUD_FW" != true ]]; then
      echo -e "${RED}  若仍未生效，建议改用服务商的云防火墙拦截 3000 端口。${NC}"
    fi
  fi
fi

if [[ "$F2B_FILTER_WARN" == true ]]; then
  echo
  echo -e "${YELLOW}${BOLD}  Fail2Ban 提示：${NC}"
  echo "   本系统的 OpenSSH 由 sshd-session 记录登录日志，当前 Fail2Ban 规则可能识别不到登录失败。"
  echo "   验证方法：运行一段时间后执行 fail2ban-client status sshd，若 Total failed 始终为 0，"
  echo "   而 journalctl -u ssh 中有大量失败记录，说明规则未生效，需升级 Fail2Ban 或调整其 sshd 过滤规则。"
fi

echo
if [[ -n "$PTP_DEV" && "$TIME_SYNCED" == true ]]; then
  echo "  时间同步：已从 KVM 宿主机时钟同步（chrony，${PTP_DEV}），无需开放 NTP 端口。"
elif [[ -n "$PTP_DEV" ]]; then
  echo -e "${YELLOW}  时间同步：已配置从 KVM 宿主机时钟同步，但尚未完成。请稍后执行 chronyc sources 检查，${NC}"
  echo -e "${YELLOW}  PHC 一行前出现 * 即表示同步正常。${NC}"
elif [[ "$USE_CLOUD_FW" == true && "$TIME_SYNCED" == true ]]; then
  echo "  时间同步：正常（网络校时）。若云防火墙尚未启用或刚启用，请稍后再执行 timedatectl 确认一次。"
elif [[ "$USE_CLOUD_FW" == true ]]; then
  echo -e "${YELLOW}${BOLD}  时间同步：${NC}"
  echo "   系统时间尚未同步，且本机不支持从宿主机时钟同步（KVM PTP 不可用）。"
  echo "   部分云防火墙会拦截 NTP 回包，导致系统时间逐渐偏差，影响 2FA 验证码和 HTTPS 证书。"
  echo "   请稍后执行 timedatectl 检查：System clock synchronized 应为 yes。若一直为 no，"
  echo "   可在云防火墙中添加一条入站 UDP 规则：源端口 123，目标端口 32768-60999"
  echo "   （仅放行 NTP 回包到系统临时端口；需控制台支持按源端口和端口范围设置）。"
elif [[ "$TIME_SYNCED" == true ]]; then
  echo "  时间同步：正常。"
else
  echo -e "${YELLOW}  时间同步：系统时间尚未同步，请执行 timedatectl 检查。${NC}"
fi

if [[ "$SSH_PORT" != "$ORIG_SSH_PORT" ]]; then
  echo
  echo -e "${RED}${BOLD}  SSH 端口已由 ${ORIG_SSH_PORT} 修改为 ${SSH_PORT}。${NC}"
  if [[ "$KEY_LOGIN_ON" == true ]]; then
    echo "   新端口已在上面的密钥登录测试中验证可用。"
  else
    echo "   请先在新窗口中执行 ${SSH_CMD} 测试登录，确认成功后再关闭当前窗口。"
  fi
  echo "   确认后请删除防火墙中原端口 ${ORIG_SSH_PORT} 的临时规则。"
  if [[ "$USE_UFW" == true ]]; then
    echo "   UFW 删除命令：ufw delete allow ${ORIG_SSH_PORT}/tcp"
  fi
  echo "   如无法登录，可通过服务商控制台的 VNC / 网页控制台进行恢复。"
fi

if [[ "$NEED_REBOOT" == true ]]; then
  echo
  echo -e "${YELLOW}${BOLD}  系统内核已更新，建议在完成上述步骤后执行 reboot 重启。${NC}"
  echo "   Dokploy 及其部署的应用会在重启后自动恢复运行。"
fi
echo -e "${GREEN}${BOLD}==================================================${NC}"
