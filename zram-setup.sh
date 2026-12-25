#!/usr/bin/env bash
#
# zram-setup.sh — Linux zram 一键设置脚本
#
#   sudo bash zram-setup.sh                  # 立即启用并设置开机自启
#   sudo bash zram-setup.sh --size 2G        # 指定 zram 大小（支持 K/M/G 或 50%）
#   sudo bash zram-setup.sh status           # 查看状态
#   sudo bash zram-setup.sh uninstall        # 停用并清理
#
# 默认：zram 大小为物理内存的 50%（上限 4G），zstd 压缩，swap 优先级 100
#       并设置 vm.swappiness=100、vm.page-cluster=0
#
set -euo pipefail

CONF=/etc/zram-setup.conf
BIN=/usr/local/sbin/zram-setup.sh
UNIT=/etc/systemd/system/zram-setup.service
SYSCTL_CONF=/etc/sysctl.d/99-zram-setup.conf
SYS=/sys/block/zram0
DEV=/dev/zram0

msg()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
zram-setup.sh — Linux zram 一键设置脚本

用法:
  sudo bash zram-setup.sh                  # 安装并立即启用（默认：内存的 50%，上限 4G）
  sudo bash zram-setup.sh --size 2G        # 指定 zram 大小（支持 K/M/G 或 50%）
  sudo bash zram-setup.sh --algo lz4       # 指定压缩算法（默认 zstd）
  sudo bash zram-setup.sh --priority 100   # 指定 swap 优先级（默认 100）
  sudo bash zram-setup.sh status           # 查看当前状态
  sudo bash zram-setup.sh uninstall        # 停用并清理

默认配置:
  zram 大小   = 物理内存的 50%（上限 4096 MB）
  压缩算法    = zstd（不支持时自动回退 lz4 / lzo / deflate）
  swap 优先级 = 100
  同时写入 /etc/sysctl.d/99-zram-setup.conf：vm.swappiness=100、vm.page-cluster=0
EOF
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "请用 root 运行：sudo bash $0"
}

mem_total_mb() {
  local kb
  kb=$(awk '/^MemTotal:/ { print $2; exit }' /proc/meminfo 2>/dev/null || true)
  echo $(( ${kb:-0} / 1024 ))
}

default_size_mb() {
  local size
  size=$(( $(mem_total_mb) / 2 ))
  [ "$size" -gt 4096 ] && size=4096
  [ "$size" -lt 64 ] && size=64
  echo "$size"
}

to_mb() {
  local v=$1
  case "$v" in
    *%)
      v=${v%\%}
      [[ "$v" =~ ^[0-9]+$ ]] || die "无效的 --size 值：$1"
      echo $(( $(mem_total_mb) * v / 100 ))
      ;;
    *[gG]) v=${v%[gG]}; [[ "$v" =~ ^[0-9]+$ ]] || die "无效的 --size 值：$1"; echo $(( v * 1024 )) ;;
    *[mM]) v=${v%[mM]}; [[ "$v" =~ ^[0-9]+$ ]] || die "无效的 --size 值：$1"; echo $(( v )) ;;
    *[kK]) v=${v%[kK]}; [[ "$v" =~ ^[0-9]+$ ]] || die "无效的 --size 值：$1"; echo $(( v / 1024 )) ;;
    *) [[ "$v" =~ ^[0-9]+$ ]] || die "无效的 --size 值：$1"; echo "$v" ;;
  esac
}

load_conf() {
  ZRAM_SIZE_MB=0
  ZRAM_ALGO=zstd
  ZRAM_PRIORITY=100
  # shellcheck source=/dev/null
  [ -r "$CONF" ] && . "$CONF"
  ZRAM_SIZE_MB=${ZRAM_SIZE_MB:-0}
  ZRAM_ALGO=${ZRAM_ALGO:-zstd}
  ZRAM_PRIORITY=${ZRAM_PRIORITY:-100}
}

