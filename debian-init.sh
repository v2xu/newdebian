#!/usr/bin/env bash

set -euo pipefail

SSH_DROPIN_DIR="/etc/ssh/sshd_config.d"
SSH_DROPIN_FILE="${SSH_DROPIN_DIR}/99-user-login-policy.conf"
SSH_MAIN_CONFIG="/etc/ssh/sshd_config"
PROFILE_SCRIPT="/etc/profile.d/99-custom-shell.sh"
VIM_LOCAL_CONFIG="/etc/vim/vimrc.local"
FAIL2BAN_LOCAL="/etc/fail2ban/jail.local"
SYSCTL_FILE="/etc/sysctl.d/99-custom.conf"
BBR_SYSCTL_FILE="/etc/sysctl.d/99-bbr.conf"
BBR_MODULE_FILE="/etc/modules-load.d/bbr.conf"
JOURNALD_DROPIN_DIR="/etc/systemd/journald.conf.d"
JOURNALD_DROPIN_FILE="${JOURNALD_DROPIN_DIR}/99-custom.conf"
LIMITS_FILE="/etc/security/limits.d/99-custom.conf"
SYSTEMD_SYSTEM_CONF_DIR="/etc/systemd/system.conf.d"
SYSTEMD_SYSTEM_CONF_FILE="${SYSTEMD_SYSTEM_CONF_DIR}/99-limits.conf"
SYSTEMD_USER_CONF_DIR="/etc/systemd/user.conf.d"
SYSTEMD_USER_CONF_FILE="${SYSTEMD_USER_CONF_DIR}/99-limits.conf"
AUTO_UPGRADES_FILE="/etc/apt/apt.conf.d/20auto-upgrades"
TIMEZONE="Asia/Hong_Kong"
SWAP_FILE="/swapfile"
UFW_PORTS=(22 80 443 8443)
INCOMPLETE_NOTICE="/etc/profile.d/98-init-incomplete.sh"
CURRENT_STEP="启动脚本"
FAILED_STEPS=()
NOTICE_READY=0
RESULT_REPORTED=0
DEBIAN_RELEASE_URL="https://deb.debian.org/debian/dists/stable/Release"
VERSION_NOTE=""
HOSTNAME_VALUE="${1:-}"
NEW_USER="${2:-}"
COMMON_PACKAGES=(
  sudo
  vim
  curl
  wget
  git
  rsync
  unzip
  zip
  tar
  jq
  lsof
  htop
  tree
  tmux
  screen
  less
  bash-completion
  ca-certificates
  dnsutils
  net-tools
  ufw
  fail2ban
  tzdata
  unattended-upgrades
  logrotate
)

# 写一份登录提醒：没全部完成时，每次登录服务器都会看到；全部完成后自动删除。
write_incomplete_notice() {
  cat > "${INCOMPLETE_NOTICE}" <<EOF
case "\$-" in
  *i*)
    printf '\033[1;37;41m%s\033[0m\n' " 警告：这台服务器的初始化没有全部完成 "
    printf '\033[1;31m%s\033[0m\n' "$1" "请重新运行 debian-init.sh，全部成功后这条提醒会自动消失。"
    ;;
esac
EOF
  chmod 644 "${INCOMPLETE_NOTICE}"
}

report_failure() {
  local detail="$1"
  local ufw_state

  RESULT_REPORTED=1
  ufw_state="$(LC_ALL=C ufw status 2>/dev/null || true)"

  printf '\n\033[1;37;41m%s\033[0m\n' " 初始化失败：没有全部完成，先不要安装节点 "
  printf '\033[1;31m%s\033[0m\n' "${detail}"
  if [[ "${ufw_state}" != *"Status: active"* ]]; then
    printf '\033[1;31m%s\033[0m\n' "注意：防火墙目前没有开启。"
  fi
  echo "请往上翻，找到具体报错，处理后重新运行本脚本。"

  if (( NOTICE_READY )); then
    if write_incomplete_notice "${detail}"; then
      echo "处理好之前，每次登录这台服务器都会显示提醒。"
    fi
  fi
}

