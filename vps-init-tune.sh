#!/usr/bin/env bash
# ==============================================================================
# Script Name: vps-init-tune.sh
# Description: Debian/Ubuntu VPS 基础性能与跨境/代理高并发内核调优初始化脚本
# Features:    1GB Swap (兼容 Btrfs) / Journald 限额 / BBR+FQ 安全热切换 /
#              TCP 跨境细节与 UDP 缓冲兜底 / 51200 全链路文件句柄
# ==============================================================================

set -euo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

ensure_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "错误：请使用 root 权限运行此脚本 (例如: sudo ./vps-init-tune.sh)。" >&2
        exit 1
    fi
}

ensure_swap_fstab() {
    if grep -qE "^/swapfile[[:space:]]+" /etc/fstab 2>/dev/null; then
        return 0
    fi
    if [ -s /etc/fstab ] && [ -n "$(tail -c 1 /etc/fstab)" ]; then
        echo "" >> /etc/fstab
    fi
    echo "/swapfile none swap sw 0 0" >> /etc/fstab
}

setup_swap() {
    echo "=== 1. 配置 1GB Swap 虚拟内存 ==="

    if swapon --show=NAME --noheadings 2>/dev/null | grep -qxF "/swapfile"; then
        ensure_swap_fstab
        echo "Swap 已处于激活状态，跳过创建。"
        return 0
    fi

    local avail_mb
    avail_mb=$(df -m --output=avail / 2>/dev/null | tail -n 1 | tr -d ' ' || echo 0)
    [[ "$avail_mb" =~ ^[0-9]+$ ]] || avail_mb=0
    if [ "$avail_mb" -lt 1536 ]; then
        echo "警告：根分区可用空间不足 1.5GB（当前 ${avail_mb}MB），跳过 Swap 创建。" >&2
        return 0
    fi

    local cur_size=0
    if [ -f /swapfile ]; then
        cur_size=$(stat -c%s /swapfile 2>/dev/null || echo 0)
        [[ "$cur_size" =~ ^[0-9]+$ ]] || cur_size=0
    fi

    if [ ! -f /swapfile ] || [ "$cur_size" -lt 1073741824 ]; then
        rm -f /swapfile
        if [ "$(stat -f -c %T / 2>/dev/null || true)" = "btrfs" ]; then
            truncate -s 0 /swapfile
            chattr +C /swapfile 2>/dev/null || true
        fi
        dd if=/dev/zero of=/swapfile bs=1M count=1024 status=none
    fi

    chmod 600 /swapfile
    mkswap /swapfile > /dev/null

    if ! swapon /swapfile 2>/dev/null; then
        echo "警告：当前环境不支持挂载 Swap（可能为容器虚拟化），已清理残留文件。" >&2
        rm -f /swapfile
        return 0
    fi

    ensure_swap_fstab
}

setup_journald() {
    echo "=== 2. 限制 systemd 日志配额 ==="

    if [ ! -d /run/systemd/system ]; then
        echo "警告：未检测到运行中的 systemd，跳过 journald 日志限额配置。" >&2
        return 0
    fi

    mkdir -p /etc/systemd/journald.conf.d
    cat << "CONF" > /etc/systemd/journald.conf.d/99-custom.conf
[Journal]
SystemMaxUse=100M
RuntimeMaxUse=50M
CONF
    systemctl restart systemd-journald
    journalctl --vacuum-size=100M > /dev/null 2>&1 || true
}

write_bbr_config() {
    if ! grep -qw "bbr" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        echo "警告：当前内核不支持 BBR，已跳过 BBR 参数写入。" >&2
        return 0
    fi
    cat << "CONF"
# 拥塞控制与队列管理
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

CONF
}

calc_buf_limit() {
    local proc_file="$1"
    local target=16777216
    local mem_kb cap cur

    mem_kb=$(awk '/^MemTotal/{print $2; exit}' /proc/meminfo 2>/dev/null || echo 0)
    [[ "$mem_kb" =~ ^[0-9]+$ ]] || mem_kb=0
    cap=$(( mem_kb * 128 ))
    if [ "$cap" -gt 0 ] && [ "$cap" -lt "$target" ]; then
        target="$cap"
    fi

    cur=$(cat "$proc_file" 2>/dev/null || echo 0)
    [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
    if [ "$cur" -gt "$target" ]; then
        echo "$cur"
        return 0
    fi

    echo "$target"
}

apply_fq_now() {
    if [ "$(sysctl -n net.core.default_qdisc 2>/dev/null || true)" != "fq" ]; then
        return 0
    fi

    if ! command -v tc >/dev/null 2>&1; then
        echo "提示：未安装 tc (iproute2)，网卡 fq 队列将在重启后生效。" >&2
        return 0
    fi

    local d dev qinfo
    for d in /sys/class/net/*; do
        [ -e "$d" ] || continue
        dev=${d##*/}
        [ "$dev" = "lo" ] && continue
        [ -d "$d/bridge" ] && continue
        [ -e "$d/tun_flags" ] && continue
        [ -e "$d/device" ] || [[ "$dev" == eth* || "$dev" == en* ]] || continue

        qinfo=$(tc qdisc show dev "$dev" 2>/dev/null || true)
        if grep -qE '^qdisc fq[[:space:]]' <<< "$qinfo"; then
            echo "网卡 $dev 已处于 fq 队列状态，跳过热切换。"
            continue
        fi

        if grep -qE '^qdisc mq[[:space:]].*[[:space:]]root' <<< "$qinfo"; then
            if tc qdisc replace dev "$dev" root mq 2>/dev/null; then
                echo "已刷新多队列网卡 $dev (mq -> 子队列 fq)。"
                continue
            fi
            echo "提示：多队列网卡 $dev 刷新失败，fq 队列将在重启后生效。" >&2
            continue
        fi

        if tc qdisc replace dev "$dev" root fq 2>/dev/null; then
            echo "已热切换网卡 $dev 队列为 fq。"
            continue
        fi
        echo "提示：网卡 $dev 热切换 fq 失败，将在重启后生效。" >&2
    done
    return 0
}

