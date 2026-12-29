#!/bin/bash
# Standalone Linux TCP tuning. The first successful install owns the rollback snapshot.
set -euo pipefail
umask 077
PATH=/usr/sbin:/usr/bin:/sbin:/bin

state=/var/lib/fkgfw-bbr
conf=/etc/sysctl.d/99-fkgfw-bbr.conf
modules=/etc/modules-load.d/99-fkgfw-bbr.conf
cc=net.ipv4.tcp_congestion_control
queue=net.core.default_qdisc

default_device() {
    { ip -4 route show default || true; ip -6 route show default || true; } |
        awk '/^default / && !found {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);found=1;break}}'
}

status() {
    local dev
    sysctl "$cc" "$queue" net.ipv4.tcp_available_congestion_control
    if [[ -f $conf ]]; then echo "项目配置：$conf"; else echo '无本项目的持久化配置。'; fi
    if command -v ip >/dev/null && command -v tc >/dev/null; then
        dev=$(default_device)
        if [[ -n $dev ]]; then tc qdisc show dev "$dev"; fi
    fi
}

# Only touch anonymous kernel defaults. Explicit handles, filters and mixed
# queue trees may belong to the administrator or a traffic shaping service.
stock_tree() {
    local dev=$1 kind=$2 tree filters
    tree=$(tc qdisc show dev "$dev") || return 1
    filters=$(tc filter show dev "$dev" root) || return 1
    [[ -z $filters ]] || return 1
    awk -v kind="$kind" '
        $1!="qdisc" || $3!="0:" {bad=1}
        $4=="root" && $2=="mq" {mq++; next}
        $2==kind && $4=="root" {single++; next}
        $2==kind && $4=="parent" && $5~/^:[0-9a-f]+$/ {leaf++; next}
        {bad=1}
        END {
            if (bad) exit 1
            if (mq==1 && leaf && !single) print "mq"
            else if (single==1 && !mq && !leaf) print kind
            else exit 1
        }' <<< "$tree"
}

# mq creates its children using the current default_qdisc.
replace_tree() {
    local dev=$1 root=$2 kind=$3
    if [[ $root == mq ]]; then
        tc qdisc replace dev "$dev" root handle 1: mq || return 1
    else
        tc qdisc replace dev "$dev" root "$kind" || return 1
    fi
    tc qdisc show dev "$dev" | awk -v kind="$kind" '
        $2=="mq" && $4=="root" {next}
        $2!=kind {bad=1}
        $2==kind {ok=1}
        END {exit (bad || !ok)}'
}

rollback() {
    local dev root old file
    if [[ ! -f $state/original ]]; then echo '没有可回退的 BBR 配置。'; return 0; fi
    for file in "$conf" "$modules"; do
        if [[ -e $file ]] && ! cmp -s "$file" "$state/$(basename "$(dirname "$file")")"; then
            echo "配置已被修改，停止回退：$file" >&2
            return 1
        fi
    done
    if [[ -f $state/applied && $(sysctl -n "$cc") != bbr ]]; then
        echo '拥塞控制已被修改，停止回退。' >&2
        return 1
    fi
    if [[ -f $state/applied && -f $state/active-tree ]]; then
        read -r dev root old < "$state/tree" || return 1
        local filters
        filters=$(tc filter show dev "$dev" root) || return 1
        # A reboot recreates kernel-managed queues with anonymous handles.
        if [[ -n $filters || $(sysctl -n "$queue") != fq ]] ||
           { ! tc qdisc show dev "$dev" | cmp -s - "$state/active-tree" &&
             ! stock_tree "$dev" fq >/dev/null; }; then
            echo '队列已变化，停止回退，请先核对网卡配置。' >&2
            return 1
        fi
    fi
    if [[ -f $state/started ]]; then
        local key eq value
        while read -r key eq value; do
            [[ $eq == = ]] || return 1
            if [[ $(sysctl -n "$key") != "$value" ]]; then
                sysctl -w "$key=$value" || return 1
            fi
        done < "$state/original"
    fi
    if [[ -f $state/tree ]]; then
        read -r dev root old < "$state/tree" || return 1
        replace_tree "$dev" "$root" "$old" || return 1
    fi
    rm -f "$conf" "$modules" || return 1
    rm -f "$state"/{original,tree,active-tree,started,applied,sysctl.d,modules-load.d} || return 1
    rmdir "$state" || return 1
    echo '已恢复原 TCP 参数和队列类型。'
}