# 脚本不管因为什么提前退出，都要说清楚停在哪一步。
on_exit() {
  local code=$?

  trap - EXIT
  set +e
  if (( ! RESULT_REPORTED )); then
    (( code != 0 )) || code=1
    report_failure "停在这一步：${CURRENT_STEP}。它后面的步骤都没有执行。"
  fi
  exit "${code}"
}

# 必须成功的步骤：失败就停止，由 on_exit 报错。
run_required() {
  CURRENT_STEP="$1"
  shift
  "$@"
}

# 互不依赖的步骤：失败就记下来，继续做后面的，避免一步出错连防火墙都没配。
# 放在子 shell 里单独执行，并且不能写成 if 或 ||，否则 set -e 在函数里会失效。
run_step() {
  local code

  CURRENT_STEP="$1"
  shift
  set +e
  (
    set -e
    "$@"
  )
  code=$?
  set -e

  if (( code == 130 )); then
    exit 130
  fi
  if (( code != 0 )); then
    FAILED_STEPS+=("${CURRENT_STEP}")
    printf '\033[1;31m%s\033[0m\n' "失败：${CURRENT_STEP}（错误码 ${code}），先继续后面的步骤。"
  fi
}

# 不只看命令有没有报错，也看关键项目是不是真的生效了。
verify_swap() { [[ -n "$(swapon --noheadings --show=NAME)" ]]; }
verify_color_prompt() { [[ -s "${PROFILE_SCRIPT}" ]]; }
verify_ufw() { [[ "$(LC_ALL=C ufw status)" == *"Status: active"* ]]; }
verify_fail2ban() {
  sleep 2
  systemctl is-active --quiet fail2ban
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "请用 root 运行此脚本。"
    exit 1
  fi
}

ensure_debian_like() {
  if [[ ! -r /etc/os-release ]]; then
    echo "无法识别系统版本，缺少 /etc/os-release。"
    exit 1
  fi

  # 这份脚本先按 Debian / Ubuntu 系来写，避免在别的发行版上误操作 ssh 配置。
  if ! grep -Eq '^(ID|ID_LIKE)=.*(debian|ubuntu)' /etc/os-release; then
    echo "当前系统不是 Debian / Ubuntu 系，已停止。"
    exit 1
  fi
}

download_text() {
  if command -v curl >/dev/null 2>&1; then
    curl --fail --silent --show-error --location --max-time 20 "$1"
  elif command -v wget >/dev/null 2>&1; then
    wget --quiet --tries=2 --timeout=20 -O - "$1"
  else
    echo "系统里没有 curl 或 wget。" >&2
    return 1
  fi
}

# 从 Debian 官方源查当前正式版，再跟本机比较；这里只检查，不做跨代升级。
check_debian_version() {
  local os_id local_version release_info latest_version latest_codename answer

  os_id="$(. /etc/os-release && printf '%s' "${ID:-}")"
  if [[ "${os_id}" != "debian" ]]; then
    VERSION_NOTE="当前系统不是 Debian（${os_id:-未知}），没有检查 Debian 版本。"
    echo "${VERSION_NOTE}"
    return
  fi

  local_version="$(. /etc/os-release && printf '%s' "${VERSION_ID:-}")"
  release_info="$(download_text "${DEBIAN_RELEASE_URL}" || true)"
  latest_version="$(sed -n 's/^Version:[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<< "${release_info}")"
  latest_codename="$(sed -n 's/^Codename:[[:space:]]*\([a-z][a-z]*\).*/\1/p' <<< "${release_info}")"

  if [[ ! "${latest_version}" =~ ^[0-9]+$ || -z "${latest_codename}" ]]; then
    VERSION_NOTE="没能从 Debian 官方源查到最新版本，不能判断本机（Debian ${local_version:-版本未知}）是不是最新。"
    printf '\033[1;33m%s\033[0m\n' "${VERSION_NOTE}"
    return
  fi

  if [[ ! "${local_version}" =~ ^[0-9]+$ ]] || (( local_version > latest_version )); then
    VERSION_NOTE="本机可能是 Debian 测试版（${local_version:-没有版本号}），当前最新正式版是 Debian ${latest_version}（${latest_codename}）。"
  elif (( local_version == latest_version )); then
    VERSION_NOTE="本机是 Debian ${local_version}，已是最新正式版，不需要跨代升级。"
    echo "${VERSION_NOTE}"
    return
  else
    VERSION_NOTE="本机是 Debian ${local_version}，当前最新正式版是 Debian ${latest_version}（${latest_codename}）。"
  fi

  printf '\033[1;33m%s\033[0m\n' "${VERSION_NOTE}"
  echo "新机器建议先在商家后台重装成 Debian ${latest_version}，再运行本脚本。"
  echo "有数据、不方便重装的机器，请看 README 里的「跨代升级」。"
  read -r -p "仍然要在当前系统上继续初始化吗？输入 y 继续，直接回车停止: " answer || answer=""
  if [[ "${answer}" != "y" && "${answer}" != "Y" ]]; then
    RESULT_REPORTED=1
    echo "已停止，这次没有做任何改动。"
    exit 1
  fi
}