choose_algo() {
  local want=${1:-zstd} a supported f
  f=$SYS/comp_algorithm
  [ -r "$f" ] || f=$SYS/compression_algorithm
  supported=$(tr ' ' '\n' < "$f" 2>/dev/null | tr -d '[]' || true)
  for a in "$want" zstd lz4 lzo-rle lzo deflate; do
    if printf '%s\n' "$supported" | grep -qx -- "$a"; then
      printf '%s\n' "$a"
      return 0
    fi
  done
  printf 'deflate\n'
}

do_start() {
  load_conf
  local size_mb=$ZRAM_SIZE_MB alg=$ZRAM_ALGO prio=$ZRAM_PRIORITY actual
  [ "$size_mb" -gt 0 ] 2>/dev/null || size_mb=$(default_size_mb)

  if [ ! -d "$SYS" ] && command -v modprobe >/dev/null 2>&1; then
    modprobe zram 2>/dev/null || true
  fi
  [ -d "$SYS" ] || die "找不到 $SYS：内核不支持 zram（需要 CONFIG_ZRAM 和 kmod）。"
  [ -w "$SYS/disksize" ] || die "无法写入 $SYS/disksize，请用 root 运行。"

  # 重复执行是安全的：先关闭已有的 zram swap，再重置设备
  if grep -qE "^${DEV}[[:space:]]" /proc/swaps 2>/dev/null; then
    swapoff "$DEV" || die "无法关闭已有的 zram swap（$DEV）。"
  fi
  if [ "$(cat "$SYS/disksize" 2>/dev/null || echo 0)" != "0" ]; then
    echo 1 > "$SYS/reset" 2>/dev/null || true
  fi

  actual=$(choose_algo "$alg")
  [ "$actual" = "$alg" ] || warn "内核不支持压缩算法 $alg，改用 $actual。"
  if [ -w "$SYS/compression_algorithm" ]; then
    echo "$actual" > "$SYS/compression_algorithm"
  else
    echo "$actual" > "$SYS/comp_algorithm" 2>/dev/null || true
  fi
  echo $(( size_mb * 1024 * 1024 )) > "$SYS/disksize"
  mkswap "$DEV" >/dev/null
  swapon -p "$prio" "$DEV"
  msg "zram 已启用：${size_mb} MB / ${actual} / 优先级 ${prio}"
}

do_stop() {
  if [ -d "$SYS" ]; then
    if grep -qE "^${DEV}[[:space:]]" /proc/swaps 2>/dev/null; then
      swapoff "$DEV" 2>/dev/null || warn "swapoff $DEV 失败"
    fi
    if [ -w "$SYS/reset" ]; then
      echo 1 > "$SYS/reset" 2>/dev/null || true
    fi
  fi
}

do_status() {
  echo "────── zram-setup 状态 ──────"
  if [ -r "$CONF" ]; then
    echo "[配置] $CONF"
    sed 's/^/  /' "$CONF"
  else
    echo "[配置] 未安装（找不到 $CONF）"
  fi
  echo
  echo "[内存]"
  awk '/^(MemTotal|MemAvailable):/ { printf "  %s %s %s\n", $1, $2, $3 }' /proc/meminfo
  echo
  echo "[zram 设备]"
  if [ -d "$SYS" ]; then
    echo "  disksize = $(( $(cat "$SYS/disksize" 2>/dev/null || echo 0) / 1048576 )) MB"
    echo "  压缩算法 = $(cat "$SYS/compression_algorithm" 2>/dev/null || cat "$SYS/comp_algorithm" 2>/dev/null || true)"
    if [ -r "$SYS/mm_stat" ]; then
      awk '{ printf "  原始数据 %.1f MB → 压缩后 %.1f MB（%.1f 倍）\n", $1/1048576, $2/1048576, ($2 ? $1/$2 : 0) }' "$SYS/mm_stat"
    fi
  else
    echo "  $SYS 不存在"
  fi
  echo
  echo "[swap]"
  swapon --show 2>/dev/null || cat /proc/swaps
  echo
  echo "[sysctl]"
  if command -v sysctl >/dev/null 2>&1; then
    sysctl vm.swappiness vm.page-cluster 2>/dev/null || true
  else
    echo "  vm.swappiness = $(cat /proc/sys/vm/swappiness 2>/dev/null || echo '?')"
    echo "  vm.page-cluster = $(cat /proc/sys/vm/page-cluster 2>/dev/null || echo '?')"
  fi
  echo
  echo "[服务]"
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    printf '  enabled: %s\n' "$(systemctl is-enabled zram-setup.service 2>/dev/null || true)"
    printf '  active:  %s\n' "$(systemctl is-active zram-setup.service 2>/dev/null || true)"
  else
    echo "  systemd 不可用"
  fi
}

