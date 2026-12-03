# Dokploy 一键部署

VPS 初始化 + Dokploy 一键部署脚本：系统更新、防火墙、SSH 密钥登录、Fail2Ban、自动安全更新，并安装 Dokploy（面板只通过 SSH 隧道访问，不对公网开放）。

## 一键部署

以 root 登录服务器，复制下面一行，粘贴到终端执行：

```bash
wget -O deploy.sh https://raw.githubusercontent.com/Xrotor-dev/dokploy-deploy/main/deploy.sh && bash deploy.sh
```

系统没有 wget 时，改用 curl：

```bash
curl -fsSL -o deploy.sh https://raw.githubusercontent.com/Xrotor-dev/dokploy-deploy/main/deploy.sh && bash deploy.sh
```

按提示操作即可，直接按 Enter 使用默认值。

- 系统要求：Debian / Ubuntu，推荐 **Ubuntu 24.04 LTS**；至少 2GB 内存、30GB 硬盘（Dokploy 官方要求）
- 请勿使用 `curl ... | bash` 方式运行，交互输入会失效

## 部署前：配置云防火墙

服务商提供云防火墙（控制台中的「防火墙」或「安全组」）时，安装 Dokploy 前需先添加以下入站规则，并应用到服务器：

| 方向 | 协议 | 端口 | 用途 |
|------|------|------|------|
| 入站 | TCP | SSH 端口（默认 22） | SSH 登录 |
| 入站 | TCP | 80 | HTTP |
| 入站 | TCP | 443 | HTTPS |
| 入站 | UDP | 443 | HTTP/3（可选） |

- 来源地址填任意（`0.0.0.0/0` 和 `::/0`），动作为允许；其他入站流量默认拒绝，出站流量全部放行
- 如要修改 SSH 端口，新旧端口都要先放行，确认新端口可登录后再删除旧端口规则
- 无需开放 3000（Dokploy 面板）和 UDP 123（NTP）
- 服务商不提供云防火墙时，跳过本节，在脚本中选择「仅使用 UFW」即可（脚本会额外拦截公网访问 3000 端口）

## 部署后

脚本最后会显示私钥下载方法和本地 SSH 配置，按提示完成即可。之后：

```bash
# 登录服务器
ssh vps

# 打开 Dokploy 面板（使用期间保持该窗口开启）
ssh -L 3000:localhost:3000 vps
```

然后在浏览器访问 http://localhost:3000 ，注册管理员账号并开启 2FA。

> 面板只通过 SSH 隧道访问：不要为面板绑定域名，也不要在 Dokploy 中执行 Disable Port 3000，否则隧道将无法连接面板。部署的应用仍可正常绑定域名和 HTTPS。

## 常用命令

| 命令 | 说明 |
|------|------|
| `bash deploy.sh` | 重新运行脚本（私钥丢失时：通过服务商控制台的 VNC 用 root 密码登录后重新运行） |
| `fail2ban-client status sshd` | 查看封禁状态 |
| `fail2ban-client set sshd unbanip <IP>` | 解除封禁 |