ensure_common_packages() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y "${COMMON_PACKAGES[@]}"
}

prompt_hostname_if_needed() {
  if [[ -n "${HOSTNAME_VALUE}" ]]; then
    return
  fi

  read -r -p "请输入这台机器要设置的主机名: " HOSTNAME_VALUE

  if [[ -z "${HOSTNAME_VALUE}" ]]; then
    echo "主机名不能为空，已停止。"
    exit 1
  fi
}

prompt_admin_user_if_needed() {
  if [[ -n "${NEW_USER}" ]]; then
    return
  fi

  read -r -p "请输入要创建的管理员用户名: " NEW_USER

  if [[ -z "${NEW_USER}" ]]; then
    echo "管理员用户名不能为空，已停止。"
    exit 1
  fi
}

configure_hostname() {
  local current_hostname

  if [[ ! "${HOSTNAME_VALUE}" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*[a-zA-Z0-9]$ ]] && [[ ! "${HOSTNAME_VALUE}" =~ ^[a-zA-Z0-9]$ ]]; then
    echo "主机名格式不合法，只允许字母、数字、点和中划线，且不能以点或中划线开头/结尾。"
    exit 1
  fi

  current_hostname="$(hostname)"

  if command -v hostnamectl >/dev/null 2>&1; then
    hostnamectl set-hostname "${HOSTNAME_VALUE}"
  else
    printf '%s\n' "${HOSTNAME_VALUE}" > /etc/hostname
    hostname "${HOSTNAME_VALUE}"
  fi

  if grep -qE '^127\.0\.1\.1[[:space:]]+' /etc/hosts; then
    sed -i "s/^127\\.0\\.1\\.1[[:space:]].*/127.0.1.1 ${HOSTNAME_VALUE}/" /etc/hosts
  else
    printf '127.0.1.1 %s\n' "${HOSTNAME_VALUE}" >> /etc/hosts
  fi

  echo "已设置主机名: ${current_hostname} -> ${HOSTNAME_VALUE}。"
}

validate_admin_user() {
  if [[ ! "${NEW_USER}" =~ ^[a-z_][a-z0-9_-]*$ ]]; then
    echo "管理员用户名格式不合法，建议使用小写字母开头，只包含小写字母、数字、下划线和中划线。"
    exit 1
  fi
}

configure_timezone() {
  if [[ ! -e "/usr/share/zoneinfo/${TIMEZONE}" ]]; then
    echo "时区 ${TIMEZONE} 不存在，已停止。"
    exit 1
  fi

  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone "${TIMEZONE}" || true
  fi

  ln -snf "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
  printf '%s\n' "${TIMEZONE}" > /etc/timezone
  echo "已设置时区为 ${TIMEZONE}。"
}

ensure_user_exists() {
  if id "${NEW_USER}" >/dev/null 2>&1; then
    echo "用户 ${NEW_USER} 已存在，跳过创建。"
  else
    adduser --gecos "" "${NEW_USER}"
  fi
}