write_conf() {
  cat > "$CONF" <<EOF
# zram-setup 配置文件（由 zram-setup.sh 生成）
ZRAM_SIZE_MB=$1
ZRAM_ALGO=$2
ZRAM_PRIORITY=$3
EOF
  chmod 644 "$CONF"
}

write_sysctl() {
  mkdir -p "$(dirname "$SYSCTL_CONF")"
  cat > "$SYSCTL_CONF" <<'EOF'
# Created by zram-setup.sh — prefer compressed swap
vm.swappiness = 100
vm.page-cluster = 0
EOF
  chmod 644 "$SYSCTL_CONF"
  if command -v sysctl >/dev/null 2>&1; then
    sysctl -p "$SYSCTL_CONF" >/dev/null 2>&1 || true
  fi
}

install_runtime() {
  mkdir -p "$(dirname "$BIN")"
  local src=${BASH_SOURCE[0]:-}
  if [ -n "$src" ] && [ -f "$src" ] && install -m 0755 "$src" "$BIN" 2>/dev/null; then
    return 0
  fi

  # 通过 curl | bash 运行时没有脚本文件可复制，写一个精简版运行时
  cat > "$BIN" <<'RUNTIME'
#!/bin/sh
# zram-setup runtime (generated by zram-setup.sh install)
CONF=/etc/zram-setup.conf
SYS=/sys/block/zram0
DEV=/dev/zram0

load_conf() {
  ZRAM_SIZE_MB=0; ZRAM_ALGO=zstd; ZRAM_PRIORITY=100
  [ -r "$CONF" ] && . "$CONF"
}

case "${1:-start}" in
  start)
    load_conf
    [ -d "$SYS" ] || { command -v modprobe >/dev/null 2>&1 && modprobe zram; }
    [ -d "$SYS" ] || exit 1
    # 先把已有的 zram swap 关掉并重置设备，这样重复运行 / 改大小都能生效
    if grep -qE "^$DEV[[:space:]]" /proc/swaps 2>/dev/null; then swapoff "$DEV" 2>/dev/null || true; fi
    if [ "$(cat "$SYS/disksize" 2>/dev/null || echo 0)" != "0" ]; then echo 1 > "$SYS/reset" 2>/dev/null || true; fi
    echo "$ZRAM_ALGO" > "$SYS/compression_algorithm" 2>/dev/null || echo "$ZRAM_ALGO" > "$SYS/comp_algorithm" 2>/dev/null || true
    echo $(( ZRAM_SIZE_MB * 1024 * 1024 )) > "$SYS/disksize"
    mkswap "$DEV" >/dev/null
    swapon -p "$ZRAM_PRIORITY" "$DEV"
    ;;
  stop)
    if grep -qE "^$DEV[[:space:]]" /proc/swaps 2>/dev/null; then swapoff "$DEV" || true; fi
    [ -w "$SYS/reset" ] && echo 1 > "$SYS/reset" 2>/dev/null || true
    ;;
  *) echo "usage: $0 {start|stop}" >&2; exit 1 ;;
