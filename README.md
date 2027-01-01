# Dokploy 一键部署

Dokploy 部署脚本：拦截公网访问 Dokploy 面板（3000 端口），放行网站端口，安装 Dokploy。面板经 SSH 隧道访问。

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

- 支持系统：Debian 12 / 13，Ubuntu 22.04 / 24.04 / 26.04，AlmaLinux 9 / 10，其他系统无法运行
- 硬件：至少 2 GB 内存、30 GB 硬盘（Dokploy 官方要求）
- 80、443、3000 端口未被其他程序占用；SSH 不能使用 80、443、3000、2377、7946、4789
- 不支持 `curl ... | bash` 方式执行（交互输入需要终端）
- 确认配置摘要之前不会修改系统

## 防火墙

### 面板端口 3000

Docker 发布的端口会绕过 UFW 与 firewalld。脚本使用独立的 nftables 表 `dokploy_guard`，在 Docker 转发端口之前丢弃来自公网网卡的 TCP 3000 连接。规则由 `dokploy-guard` 服务在 Docker 启动前加载，重启后仍然有效；加载失败时不安装 Dokploy。

更换公网网卡后，重新运行脚本以更新规则。

### 本机防火墙

脚本只追加规则，不重置、不删除现有规则：

| 情况 | 脚本的处理 |
|------|------------|
| UFW 已启用 | 放行 TCP 80、443，UDP 443 |
| firewalld 已启用 | 放行 TCP 80、443，UDP 443 |
| 均未启用 | 不修改 |

### 服务商云防火墙 / 安全组

脚本无法修改云防火墙。如已启用，请在服务商控制台放行以下入站规则：

| 协议 | 端口 | 要求 | 用途 |
|------|------|------|------|
| TCP | SSH 端口 | 必须 | SSH |
| TCP | 80 | 必须 | HTTP |
| TCP | 443 | 必须 | HTTPS |
| UDP | 443 | 可选 | HTTP/3 |

不要放行 TCP 3000：首个访问 Dokploy 面板的用户将成为管理员。

## 部署后

在本地电脑建立 SSH 隧道（使用面板期间保持该窗口开启），部署结束时会显示完整命令：

```bash
ssh -p <SSH端口> -L 3000:localhost:3000 root@<服务器IP>
```

浏览器访问 http://localhost:3000 ，创建管理员账号并开启 2FA。

使用限制：

- 不要为面板绑定域名，否则面板会经 443 端口对公网开放
- 不要在面板中执行 Disable Port 3000，否则 SSH 隧道无法访问面板
- 应用可正常绑定域名并启用 HTTPS
- Webhook 自动部署不可用，需在面板中手动部署
- 创建数据库时 External Port 须留空：Docker 发布的端口不受 UFW / firewalld 限制

## 常用命令

| 命令 | 说明 |
|------|------|
| `bash deploy.sh` | 重新运行：Dokploy 已安装时跳过安装，只更新拦截规则与防火墙 |
| `nft list table inet dokploy_guard` | 查看 3000 端口拦截规则 |
| `systemctl status dokploy-guard` | 查看拦截规则服务 |
| `systemctl disable --now dokploy-guard` | 停用拦截（面板将对公网开放） |
| `ufw status` / `firewall-cmd --list-all` | 查看本机防火墙规则 |

## 文件位置

| 用途 | 路径 |
|------|------|
| 拦截规则 | `/etc/dokploy-guard.nft` |
| 拦截规则服务 | `/etc/systemd/system/dokploy-guard.service` |
| 部署日志 | `/var/log/dokploy-deploy.log` |