ensure_user_in_sudo_group() {
  usermod -aG sudo "${NEW_USER}"
}

set_sshd_option() {
  local key="$1"
  local value="$2"

  if grep -Eq "^\s*#?\s*${key}\s+" "${SSH_MAIN_CONFIG}"; then
    sed -i "s/^\s*#\?\s*${key}\s\+.*/${key} ${value}/" "${SSH_MAIN_CONFIG}"
  else
    printf '\n%s %s\n' "${key}" "${value}" >> "${SSH_MAIN_CONFIG}"
  fi
}

configure_ssh_login_policy() {
  if [[ -d "${SSH_DROPIN_DIR}" ]]; then
    cat > "${SSH_DROPIN_FILE}" <<EOF
AllowUsers ${NEW_USER}
PermitEmptyPasswords no
PermitRootLogin no
PasswordAuthentication yes
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
    echo "已写入 ${SSH_DROPIN_FILE}。"
    return
  fi

  cp "${SSH_MAIN_CONFIG}" "${SSH_MAIN_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
  set_sshd_option "AllowUsers" "${NEW_USER}"
  set_sshd_option "PermitEmptyPasswords" "no"
  set_sshd_option "PermitRootLogin" "no"
  set_sshd_option "PasswordAuthentication" "yes"
  set_sshd_option "MaxAuthTries" "3"
  set_sshd_option "LoginGraceTime" "30"
  set_sshd_option "X11Forwarding" "no"
  set_sshd_option "ClientAliveInterval" "300"
  set_sshd_option "ClientAliveCountMax" "2"

  echo "已更新 ${SSH_MAIN_CONFIG}。"
}

configure_color_prompt() {
  cat > "${PROFILE_SCRIPT}" <<'EOF'
case "$-" in
  *i*) ;;
  *) return ;;
esac

if command -v dircolors >/dev/null 2>&1; then
  eval "$(dircolors -b)"
fi

alias ll='ls -alF --color=auto'
alias la='ls -A --color=auto'
alias l='ls -CF --color=auto'
alias grep='grep --color=auto'
alias egrep='egrep --color=auto'
alias fgrep='fgrep --color=auto'
alias vi='vim'
alias cls='clear'

if [ -n "${BASH_VERSION:-}" ]; then
  export HISTSIZE=5000
  export HISTFILESIZE=10000
  export HISTCONTROL=ignoreboth:erasedups
  export HISTTIMEFORMAT='%F %T '
  shopt -s histappend 2>/dev/null || true
  PROMPT_COMMAND='history -a; history -c; history -r'
fi

if [ -z "${BASH_VERSION:-}" ]; then
  return
fi

if command -v tput >/dev/null 2>&1; then
  if [ "$(tput colors 2>/dev/null || echo 0)" -lt 8 ]; then
    return
  fi
fi

PS1='\[\e[1;32m\]\u\[\e[0m\]@\[\e[1;32m\]\h\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\] \[\e[1;31m\]\t\[\e[0m\] \$ '
EOF

  chmod 644 "${PROFILE_SCRIPT}"
  echo "已写入 ${PROFILE_SCRIPT}。"
}

configure_vim() {
  cat > "${VIM_LOCAL_CONFIG}" <<'EOF'
set autoindent
set enc=utf-8
set history=1000
set hlsearch
set incsearch
set iskeyword+=_,$,@,%,#,-
set linebreak
set mouse=c
set number
set ruler
set softtabstop=2
set shiftwidth=2
set showcmd
set showmatch
set showmode
set tabstop=2
set t_Co=256
set paste
syntax on
EOF

  echo "已写入 ${VIM_LOCAL_CONFIG}。"
}

configure_ufw() {
  ufw default deny incoming
  ufw default allow outgoing

  for port in "${UFW_PORTS[@]}"; do
    ufw allow "${port}/tcp"
  done

  ufw limit 22/tcp
  ufw logging low

  ufw --force enable
  dmesg -n 1 || true
  systemctl enable ufw >/dev/null 2>&1 || true
  echo "已配置 UFW 允许端口: ${UFW_PORTS[*]}，并将 UFW 日志级别设置为 low。"
}

