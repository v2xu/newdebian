#!/usr/bin/env bash

# Debian 跨代升级，一次只升一代。目前只支持 12（bookworm）升 13（trixie）。
# 步骤依据 Debian 13 官方发行说明第 4、5 章：
# https://www.debian.org/releases/trixie/release-notes/upgrading.en.html
#
# 只检查、不改动：bash debian-upgrade.sh --check
# 正式升级：      bash debian-upgrade.sh
# 重启后验收：    再运行一次 bash debian-upgrade.sh

set -euo pipefail

# 其他代数要先看过对应的官方说明、改好检查项，再修改这五行。
FROM_VERSION="12"
FROM_CODENAME="bookworm"
TO_VERSION="13"
TO_CODENAME="trixie"
TO_KERNEL="6.12"

# 官方要求：远程升级前 OpenSSH 至少是这个版本，否则升级中断后可能连不回来。
MIN_SSH_VERSION="1:9.2p1-2+deb12u7"
DEBIAN_DISTS_URL="https://deb.debian.org/debian/dists"
KEYRING="/usr/share/keyrings/debian-archive-keyring.gpg"
NEW_SOURCES_FILE="/etc/apt/sources.list.d/debian.sources"
STATE_DIR="/var/lib/debian-upgrade"
STATE_FILE="${STATE_DIR}/state"
MIN_ROOT_FREE_MB=3072
SPACE_MARGIN_MB=512

APT_OPTIONS=(
  -o DPkg::Lock::Timeout=300
  -o Dpkg::Options::=--force-confdef
  -o Dpkg::Options::=--force-confold
)

CHECK_ONLY=0
STAGE=""
BACKUP_DIR=""
BLOCKERS=()
WARNINGS=()
THIRD_PARTY=()
CURRENT_STEP="启动脚本"
SOURCES_CHANGED=0
TIMERS_STOPPED=0
FINISHED=0

red() { printf '\033[1;31m%s\033[0m\n' "$*"; }
yellow() { printf '\033[1;33m%s\033[0m\n' "$*"; }
green() { printf '\033[1;32m%s\033[0m\n' "$*"; }

step() {
  CURRENT_STEP="$1"
  printf '\n\033[1;34m== %s ==\033[0m\n' "$1"
}

stop() {
  FINISHED=1
  red "$@"
  exit 1
}

# ---------- 状态与退出处理 ----------

# STAGE 为空：没开始；upgrading：软件包已经开始更换；reboot：等重启后验收。
save_state() {
  STAGE="$1"
  install -d -m 700 "${STATE_DIR}"
  printf 'STAGE=%s\nBACKUP_DIR=%s\nTARGET=%s\n' "${STAGE}" "${BACKUP_DIR}" "${TO_VERSION}" > "${STATE_FILE}.new"
  mv "${STATE_FILE}.new" "${STATE_FILE}"
}

load_state() {
  [[ -r "${STATE_FILE}" ]] || return 0
  STAGE="$(sed -n 's/^STAGE=//p' "${STATE_FILE}")"
  BACKUP_DIR="$(sed -n 's/^BACKUP_DIR=//p' "${STATE_FILE}")"

  if [[ "$(sed -n 's/^TARGET=//p' "${STATE_FILE}")" != "${TO_VERSION}" ]]; then
    stop "上次的升级记录 ${STATE_FILE} 跟本脚本的目标版本不一致，已停止。"
  fi
  if [[ ( "${STAGE}" != "upgrading" && "${STAGE}" != "reboot" ) || ! -d "${BACKUP_DIR}" ]]; then
    stop "上次的升级记录 ${STATE_FILE} 不完整，或者备份目录不见了，已停止。"
  fi
}

stop_auto_updates() {
  TIMERS_STOPPED=1
  systemctl stop apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
}

start_auto_updates() {
  (( TIMERS_STOPPED )) || return 0
  systemctl start apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
  TIMERS_STOPPED=0
}

restore_sources() {
  (( SOURCES_CHANGED )) || return 0
  rm -f "${NEW_SOURCES_FILE}"
  cp -a "${BACKUP_DIR}/apt-sources/." /etc/apt/ || return 1
  SOURCES_CHANGED=0
  echo "软件源已恢复成升级前的样子。"
  apt-get update >/dev/null 2>&1 || yellow "软件源已恢复，但刷新软件列表失败，请稍后手动运行 apt-get update。"
}

