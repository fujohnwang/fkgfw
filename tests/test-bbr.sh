#!/bin/bash
# No root, real sysctl writes, or network access.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
bash "$repo/enable_bbr.sh" --help >/dev/null
if bash "$repo/enable_bbr.sh" --invalid; then exit 1; fi

cat > fixture.sh <<'FIXTURE'
source "$repo/enable_bbr.sh"
state=$PWD/state
conf=$PWD/sysctl.d/bbr.conf
modules=$PWD/modules-load.d/bbr.conf
ip() { echo 'default via 192.0.2.1 dev eth0'; }
modprobe() {
    [[ $1 == tcp_bbr && ! -f unsupported ]] || return 1
    echo 'cubic bbr' > available
}
sysctl() {
    local k eq value
    case "$1" in
        -w) echo "${2#*=}" > "${2%%=*}" ;;
        -p)
            while read -r k eq value; do
                [[ $eq == = ]] || return 1
                echo "$value" > "$k"
            done < "$2" ;;
        -n)
            if [[ $2 == net.ipv4.tcp_available_congestion_control ]]; then cat available
            else cat "$2"; fi ;;
        *) echo "$1 = $(cat "$1")" ;;
    esac
}
tc() {
    local kind
    case "$1 $2" in
        'filter show') return 0 ;;
        'qdisc show') cat tree ;;
        'qdisc replace')
            kind=$(cat "$queue")
            if [[ -f fail && $kind == fq ]]; then return 1; fi
            if [[ $6 == handle ]]; then
                printf 'qdisc mq 1: root\nqdisc %s 0: parent 1:1\nqdisc %s 0: parent 1:2\n' "$kind" "$kind" > tree
            else echo "qdisc $6 0: root" > tree; fi ;;
        *) return 1 ;;
    esac
}
"$1"
FIXTURE
export repo
conf_path=sysctl.d/bbr.conf
run() { bash fixture.sh "$1"; }
cc=net.ipv4.tcp_congestion_control
queue=net.core.default_qdisc
echo cubic > "$cc"
echo fq_codel > "$queue"
echo cubic > available
echo 'qdisc fq_codel 0: root' > tree
touch unsupported
if run enable_bbr; then exit 1; fi
[[ ! -e state && $(cat "$cc") == cubic ]]
rm unsupported
run enable_bbr
[[ $(cat "$cc") == bbr && $(cat "$queue") == fq ]]
grep -qx 'qdisc fq 0: root' tree
run status
run enable_bbr
run rollback
[[ $(cat "$cc") == cubic && $(cat "$queue") == fq_codel && ! -e state ]]
run rollback
printf 'qdisc mq 0: root\nqdisc fq_codel 0: parent :1\nqdisc fq_codel 0: parent :2\n' > tree
run enable_bbr
[[ $(grep -c '^qdisc fq ' tree) == 2 ]]
cp tree expected
echo 'qdisc cake 8001: root' > tree
if run rollback; then exit 1; fi
mv expected tree
echo '# manual edit' >> "$conf_path"
if run rollback; then exit 1; fi
cp state/sysctl.d "$conf_path"
run rollback
[[ $(grep -c '^qdisc fq_codel ' tree) == 2 ]]
echo 'qdisc cake 8001: root' > tree
run enable_bbr
[[ $(cat "$cc") == bbr && $(cat "$queue") == fq_codel ]]
run rollback
grep -qx 'qdisc cake 8001: root' tree
echo 'qdisc fq_codel 0: root' > tree
touch fail
if run enable_bbr; then exit 1; fi
[[ $(cat "$cc") == cubic && $(cat "$queue") == fq_codel && ! -e state ]]
[[ ! -e $conf_path && ! -e modules-load.d/bbr.conf ]]

export SCRIPT_DIR=$repo
source "$repo/lib/installer.sh"
SCRIPT_DIR=$PWD
echo 'echo called >> calls' > enable_bbr.sh
installer_bbr off
[[ ! -e calls ]]
installer_bbr auto </dev/null
installer_bbr on
[[ $(wc -l < calls) -eq 2 ]]
echo 'exit 1' > enable_bbr.sh
installer_bbr auto </dev/null
if installer_bbr on; then exit 1; fi
echo 'BBR tests passed.'