check_tcp_anomalies() {
    local ts sack
    ts=$(cat /proc/sys/net/ipv4/tcp_timestamps 2>/dev/null || echo 1)
    sack=$(cat /proc/sys/net/ipv4/tcp_sack 2>/dev/null || echo 1)

    if [ "$ts" = "0" ]; then
        echo "警告：检测到 net.ipv4.tcp_timestamps=0，会影响 BBR 的 RTT 测量与 PAWS，建议改回 1。" >&2
    fi
    if [ "$sack" = "0" ]; then
        echo "警告：检测到 net.ipv4.tcp_sack=0，跨境丢包时无法选择性重传会明显降速，建议改回 1。" >&2
    fi
}

setup_sysctl() {
    echo "=== 3. 优化内核参数 (BBR / Swappiness / 跨境代理网络) ==="

    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true
    mkdir -p /etc/sysctl.d
    rm -f /etc/sysctl.d/99-custom-tuning.conf

    local rmem_max wmem_max
    rmem_max=$(calc_buf_limit /proc/sys/net/core/rmem_max)
    wmem_max=$(calc_buf_limit /proc/sys/net/core/wmem_max)

    {
        write_bbr_config
        cat << "CONF"
# 虚拟内存换页偏好
vm.swappiness = 10

# 系统全局句柄与并发连接队列（命名为 99-zzz 确保优先级高于 99-sysctl.conf）
# 临时端口上限设为 60999，保留 61000-65535 为高位服务/SSH 监听安全区
fs.file-max = 524288
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.ip_local_port_range = 10240 60999

# 跨境与代理流量 TCP 细节优化（防 Bufferbloat / 防 MTU 黑洞 / 防空闲慢启动）
net.ipv4.tcp_notsent_lowat = 131072
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_slow_start_after_idle = 0

# 内核收发缓冲上限兜底（只升不降，封顶物理内存 1/8，兼顾 TCP 与 UDP/QUIC 代理）
CONF
        echo "net.core.rmem_max = ${rmem_max}"
        echo "net.core.wmem_max = ${wmem_max}"
    } > /etc/sysctl.d/99-zzz-custom-tuning.conf

    sysctl -p /etc/sysctl.d/99-zzz-custom-tuning.conf > /dev/null \
        || echo "警告：部分内核参数未能生效，请检查容器权限或内核版本。" >&2

    apply_fq_now
    check_tcp_anomalies
}

setup_limits() {
    echo "=== 4. 配置会话与用户级句柄限制 (limits & PAM) ==="

    mkdir -p /etc/security/limits.d
    cat << "CONF" > /etc/security/limits.d/99-nofile.conf
* soft nofile 51200
* hard nofile 51200
root soft nofile 51200
root hard nofile 51200
CONF

    local pam_file
    for pam_file in /etc/pam.d/common-session /etc/pam.d/common-session-noninteractive; do
        [ -f "$pam_file" ] || continue
        grep -qE "^session[[:space:]]+(required|optional)[[:space:]]+pam_limits\.so" "$pam_file" \
            || echo "session required pam_limits.so" >> "$pam_file"
    done

    if [ -f /etc/pam.d/sshd ]; then
        sed -i -E 's/^#[[:space:]]*(session[[:space:]]+required[[:space:]]+pam_limits\.so)/\1/' /etc/pam.d/sshd
    fi

    if command -v sshd >/dev/null 2>&1 && sshd -T 2>/dev/null | grep -qx "usepam no"; then
        echo "警告：检测到 SSH 实际配置 UsePAM 为 no，SSH 登录可能无法应用 limits.d 限制。" >&2
    fi
}

setup_systemd_limits() {
    echo "=== 5. 配置 systemd 全局守护进程句柄 ==="

    if [ ! -d /run/systemd/system ]; then
        echo "警告：未检测到运行中的 systemd，跳过 DefaultLimitNOFILE 配置。" >&2
        return 0
    fi

    mkdir -p /etc/systemd/system.conf.d /etc/systemd/user.conf.d
    cat << "CONF" > /etc/systemd/system.conf.d/99-nofile.conf
[Manager]
DefaultLimitNOFILE=51200
CONF
    cat << "CONF" > /etc/systemd/user.conf.d/99-nofile.conf
[Manager]
DefaultLimitNOFILE=51200
CONF
    systemctl daemon-reexec
}

main() {
    ensure_root
    setup_swap
    setup_journald
    setup_sysctl
    setup_limits
    setup_systemd_limits
    echo "=== 初始化完成！请重新登录 SSH 并重启业务服务以应用新的句柄限制 ==="
}

main "$@"