on_exit() {
  local code=$?

  trap - EXIT
  set +e
  if [[ "${STAGE}" == "upgrading" ]]; then
    # 新旧软件混在一起时不恢复自动更新，也不恢复旧软件源。
    printf '\n\033[1;37;41m%s\033[0m\n' " 升级没有完成，先不要重启 "
    red "停在这一步：${CURRENT_STEP}。"
    echo "请往上翻，找到具体报错。处理后重新运行本脚本，会接着做。"
    echo "备份目录：${BACKUP_DIR}"
  else
    if ! restore_sources; then
      red "软件源恢复失败，请手动从 ${BACKUP_DIR}/apt-sources 复制回 /etc/apt。"
    fi
    start_auto_updates
    if (( code != 0 && ! FINISHED )); then
      printf '\n\033[1;37;41m%s\033[0m\n' " 出错停止，还没有开始跨代升级 "
      red "停在这一步：${CURRENT_STEP}。请往上翻，找到具体报错。"
    fi
  fi
  exit "${code}"
}

# ---------- 识别版本 ----------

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

os_value() {
  (. /etc/os-release && eval "printf '%s' \"\${$1:-}\"")
}

require_debian() {
  [[ "${EUID}" -eq 0 ]] || stop "请用 root 运行此脚本。"
  [[ -r /etc/os-release ]] || stop "无法识别系统版本，缺少 /etc/os-release。"
  # Ubuntu 等衍生系统不能用 Debian 的软件源升级。
  [[ "$(os_value ID)" == "debian" ]] || stop "当前系统不是 Debian，已停止。"
}

check_versions() {
  local release_info latest_version latest_codename local_version

  step "查询最新正式版"
  local_version="$(os_value VERSION_ID)"
  release_info="$(download_text "${DEBIAN_DISTS_URL}/stable/Release" || true)"
  latest_version="$(sed -n 's/^Version:[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<< "${release_info}")"
  latest_codename="$(sed -n 's/^Codename:[[:space:]]*\([a-z][a-z]*\).*/\1/p' <<< "${release_info}")"

  if [[ ! "${latest_version}" =~ ^[0-9]+$ || -z "${latest_codename}" ]]; then
    stop "没能从 Debian 官方源查到最新版本，已停止，没有做任何改动。"
  fi

  echo "本机：Debian ${local_version:-版本未知}"
  echo "最新正式版：Debian ${latest_version}（${latest_codename}）"

  if [[ ! "${local_version}" =~ ^[0-9]+$ ]] || (( local_version > latest_version )); then
    stop "本机可能是 Debian 测试版，本脚本不处理，已停止。"
  fi
  if (( local_version == latest_version )); then
    FINISHED=1
    green "已是最新正式版，不需要跨代升级。"
    exit 0
  fi
  if (( local_version < FROM_VERSION )); then
    stop "官方不支持跳级，要从 ${local_version} 一代一代升。本脚本只支持 ${FROM_VERSION} 升 ${TO_VERSION}，建议直接重装成 Debian ${latest_version}。"
  fi
  if (( local_version > FROM_VERSION )); then
    stop "本脚本还不支持从 Debian ${local_version} 往上升，要先看过 Debian ${latest_version} 的官方说明再更新脚本。"
  fi
  if (( latest_version < TO_VERSION )); then
    stop "Debian ${TO_VERSION} 还不是正式版，已停止。"
  fi
  if (( latest_version > TO_VERSION )); then
    yellow "这次只升到 Debian ${TO_VERSION}；不能直接跳到 ${latest_version}。"
  fi
}

# ---------- 升级前检查 ----------

is_container() { systemd-detect-virt --container --quiet 2>/dev/null; }

package_installed() {
  [[ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null || true)" == "installed" ]]
}

free_mb() { df -Pm "$1" | awk 'NR==2 {print $4}'; }
size_mb() { df -Pm "$1" | awk 'NR==2 {print $2}'; }

# sudo 会清掉 TMUX、STY 等变量，所以沿着父进程找 tmux 或 screen。
in_tmux_or_screen() {
  local pid=$$ name

  while [[ "${pid}" =~ ^[0-9]+$ ]] && (( pid > 1 )); do
    name="$(cat "/proc/${pid}/comm" 2>/dev/null || true)"
    case "${name}" in
      tmux*|screen*|SCREEN*) return 0 ;;
    esac
    pid="$(awk '/^PPid:/ {print $2}' "/proc/${pid}/status" 2>/dev/null || true)"
  done
  return 1
}

