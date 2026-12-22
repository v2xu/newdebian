# newdebian

这是一个用于 Debian 服务器初始化的仓库，包含这些脚本：

- `debian-init.sh`：新机器初始化
- `debian-upgrade.sh`：把 Debian 12 升级到 13
- `install-xray-node.sh`：安装节点

初始化脚本会处理这些基础项：

- 从 Debian 官方源查询最新正式版，并跟本机比较；版本旧时先提醒，由你决定是否继续
- 设置主机名并同步 `/etc/hosts`
- 创建你指定的管理用户
- 禁止 `root` 通过 SSH 登录
- 启用 SSH 密码登录
- 安装常用软件
- 配置彩色终端、alias、shell 历史记录
- 写入常用 `vim` 配置
- 配置 `ufw`
- 配置 `fail2ban`
- 降低 `ufw` 日志级别，减少控制台刷屏
- 设置香港时区
- 创建 `swap`
- 写入温和型 `sysctl`
- 开启 `BBR`（系统不支持时自动跳过）
- 启用自动安全更新
- 配置时间同步（没有对时程序时自动安装 `systemd-timesyncd`）
- 限制 `journald` 日志占用
- 提升文件句柄上限
- 输出执行后的自检信息

## 服务器使用方法

### 1. 登录服务器

先用 `root` 登录到 Debian 服务器。

### 2. 下载脚本

推荐直接执行下面这组命令：

```bash
cd /root
apt-get update
apt-get install -y ca-certificates wget
wget https://raw.githubusercontent.com/v2xu/newdebian/main/debian-init.sh
```

这样更适合新机器首装，不依赖预先安装 `git`。

### 3. 执行初始化脚本

```bash
chmod +x debian-init.sh
bash debian-init.sh
```

如果你想一次性带上主机名和管理员用户名，也可以这样执行：

```bash
bash debian-init.sh hk-node-01 adminuser
```

脚本运行过程中会：

- 一开始就先要求输入主机名，或使用你传入的主机名参数
- 一开始就先要求输入管理员用户名，或使用你传入的管理员用户名参数
- 自动同步 `/etc/hostname` 和 `/etc/hosts`
- 创建你指定的管理员用户
- 提示设置该管理员用户的登录密码
- 然后才开始安装软件和配置系统安全项
- 输出自检结果
- 最后一行用颜色标明结果：绿色表示全部完成；红色表示没有全部完成，并列出失败的步骤

如果没有全部完成，之后每次登录服务器也会看到红色提醒。处理好报错后重新运行脚本，全部成功后提醒会自动消失。

### 4. 执行完成后验证

建议你不要直接关闭当前 `root` 会话，先新开一个终端窗口测试：

```bash
ssh 你设置的管理员用户名@你的服务器IP
```

登录后再确认：

```bash
sudo -i
ufw status verbose
fail2ban-client status sshd
swapon --show
timedatectl
ss -tulpn
```

确认无误后，再放弃继续使用 `root` 远程登录。

## 跨代升级

新机器或没有重要数据的机器，直接在商家后台重装成最新版更省事。只有不方便重装的机器才用这个脚本。

目前只支持 Debian 12 升 13。官方不支持跳级，更旧的系统建议重装。

> 这个脚本目前只在一台真实服务器上完整跑通过（2026-12-22，Debian 12 升到 13.8）。每台机器情况不同，升级前仍要做好快照；有条件的话，先用可以随时重装的测试机试一次。

### 1. 先检查，不做改动

```bash
wget -O debian-upgrade.sh https://raw.githubusercontent.com/v2xu/newdebian/main/debian-upgrade.sh
bash debian-upgrade.sh --check
```

### 2. 准备退路

- 在商家后台做好快照或完整备份
- 试一次商家后台的控制台（VNC），确认能登录

### 3. 开始升级

在 `tmux` 里运行，断线后升级也不会中断：

```bash
tmux new -s upgrade
bash debian-upgrade.sh
```

断线后重新登录，运行 `tmux attach -t upgrade` 就能接回来。

脚本会先列出要删除的软件和需要的空间，你确认后才开始升级。中途出错时先不要重启，处理好报错后重新运行脚本，会接着做。

第三方软件源会停用，升级后要自己加回来。原文件和系统配置备份在 `/root/debian-upgrade-backup-时间` 里。

### 4. 重启和验收

脚本提示可以重启后，运行 `reboot`。重新登录后再运行一次 `bash debian-upgrade.sh`，检查服务、防火墙和 Docker 容器是否正常。最后还要自己实际用一下网站或节点。

## 安装节点

用 `root` 登录服务器，依次执行：

```bash
wget -O install-xray-node.sh https://raw.githubusercontent.com/v2xu/newdebian/main/install-xray-node.sh
bash install-xray-node.sh
```

按提示输入即可，需要有下载账号。

## 注意事项

- 当前脚本默认只允许你创建的管理员用户通过 SSH 登录
- 如果以后还要增加别的运维用户，需要同步修改 SSH 的 `AllowUsers`
- `debian-init.sh` 是通用初始化脚本，不包含节点部署；安装节点请用 `install-xray-node.sh`