configure_fail2ban() {
  cat > "${FAIL2BAN_LOCAL}" <<'EOF'
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
banaction = ufw
backend = systemd

[sshd]
enabled = true
EOF

  systemctl enable fail2ban
  systemctl restart fail2ban
  echo "已写入 ${FAIL2BAN_LOCAL}。"
}

calculate_swap_size_mb() {
  local mem_kb
  local mem_mb

  mem_kb="$(awk '/MemTotal:/ {print $2}' /proc/meminfo)"
  mem_mb="$(((mem_kb + 1023) / 1024))"

  if (( mem_mb <= 2048 )); then
    printf '%s\n' "${mem_mb}"
  else
    printf '4096\n'
  fi
}

ensure_swap_fstab_entry() {
  if ! grep -qE "^${SWAP_FILE//\//\\/}[[:space:]]+none[[:space:]]+swap[[:space:]]+sw[[:space:]]+0[[:space:]]+0$" /etc/fstab; then
    printf '%s none swap sw 0 0\n' "${SWAP_FILE}" >> /etc/fstab
  fi
}

swap_file_on_btrfs() {
  [[ "$(stat -f -c %T "$(dirname "${SWAP_FILE}")")" == "btrfs" ]]
}

swap_file_has_nocow() {
  [[ "$(lsattr -d "${SWAP_FILE}" 2>/dev/null | awk '{print $1}')" == *C* ]]
}

configure_swap() {
  local swap_size_mb

  if swapon --noheadings --show=NAME | grep -q .; then
    echo "检测到系统已有启用中的 swap，跳过创建。"
    return
  fi

  swap_size_mb="$(calculate_swap_size_mb)"

  # btrfs 上的 swap 文件必须关闭写时复制，而且只能在文件为空时设置，所以不合要求的旧文件要重建。
  if [[ -f "${SWAP_FILE}" ]] && swap_file_on_btrfs && ! swap_file_has_nocow; then
    echo "${SWAP_FILE} 不符合 btrfs 的 swap 要求且未启用，删除后重建。"
    rm -f "${SWAP_FILE}"
  fi

  if [[ -f "${SWAP_FILE}" ]]; then
    chmod 600 "${SWAP_FILE}"
  else
    if swap_file_on_btrfs; then
      truncate -s 0 "${SWAP_FILE}"
      chattr +C "${SWAP_FILE}"
    fi

    if command -v fallocate >/dev/null 2>&1; then
      if ! fallocate -l "${swap_size_mb}M" "${SWAP_FILE}"; then
        dd if=/dev/zero of="${SWAP_FILE}" bs=1M count="${swap_size_mb}" status=progress
      fi
    else
      dd if=/dev/zero of="${SWAP_FILE}" bs=1M count="${swap_size_mb}" status=progress
    fi

    chmod 600 "${SWAP_FILE}"
  fi

  mkswap "${SWAP_FILE}" >/dev/null
  swapon "${SWAP_FILE}"
  ensure_swap_fstab_entry
  echo "已配置 swap，大小 ${swap_size_mb}M。"
}

configure_sysctl() {
  cat > "${SYSCTL_FILE}" <<'EOF'
# 温和型内核参数，适合大多数 Debian 通用服务器
fs.file-max = 1048576
net.core.somaxconn = 1024
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
vm.swappiness = 10
vm.vfs_cache_pressure = 50
EOF

  sysctl --system >/dev/null
  echo "已写入 ${SYSCTL_FILE}。"
}

configure_bbr() {
  # 使用系统自带内核的 BBR，不更换内核；不支持时跳过，不影响其他初始化。
  modprobe tcp_bbr >/dev/null 2>&1 || true

  if ! sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
    echo "当前系统无法开启 BBR，已跳过。"
    return
  fi

  sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || true

  echo "tcp_bbr" > "${BBR_MODULE_FILE}"
  cat > "${BBR_SYSCTL_FILE}" <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

  echo "已开启 BBR，并写入 ${BBR_SYSCTL_FILE}。"
}