list_source_files() {
  local file

  for file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [[ ! -f "${file}" ]] || printf '%s\n' "${file}"
  done
}

# Origin 来自软件源自己签名的说明文件，商家的 Debian 镜像站也会写 Debian。
find_third_party_sources() {
  local line

  while IFS= read -r line; do
    [[ -z "${line}" ]] || THIRD_PARTY+=("${line}")
  done < <(
    apt-get indextargets --format '$(ORIGIN)|$(SITE)|$(CODENAME)' 'Created-By: Packages' 2>/dev/null \
      | awk -F'|' '$1 != "Debian" {print $2 "（" ($1 == "" || $1 ~ /ORIGIN/ ? "来源未知" : $1) "）"}' | sort -u
  )
}

check_grub() {
  local devices device

  package_installed grub-pc || return 0
  devices="$(debconf-show grub-pc 2>/dev/null | sed -n 's/^[* ]*grub-pc\/install_devices: *//p')"
  if [[ -z "${devices}" ]]; then
    BLOCKERS+=("没有记录启动程序 grub 装在哪块硬盘，升级后可能开不了机。先运行 dpkg-reconfigure grub-pc，选中系统所在的整块硬盘。")
    return
  fi
  while IFS= read -r device; do
    if [[ -n "${device}" && ! -b "${device}" ]]; then
      BLOCKERS+=("启动程序 grub 记录的硬盘 ${device} 不存在。先运行 dpkg-reconfigure grub-pc，重新选中系统所在的整块硬盘。")
    fi
  done < <(tr ',' '\n' <<< "${devices}" | sed 's/^ *//; s/ *$//')
}

check_boot_and_network() {
  local interface driver arch

  # 容器型 VPS 用的是商家的内核，不需要检查这些。
  if is_container; then
    WARNINGS+=("这是容器型 VPS，内核由商家控制。请先问商家支不支持 Debian ${TO_VERSION}。")
    return
  fi

  arch="$(dpkg --print-architecture)"
  if ! dpkg-query -W -f='${db:Status-Status} ${Package}\n' 'linux-image-*' 2>/dev/null \
    | grep -Eq "^installed linux-image-((cloud|rt)-)?${arch}$"; then
    BLOCKERS+=("没装 Debian 的内核总包（如 linux-image-${arch}），升级时不会自动换新内核。")
  fi

  # /boot 单独分区时，官方要求至少 768MB、剩余约 300MB。
  if mountpoint -q /boot; then
    if (( $(size_mb /boot) < 700 || $(free_mb /boot) < 300 )); then
      BLOCKERS+=("/boot 分区太小或快满了，官方要求至少 768MB、剩余约 300MB。")
    fi
  fi

  check_grub

  if [[ "${arch}" == "arm64" ]]; then
    WARNINGS+=("arm64 云主机升级后可能需要手动处理 UEFI 启动，请先看官方说明 5.1.30 节。")
  fi

  for interface in /sys/class/net/*; do
    [[ -e "${interface}/device/driver" ]] || continue
    driver="$(basename "$(readlink -f "${interface}/device/driver")")"
    if [[ "${driver}" == "i40e" ]]; then
      BLOCKERS+=("网卡 ${interface##*/} 用 i40e 驱动，官方说明升级后网卡名可能改变，导致断网。")
    fi
  done
}

