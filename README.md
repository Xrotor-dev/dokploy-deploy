# Dokploy 一键部署

VPS 初始化与 Dokploy 部署脚本：系统更新、防火墙、SSH 密钥登录、Fail2Ban、自动安全更新、Dokploy。

## 一键部署

以 root 登录服务器，复制下面一行，粘贴到终端执行：

```bash
wget -O deploy.sh https://raw.githubusercontent.com/Xrotor-dev/dokploy-deploy/main/deploy.sh && bash deploy.sh
```

系统没有 wget 时，改用 curl：

```bash
curl -fsSL -o deploy.sh https://raw.githubusercontent.com/Xrotor-dev/dokploy-deploy/main/deploy.sh && bash deploy.sh
```

按 Enter 使用默认值。

- 系统要求：Debian / Ubuntu，推荐 **Ubuntu 24.04 LTS**；至少 2GB 内存、30GB 硬盘（Dokploy 官方要求）
- 不支持 `curl ... | bash` 方式执行（交互输入需要终端）

## 部署前：配置云防火墙

使用云防火墙（服务商控制台中的防火墙 / 安全组）时，执行脚本前添加以下入站规则并应用到服务器：

| 方向 | 协议 | 端口 | 用途 |
|------|------|------|------|
| 入站 | TCP | SSH 端口（默认 22） | SSH 登录 |
| 入站 | TCP | 80 | HTTP |
| 入站 | TCP | 443 | HTTPS |
| 入站 | UDP | 443 | HTTP/3（可选） |

- 来源 `0.0.0.0/0` 与 `::/0`，动作 Allow；其余入站拒绝，出站全部放行
- 修改 SSH 端口时，新旧端口均需放行，新端口验证后删除旧端口规则
- 无需开放 TCP 3000、UDP 123（NTP）
- 服务商不提供云防火墙时跳过本节，在脚本中选择 UFW（脚本会拦截公网访问 3000 端口）

## 部署后

部署过程中提供私钥下载命令，结束时提供本地 SSH 配置命令。完成后使用本地名称登录（默认为服务器 IP，点号替换为下划线，如 `203_0_113_10`）：

```bash
# 登录服务器
ssh 203_0_113_10

# 打开 Dokploy 面板（使用期间保持该窗口开启）
ssh -L 3000:localhost:3000 203_0_113_10
```

浏览器访问 http://localhost:3000 ，创建管理员账号并开启 2FA。

> 不要为面板绑定域名，不要执行 Disable Port 3000，否则 SSH 隧道无法访问面板。应用可正常绑定域名并启用 HTTPS。

## 常用命令

| 命令 | 说明 |
|------|------|
| `bash deploy.sh` | 重新执行脚本（私钥丢失时，通过服务商控制台 VNC 以 root 密码登录后执行） |
| `fail2ban-client status sshd` | 查看封禁状态 |
| `fail2ban-client set sshd unbanip <IP>` | 解除封禁 |
