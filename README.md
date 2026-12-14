# Dokploy 一键部署

Dokploy 部署脚本：检测系统与防火墙，保护 Dokploy 面板（3000 端口），安装 Dokploy。

不做系统更新、SSH、Fail2ban 等系统加固，请在运行前完成。

## 一键部署

以 root 登录服务器后执行：

```bash
wget -O deploy.sh https://raw.githubusercontent.com/Xrotor-dev/dokploy-deploy/main/deploy.sh && bash deploy.sh
```

没有 wget 时：

```bash
curl -fsSL -o deploy.sh https://raw.githubusercontent.com/Xrotor-dev/dokploy-deploy/main/deploy.sh && bash deploy.sh
```

- 系统要求：Debian / Ubuntu，推荐 **Ubuntu 24.04 LTS**；至少 2GB 内存、30GB 硬盘（Dokploy 官方要求）
- 不支持 `curl ... | bash` 方式执行（交互输入需要终端）
- 确认配置摘要之前不会修改系统

## 防火墙

脚本按服务器当前状态处理，不重置、不删除现有规则：

| 情况 | 脚本的处理 |
|------|------------|
| UFW 已启用 | 放行 80/tcp、443/tcp；加入拦截公网访问 3000 端口的规则（Docker 发布的端口会绕过 UFW） |
| UFW 未启用 | 显示云防火墙规则，确认云防火墙已生效后才安装 |

使用云防火墙（服务商控制台中的防火墙 / 安全组）时，添加以下入站规则并应用到服务器：

| 协议 | 端口 | 用途 |
|------|------|------|
| TCP | SSH 端口 | SSH 登录 |
| TCP | 80 | HTTP |
| TCP | 443 | HTTPS |
| UDP | 443 | HTTP/3（可选） |

- 不要开放 TCP 3000：Dokploy 安装后，首个访问 3000 端口的用户即成为管理员

## 部署后

在本地电脑建立 SSH 隧道（使用面板期间保持该窗口开启），部署结束时会显示完整命令：

```bash
ssh -p <SSH端口> -L 3000:localhost:3000 root@<服务器IP>
```

浏览器访问 http://localhost:3000 ，创建管理员账号并开启 2FA。

> 面板不要绑定域名（会经 443 对公网开放）；不要执行 Disable Port 3000（SSH 隧道将无法访问面板）。应用可正常绑定域名并启用 HTTPS。

## 常用命令

| 命令 | 说明 |
|------|------|
| `bash deploy.sh` | 重新运行：已安装的 Dokploy 跳过安装，只补齐防火墙规则 |
| `ufw status` | 查看 UFW 规则 |
| `iptables -S DOCKER-USER` | 查看 3000 端口拦截规则（输出应包含 `ctorigdstport 3000`） |
| `/var/log/dokploy-deploy.log` | 部署日志 |