run_checks() {
  local arch holds audit pins package found

  step "检查能不能升级"
  arch="$(dpkg --print-architecture)"
  if [[ "${arch}" != "amd64" && "${arch}" != "arm64" ]]; then
    BLOCKERS+=("系统架构是 ${arch}，本脚本只支持 amd64 和 arm64。")
  fi

  audit="$(dpkg --audit)"
  [[ -z "${audit}" ]] || BLOCKERS+=("有软件没有装完整，先运行 dpkg --audit 查看并修好。")

  holds="$(apt-mark showhold)"
  [[ -z "${holds}" ]] || BLOCKERS+=("有软件被锁定版本：$(tr '\n' ' ' <<< "${holds}")。先用 apt-mark unhold 解除。")

  pins="$(find /etc/apt/preferences /etc/apt/preferences.d -type f -size +0 2>/dev/null || true)"
  [[ -z "${pins}" ]] || BLOCKERS+=("设置过软件版本优先级：$(tr '\n' ' ' <<< "${pins}")。先确认能不能移走。")

  if (( $(free_mb /) < MIN_ROOT_FREE_MB )); then
    BLOCKERS+=("系统盘只剩 $(free_mb /)MB，先清理到至少 ${MIN_ROOT_FREE_MB}MB。")
  fi

  # 这些软件跨代升级要单独处理数据或配置，脚本不代劳。
  found=()
  while IFS= read -r package; do
    found+=("${package}")
  done < <(
    dpkg-query -W -f='${db:Status-Status} ${Package}\n' 2>/dev/null \
      | awk '$1 == "installed" && $2 ~ /^(mariadb-server|mysql-server|mysql-community-server|postgresql-[0-9]+|rabbitmq-server|dovecot-core|slapd|bacula-director.*)$/ {print $2}'
  )
  if (( ${#found[@]} > 0 )); then
    BLOCKERS+=("装了需要单独处理的软件：${found[*]}。要先看官方说明，做好数据备份和升级方案。")
  fi

  check_boot_and_network

  find_third_party_sources
  if (( ${#THIRD_PARTY[@]} > 0 )); then
    WARNINGS+=("有第三方软件源，升级时会停用，升级后要手动加回支持 Debian ${TO_VERSION} 的版本：${THIRD_PARTY[*]}")
  fi

  if grep -Eqs '^[[:space:]]*[a-z]' /etc/sysctl.conf; then
    WARNINGS+=("Debian ${TO_VERSION} 不再读取 /etc/sysctl.conf。里面的设置要移到 /etc/sysctl.d/ 下，否则重启后失效。")
  fi

  if ! in_tmux_or_screen; then
    if (( CHECK_ONLY )); then
      WARNINGS+=("正式升级时要在 tmux 里运行，防止断线中断升级。")
    else
      BLOCKERS+=("没有在 tmux 里运行，断线会中断升级。先运行 tmux new -s upgrade，再在里面运行本脚本。断线后用 tmux attach -t upgrade 接回来。")
    fi
  fi

  print_check_result
}

print_check_result() {
  local item

  if (( ${#WARNINGS[@]} > 0 )); then
    yellow "需要留意："
    for item in "${WARNINGS[@]}"; do yellow "  - ${item}"; done
  fi
  if (( ${#BLOCKERS[@]} > 0 )); then
    red "还不能升级，先处理下面的问题："
    for item in "${BLOCKERS[@]}"; do red "  - ${item}"; done
    stop "检查没有通过，没有做任何改动。"
  fi
  green "检查通过。"
}

confirm() {
  local answer

  read -r -p "$1 输入 yes 继续，其他任何输入都会停止: " answer || answer=""
  [[ "${answer}" == "yes" ]] || stop "已停止，没有开始跨代升级。"
}

confirm_recovery() {
  step "确认退路"
  echo "跨代升级会更换整个系统的软件，过程中服务会中断，最后要重启。万一开不了机，只能靠快照和商家后台恢复。"
  confirm "1/2 你已经在商家后台给这台机器做好快照或完整备份了吗？"
  confirm "2/2 你已经试过用商家后台的控制台（VNC）登录这台机器，而且能登进去吗？"
}

# ---------- 升级 ----------

link_name() {
  udevadm test-builtin net_setup_link "/sys/class/net/$1" 2>/dev/null | sed -n 's/^ID_NET_NAME=//p'
}

list_network_cards() {
  local interface

  for interface in /sys/class/net/*; do
    [[ ! -e "${interface}/device" ]] || printf '%s\n' "${interface##*/}"
  done
}

running_containers() {
  command -v docker >/dev/null 2>&1 || return 0
  docker ps --format '{{.Names}}' 2>/dev/null | LC_ALL=C sort || true
}

create_backup() {
  local file interface
  local backup_paths=(etc var/lib/dpkg)

  step "备份系统配置"
  BACKUP_DIR="/root/debian-upgrade-backup-$(date +%Y%m%d%H%M%S)"
  install -d -m 700 "${BACKUP_DIR}" "${BACKUP_DIR}/apt-sources/sources.list.d"

  [[ ! -f /var/lib/apt/extended_states ]] || backup_paths+=(var/lib/apt/extended_states)
  tar -C / -czf "${BACKUP_DIR}/system-config.tar.gz" "${backup_paths[@]}"
  tar -tzf "${BACKUP_DIR}/system-config.tar.gz" >/dev/null
  dpkg --get-selections '*' > "${BACKUP_DIR}/packages.txt"
  running_containers > "${BACKUP_DIR}/containers.txt"

  while IFS= read -r file; do
    cp -a "${file}" "${BACKUP_DIR}/apt-sources/${file#/etc/apt/}"
  done < <(list_source_files)

  while IFS= read -r interface; do
    printf '%s %s\n' "${interface}" "$(link_name "${interface}" || true)"
  done < <(list_network_cards) > "${BACKUP_DIR}/network.txt"

  echo "已备份到 ${BACKUP_DIR}。这里只有系统配置，不包括网站、数据库等业务数据。"
}

# 用版本代号，不用 stable，免得以后新版一发布就误升。
write_sources() {
  local codename="$1" components="main non-free-firmware" extra file
  local old_files=()

  while IFS= read -r file; do
    old_files+=("${file}")
  done < <(find "${BACKUP_DIR}/apt-sources" -type f)

  for extra in contrib non-free; do
    if (( ${#old_files[@]} > 0 )) \
      && grep -hEv '^[[:space:]]*#' "${old_files[@]}" | grep -Eq "(^|[[:space:]])${extra}([[:space:]]|$)"; then
      components+=" ${extra}"
    fi
  done

  SOURCES_CHANGED=1
  while IFS= read -r file; do
    rm -f "${file}"
  done < <(list_source_files)

  cat > "${NEW_SOURCES_FILE}" <<EOF
Types: deb
URIs: https://deb.debian.org/debian
Suites: ${codename} ${codename}-updates
Components: ${components}
Signed-By: ${KEYRING}

Types: deb
URIs: https://security.debian.org/debian-security
Suites: ${codename}-security
Components: ${components}
Signed-By: ${KEYRING}
EOF
  chmod 644 "${NEW_SOURCES_FILE}"

  # 有一个源没刷新成功就算失败，不拿残缺的软件列表升级。
  apt-get "${APT_OPTIONS[@]}" -o APT::Update::Error-Mode=any update
}

update_current_release() {
  local ssh_version

  step "先把 Debian ${FROM_VERSION} 更新到最新"
  write_sources "${FROM_CODENAME}"
  apt-get "${APT_OPTIONS[@]}" -y upgrade --with-new-pkgs

  if package_installed openssh-server; then
    ssh_version="$(dpkg-query -W -f='${Version}' openssh-server)"
    if ! dpkg --compare-versions "${ssh_version}" ge "${MIN_SSH_VERSION}"; then
      stop "SSH 版本 ${ssh_version} 太旧，升级中断后可能连不回来，已停止。"
    fi
  fi
}

# 把 apt 输出里的 “12.3 MB” 换算成 MB，向上取整。
to_mb() {
  awk -v value="$1" -v unit="$2" 'BEGIN {
    gsub(",", "", value)
    if (unit == "GB") value *= 1000
    else if (unit == "kB") value /= 1000
    else if (unit == "B") value /= 1000000
    printf "%d\n", value + 0.999
  }'
}

preview_upgrade() {
  local plan summary removed download_mb=0 extra_mb=0 need_mb

  step "预览升级到 Debian ${TO_VERSION} 的改动"
  write_sources "${TO_CODENAME}"

  # --assume-no 只计算、不安装，正常情况下也会返回错误码。
  plan="$(LC_ALL=C apt-get "${APT_OPTIONS[@]}" --assume-no dist-upgrade 2>&1 || true)"
  summary="$(grep -E '^[0-9]+ upgraded, ' <<< "${plan}" || true)"
  if [[ -z "${summary}" ]]; then
    printf '%s\n' "${plan}"
    stop "算不出升级方案，已停止。"
  fi
  if [[ "${summary}" == "0 upgraded, "* ]]; then
    stop "没有找到可升级的软件，结果不正常，已停止。"
  fi

  if [[ "${plan}" =~ Need\ to\ get\ ([0-9.,]+)\ ([kMG]?B) ]]; then
    download_mb="$(to_mb "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")"
  fi
  if [[ "${plan}" =~ Need\ to\ get\ [0-9.,]+\ [kMG]?B/([0-9.,]+)\ ([kMG]?B) ]]; then
    download_mb="$(to_mb "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")"
  fi
  if [[ "${plan}" =~ operation,\ ([0-9.,]+)\ ([kMG]?B)\ of\ additional ]]; then
    extra_mb="$(to_mb "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")"
  fi

  need_mb=$(( download_mb + extra_mb + SPACE_MARGIN_MB ))
  echo "要下载约 ${download_mb}MB，装好后多占约 ${extra_mb}MB。"
  if (( $(free_mb /) < need_mb || $(free_mb /var/cache/apt) < download_mb + SPACE_MARGIN_MB )); then
    stop "硬盘空间不够：系统盘需要约 ${need_mb}MB，现在剩 $(free_mb /)MB。已停止。"
  fi

  removed="$(awk '/^The following packages will be REMOVED:/ {on = 1; next} on && /^ / {print; next} {on = 0}' <<< "${plan}")"
  if [[ -n "${removed}" ]]; then
    yellow "升级会删除下面这些软件。如果里面有你要用的，请停止："
    printf '%s\n' "${removed}"
  else
    echo "不会删除任何软件。"
  fi

  confirm "以上改动可以接受，现在开始升级到 Debian ${TO_VERSION} 吗？"
}

upgrade_packages() {
  step "下载全部软件包"
  apt-get "${APT_OPTIONS[@]}" -y --download-only dist-upgrade

  save_state "upgrading"
  SOURCES_CHANGED=0

  # 官方建议分两步：先升级不牵涉增删的软件，再做完整升级。
  step "第一步：升级已有软件"
  apt-get "${APT_OPTIONS[@]}" -y upgrade --without-new-pkgs

  step "第二步：完整升级"
  apt-get "${APT_OPTIONS[@]}" -y dist-upgrade
}

resume_upgrade() {
  step "接着上次没做完的升级"
  echo "备份目录：${BACKUP_DIR}"
  in_tmux_or_screen || stop "请先运行 tmux new -s upgrade，再在里面运行本脚本。"
  stop_auto_updates
  dpkg --force-confdef --force-confold --configure -a
  apt-get "${APT_OPTIONS[@]}" -o APT::Update::Error-Mode=any update
  apt-get "${APT_OPTIONS[@]}" -y --fix-broken install
  apt-get "${APT_OPTIONS[@]}" -y dist-upgrade
}

verify_before_reboot() {
  local problems=() kernel interface old_name new_name item

  step "重启前检查"
  [[ "$(os_value VERSION_ID)" == "${TO_VERSION}" ]] || problems+=("系统版本还不是 Debian ${TO_VERSION}。")
  [[ -z "$(dpkg --audit)" ]] || problems+=("有软件没有装完整，运行 dpkg --audit 查看。")
  apt-get check >/dev/null 2>&1 || problems+=("软件依赖有问题，运行 apt-get check 查看。")

  if package_installed openssh-server; then
    install -d -m 755 /run/sshd
    sshd -t || problems+=("SSH 配置有错误，重启后可能连不上。")
  fi

  if ! is_container; then
    # 最新内核必须来自新版本，并且带有启动文件。
    kernel="$(dpkg-query -W -f='${db:Status-Status} ${Package} ${Version}\n' 'linux-image-[0-9]*' 2>/dev/null \
      | awk '$1 == "installed" {print $3, $2}' | sort -V | tail -n 1 | awk '{print $2}')"
    kernel="${kernel#linux-image-}"
    if [[ -z "${kernel}" || ! -s "/boot/vmlinuz-${kernel}" || ! -s "/boot/initrd.img-${kernel}" ]]; then
      problems+=("新内核的启动文件不完整。")
    elif ! dpkg --compare-versions "${kernel}" ge "${TO_KERNEL}"; then
      problems+=("没有装上 Debian ${TO_VERSION} 的新内核，现在最新的是 ${kernel}。")
    fi

    while read -r interface old_name; do
      new_name="$(link_name "${interface}" || true)"
      if [[ -n "${new_name}" && "${new_name}" != "${interface}" && "${new_name}" != "${old_name}" ]]; then
        problems+=("网卡 ${interface} 重启后可能改名为 ${new_name}，会导致断网。")
      fi
    done < "${BACKUP_DIR}/network.txt"
  fi

  if (( ${#problems[@]} > 0 )); then
    for item in "${problems[@]}"; do red "  - ${item}"; done
    return 1
  fi

  save_state "reboot"
  start_auto_updates
  FINISHED=1
  printf '\n\033[1;37;42m%s\033[0m\n' " 软件已升级到 Debian ${TO_VERSION}，还要重启才算完成 "
  echo "1. 先打开商家后台的控制台（VNC），再运行：reboot"
  echo "2. 重新登录后，再运行一次本脚本做验收。"
  echo "备份目录：${BACKUP_DIR}"
}

verify_after_reboot() {
  local problems=() failed missing service item

  step "重启后验收"
  if [[ "$(stat -c %Y "${STATE_FILE}")" -gt "$(awk '/^btime/ {print $2}' /proc/stat)" ]] && ! is_container; then
    stop "软件已经升级好，但还没有重启。请先运行 reboot，再回来验收。"
  fi

  [[ "$(os_value VERSION_ID)" == "${TO_VERSION}" ]] || problems+=("系统版本不是 Debian ${TO_VERSION}。")
  failed="$(systemctl list-units --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
  [[ -z "${failed}" ]] || problems+=("有服务启动失败：${failed}")

  for service in ssh docker fail2ban nginx; do
    if systemctl is-enabled --quiet "${service}" 2>/dev/null && ! systemctl is-active --quiet "${service}"; then
      problems+=("${service} 没有在运行。")
    fi
  done
  if package_installed ufw && [[ "$(LC_ALL=C ufw status 2>/dev/null)" != *"Status: active"* ]]; then
    problems+=("防火墙没有开启。")
  fi

  missing="$(LC_ALL=C comm -23 "${BACKUP_DIR}/containers.txt" <(running_containers) | tr '\n' ' ')"
  [[ -z "${missing}" ]] || problems+=("升级前在运行的 Docker 容器现在没有运行：${missing}")

  if (( ${#problems[@]} > 0 )); then
    for item in "${problems[@]}"; do red "  - ${item}"; done
    stop "验收没有通过。处理后再运行一次本脚本。"
  fi

  rm -f "${STATE_FILE}"
  FINISHED=1
  echo "系统：$(os_value PRETTY_NAME)，内核：$(uname -r)"
  printf '\n\033[1;37;42m%s\033[0m\n' " 升级完成，系统检查全部通过 "
  echo "还要你自己实际用一下网站或节点，确认业务正常。"
  echo "都正常后，再处理这些："
  echo "- 停用的第三方软件源，原文件在 ${BACKUP_DIR}/apt-sources"
  echo "- 不再需要的旧软件，先看清单再决定：apt-get --assume-no autoremove"
}

main() {
  case "${1:-}" in
    "") ;;
    --check) CHECK_ONLY=1 ;;
    *) echo "用法：bash debian-upgrade.sh [--check]"; exit 1 ;;
  esac

  export DEBIAN_FRONTEND=noninteractive
  export NEEDRESTART_MODE=a
  export APT_LISTCHANGES_FRONTEND=none
  export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

  require_debian
  load_state

  if (( CHECK_ONLY )) && [[ -n "${STAGE}" ]]; then
    echo "上次的升级还没走完（${STAGE}）。请直接运行 bash debian-upgrade.sh 继续。"
    exit 1
  fi

  trap on_exit EXIT

  case "${STAGE}" in
    reboot)
      verify_after_reboot
      return
      ;;
    upgrading)
      resume_upgrade
      ;;
    *)
      check_versions
      run_checks
      if (( CHECK_ONLY )); then
        echo "这次只检查，没有做任何改动。"
        return
      fi
      confirm_recovery
      create_backup
      stop_auto_updates
      update_current_release
      preview_upgrade
      upgrade_packages
      ;;
  esac

  verify_before_reboot
}

main "$@"