configure_auto_updates() {
  cat > "${AUTO_UPGRADES_FILE}" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

  systemctl enable unattended-upgrades >/dev/null 2>&1 || true
  systemctl restart unattended-upgrades >/dev/null 2>&1 || true
  echo "已启用 unattended-upgrades。"
}

# 启用机器上已有的对时程序。返回 0：已启用；1：有程序但启用失败；2：一个都没有。
enable_time_sync_service() {
  local service
  local found=0

  for service in systemd-timesyncd chrony ntpsec ntp openntpd; do
    if ! systemctl cat "${service}.service" >/dev/null 2>&1; then
      continue
    fi

    found=1
    if systemctl enable --now "${service}" >/dev/null 2>&1; then
      echo "已启用 ${service}。"
      return 0
    fi
    echo "${service} 已安装，但启用失败。"
  done

  if (( found )); then
    return 1
  fi
  return 2
}

configure_time_sync() {
  local result=0

  enable_time_sync_service || result=$?

  # 精简系统可能没带对时程序，这时才安装；已有程序的机器不动，避免互相替换。
  if (( result == 2 )); then
    echo "没有检测到时间同步程序，正在安装 systemd-timesyncd。"
    apt-get install -y systemd-timesyncd
    result=0
    enable_time_sync_service || result=$?
  fi

  if (( result != 0 )); then
    echo "时间同步没有启用成功。"
    return 1
  fi
}

configure_log_limits() {
  install -d -m 755 "${JOURNALD_DROPIN_DIR}"
  cat > "${JOURNALD_DROPIN_FILE}" <<'EOF'
[Journal]
SystemMaxUse=200M
RuntimeMaxUse=50M
MaxRetentionSec=14day
EOF

  systemctl restart systemd-journald
  systemctl enable logrotate.timer >/dev/null 2>&1 || true
  echo "已写入 ${JOURNALD_DROPIN_FILE}。"
}

configure_file_limits() {
  cat > "${LIMITS_FILE}" <<'EOF'
* soft nofile 65535
* hard nofile 65535
root soft nofile 65535
root hard nofile 65535
EOF

  install -d -m 755 "${SYSTEMD_SYSTEM_CONF_DIR}" "${SYSTEMD_USER_CONF_DIR}"

  cat > "${SYSTEMD_SYSTEM_CONF_FILE}" <<'EOF'
[Manager]
DefaultLimitNOFILE=65535
EOF

  cat > "${SYSTEMD_USER_CONF_FILE}" <<'EOF'
[Manager]
DefaultLimitNOFILE=65535
EOF

  systemctl daemon-reexec >/dev/null 2>&1 || true
  echo "已写入文件句柄限制配置。"
}

reload_sshd() {
  if command -v sshd >/dev/null 2>&1; then
    sshd -t
  else
    echo "未找到 sshd 命令，无法校验 SSH 配置。"
    exit 1
  fi

  if systemctl restart ssh >/dev/null 2>&1; then
    echo "已重启 ssh 服务。"
    return
  fi

  if systemctl restart sshd >/dev/null 2>&1; then
    echo "已重启 sshd 服务。"
    return
  fi

  echo "未找到 ssh/sshd systemd 服务，请手动重启 SSH。"
  exit 1
}

print_post_checks() {
  echo
  echo "========== 自检信息 =========="
  echo
  echo "[Debian 版本]"
  echo "${VERSION_NOTE}"
  echo
  echo "[当前时间]"
  timedatectl 2>/dev/null || date
  echo
  echo "[UFW 状态]"
  ufw status verbose || true
  echo
  echo "[fail2ban 状态]"
  fail2ban-client status 2>/dev/null || true
  echo
  echo "[fail2ban sshd 状态]"
  fail2ban-client status sshd 2>/dev/null || true
  echo
  echo "[swap 状态]"
  swapon --show || true
  echo
  echo "[TCP 拥塞控制，显示 bbr 表示已开启]"
  sysctl -n net.ipv4.tcp_congestion_control || true
  echo
  echo "[文件句柄限制]"
  ulimit -n || true
  echo
  echo "[监听端口]"
  ss -tulpn || true
}