on_failure() {
    trap - EXIT
    echo '启用 BBR 失败，正在回退。' >&2
    rollback || echo "回退未完成，请检查 $state。" >&2
    exit 1
}

enable_bbr() {
    local old dev='' root='' file original
    if [[ -d $state ]]; then
        if [[ -f $state/applied ]] && cmp -s "$state/sysctl.d" "$conf" && cmp -s "$state/modules-load.d" "$modules" &&
           [[ $(sysctl -n "$cc") == bbr ]] &&
           { [[ ! -f $state/tree ]] || [[ $(sysctl -n "$queue") == fq ]]; }; then
            echo 'BBR 已启用，保留首次备份。'
            return 0
        fi
        echo "现有 BBR 配置不一致，请先检查 $state 和 --status。" >&2
        return 1
    fi
    for file in "$conf" "$modules"; do
        if [[ -e $file || -L $file ]]; then echo "保留已有文件：$file" >&2; return 1; fi
    done
    if ! grep -qw bbr <<< "$(sysctl -n net.ipv4.tcp_available_congestion_control)"; then
        modprobe tcp_bbr || { echo '内核无法加载 tcp_bbr。' >&2; return 1; }
        grep -qw bbr <<< "$(sysctl -n net.ipv4.tcp_available_congestion_control)"
    fi
    old=$(sysctl -n "$queue")
    if [[ $old == fq_codel || $old == pfifo_fast ]]; then
        if command -v ip >/dev/null && command -v tc >/dev/null; then
            dev=$(default_device)
            if [[ -n $dev ]]; then root=$(stock_tree "$dev" "$old") || root=''; fi
        fi
        if [[ -z $root ]]; then echo '无法确认是默认队列，保留现有队列，仅启用 BBR。' >&2; fi
    elif [[ $old != fq ]]; then
        echo "保留自定义队列 $old，仅启用 BBR。" >&2
    fi

    original=$(sysctl "$cc")
    (umask 022; mkdir -p "$(dirname "$conf")" "$(dirname "$modules")")
    mkdir "$state"
    echo "$original" > "$state/original"
    trap on_failure EXIT
    trap 'exit 1' HUP INT TERM
    echo "$cc = bbr" > "$state/sysctl.d"
    echo tcp_bbr > "$state/modules-load.d"
    if [[ -n $root ]]; then
        sysctl "$queue" >> "$state/original"
        echo "$queue = fq" >> "$state/sysctl.d"
        echo sch_fq >> "$state/modules-load.d"
    fi
    install -m 0644 "$state/sysctl.d" "$conf"
    install -m 0644 "$state/modules-load.d" "$modules"
    touch "$state/started"
    sysctl -p "$conf"
    [[ $(sysctl -n "$cc") == bbr ]]
    if [[ -n $root ]]; then
        [[ $(sysctl -n "$queue") == fq ]]
        echo "$dev $root $old" > "$state/tree"
        replace_tree "$dev" "$root" fq
        tc qdisc show dev "$dev" > "$state/active-tree"
    fi
    touch "$state/applied"
    trap - EXIT HUP INT TERM
    echo 'BBR 已启用，新 TCP 连接生效。'
}

main() {
    local action=${1:---enable}
    if [[ $# -gt 1 ]]; then action=invalid; fi
    case "$action" in
        -h|--help) echo '用法：sudo bash enable_bbr.sh [--status|--rollback]'; return ;;
        --enable|--status|--rollback) ;;
        *) echo '参数错误，请使用 --help 查看用法。' >&2; return 2 ;;
    esac
    [[ $(uname -s) == Linux ]] || { echo '需要 Linux。' >&2; return 1; }
    if [[ $action == --status ]]; then status; return; fi
    [[ $EUID == 0 ]] || { echo '请以 root 运行。' >&2; return 1; }
    exec 8>/run/fkgfw-bbr.lock
    flock -n 8 || { echo '另一个 BBR 操作正在运行。' >&2; return 1; }
    if [[ $action == --rollback ]]; then rollback; else enable_bbr; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