esac
RUNTIME
  chmod 0755 "$BIN"
}

write_unit() {
  cat > "$UNIT" <<EOF
[Unit]
Description=zram compressed swap (zram-setup)
After=local-fs.target
Before=swap.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$BIN start
ExecStop=$BIN stop

[Install]
WantedBy=multi-user.target
EOF
}

cmd_install() {
  local size_arg="" algo=zstd prio=100
  while [ $# -gt 0 ]; do
    case "$1" in
      --size)     [ $# -ge 2 ] || die "--size 需要一个值"; size_arg=$2; shift 2 ;;
      --size=*)   size_arg=${1#*=}; shift ;;
      --algo)     [ $# -ge 2 ] || die "--algo 需要一个值"; algo=$2; shift 2 ;;
      --algo=*)   algo=${1#*=}; shift ;;
      --priority) [ $# -ge 2 ] || die "--priority 需要一个值"; prio=$2; shift 2 ;;
      --priority=*) prio=${1#*=}; shift ;;
      -h|--help)  usage; exit 0 ;;
      *) die "未知参数：$1（--help 查看用法）" ;;
    esac
  done
  require_root

  # 没带 --size 时，若有可用的终端就提示用户输入（直接回车用默认值）。
  # 用 /dev/tty 而不是 stdin：curl | bash 时 stdin 是脚本本身，不能用来读输入。
  if [ -z "$size_arg" ] && [ -r /dev/tty ] && [ -w /dev/tty ] && [ -t 1 ]; then
    local def_mb ans=""
    def_mb=$(default_size_mb)
    printf 'zram 大小 [默认 %s MB，回车接受；支持 512M / 2G / 50%%]: ' "$def_mb" > /dev/tty
    read -r ans < /dev/tty || ans=""
    [ -n "$ans" ] && size_arg=$ans
  fi

  local size_mb
  [ "$(mem_total_mb)" -gt 0 ] || die "无法读取 /proc/meminfo"
  if [ -n "$size_arg" ]; then
    size_mb=$(to_mb "$size_arg")
  else
    size_mb=$(default_size_mb)
  fi
  [ "$size_mb" -gt 0 ] 2>/dev/null || die "无效的 zram 大小：$size_arg"
  [ "$size_mb" -le 4096 ] || warn "zram 大小 ${size_mb} MB 超过 4G，请确认物理内存足够。"
  [[ "$prio" =~ ^-?[0-9]+$ ]] || die "无效的优先级：$prio"

  echo "即将配置 zram：大小 ${size_mb} MB，算法 ${algo}，优先级 ${prio}（已存在会先关闭并重建）"
  write_conf "$size_mb" "$algo" "$prio"
  install_runtime
  write_sysctl

  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    write_unit
    systemctl daemon-reload
    systemctl enable zram-setup.service >/dev/null
    systemctl restart zram-setup.service
    msg "已设置开机自启：systemd 服务 zram-setup.service"
  else
    do_start
    warn "未检测到 systemd：已立即启用，但请手动把 '$BIN start' 加入开机启动。"
  fi
  msg "完成。查看状态：sudo $BIN status"
}

cmd_uninstall() {
  require_root
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl disable --now zram-setup.service 2>/dev/null || true
  fi
  do_stop
  rm -f "$UNIT" "$CONF" "$SYSCTL_CONF" "$BIN"
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    systemctl daemon-reload 2>/dev/null || true
  fi
  msg "zram-setup 已卸载。"
}

if [ $# -eq 0 ]; then
  cmd_install
else
  case "$1" in
    install)   shift; cmd_install "$@" ;;
    status)    do_status ;;
    uninstall) cmd_uninstall ;;
    start)     do_start ;;
    stop)      do_stop ;;
    -h|--help) usage ;;
    --*)       cmd_install "$@" ;;
    *)         die "未知命令：$1（--help 查看用法）" ;;
  esac
fi