main() {
  trap on_exit EXIT

  run_required "检查 root 权限" require_root
  run_required "检查系统类型" ensure_debian_like
  run_required "检查 Debian 版本" check_debian_version
  run_required "输入主机名" prompt_hostname_if_needed
  run_required "输入管理员用户名" prompt_admin_user_if_needed
  run_required "检查管理员用户名" validate_admin_user

  # 先写提醒，这样中途断线、看不到报错时，下次登录也能知道没做完。
  run_required "写入未完成提醒" write_incomplete_notice "初始化中途中断，或者还在运行。"
  NOTICE_READY=1

  run_required "设置主机名" configure_hostname
  run_required "创建管理员用户" ensure_user_exists
  run_required "把管理员加入 sudo 组" ensure_user_in_sudo_group
  run_required "安装常用软件" ensure_common_packages
  run_required "写入 SSH 登录规则" configure_ssh_login_policy

  run_step "设置时区" configure_timezone
  run_step "配置 swap" configure_swap
  run_step "写入系统参数" configure_sysctl
  run_step "开启 BBR" configure_bbr
  run_step "启用自动安全更新" configure_auto_updates
  run_step "配置时间同步" configure_time_sync
  run_step "限制日志占用" configure_log_limits
  run_step "提升文件句柄上限" configure_file_limits
  run_step "配置彩色提示符" configure_color_prompt
  run_step "配置 Vim" configure_vim
  run_step "配置防火墙" configure_ufw
  run_step "配置 fail2ban" configure_fail2ban
  run_step "重启 SSH" reload_sshd

  print_post_checks

  run_step "核对 swap 已启用" verify_swap
  run_step "核对彩色提示符已写入" verify_color_prompt
  run_step "核对防火墙已开启" verify_ufw
  run_step "核对 fail2ban 在运行" verify_fail2ban

  # 结论放在最后，保证最后一屏就能看到成功还是失败。
  if (( ${#FAILED_STEPS[@]} > 0 )); then
    local failed_list
    failed_list="$(printf '%s、' "${FAILED_STEPS[@]}")"
    report_failure "失败的步骤：${failed_list%、}"
    exit 1
  fi

  CURRENT_STEP="清除未完成提醒"
  rm -f "${INCOMPLETE_NOTICE}"
  RESULT_REPORTED=1

  echo
  echo "完成："
  echo "1. 主机名已设置为 ${HOSTNAME_VALUE}"
  echo "2. 用户 ${NEW_USER} 已创建或已存在"
  echo "3. 用户 ${NEW_USER} 已加入 sudo 组"
  echo "4. 时区已设置为 ${TIMEZONE}"
  echo "5. root SSH 登录已禁用"
  echo "6. SSH 已限制为用户 ${NEW_USER} 登录，并收紧认证参数"
  echo "7. SSH 密码登录已明确启用"
  echo "8. swap 已按规则配置"
  echo "9. sysctl 温和优化已写入"
  echo "10. 自动安全更新和时间同步已启用"
  echo "11. journald 日志占用已限制，logrotate 已确保安装"
  echo "12. 文件句柄限制已提升到 65535"
  echo "13. 彩色终端提示符、alias、历史记录已配置"
  echo "14. Vim 常用配置已写入"
  echo "15. UFW 已启用并放行端口: ${UFW_PORTS[*]}，并对 22 端口做基础限速"
  echo "16. fail2ban 已启用: 10 分钟内失败 5 次封禁 1 小时"
  echo "17. 常用软件已安装: ${COMMON_PACKAGES[*]}"
  echo
  echo "建议你现在新开一个终端，验证 ${NEW_USER} 登录、彩色提示符和 vim 配置是否符合习惯。"
  printf '\n\033[1;37;42m%s\033[0m\n' " 初始化全部完成，没有失败的步骤 "
}

main "$@"
