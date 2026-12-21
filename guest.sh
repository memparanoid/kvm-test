#!/bin/sh
set -eu
export PATH=/bin
export LC_ALL=C

reply() {
    read -r method path version
    if [ "$method" != GET ] || [ "$version" != "$(printf 'HTTP/1.1\r')" ]; then
        echo "Invalid HTTP request line" >&2
        exit 1
    fi

    while read -r header; do
        [ "$header" = "$(printf '\r')" ] && break
    done

    case "$path" in
        /set/[1-8]) printf '%s' "${path#/set/}" > /identity ;;
        /health) ;;
        *) exit 1 ;;
    esac
    id=$(/bin/busybox cat /identity)
    printf 'HTTP/1.1 200 OK\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' "${#id}" "$id"
}

request() {
    curl --fail-with-body -sS --max-time 20 --unix-socket "$socket" \
        -X "$1" -H 'Content-Type: application/json' -d "$3" "http://localhost/$2"
}

probe() {
    curl -fsS --connect-timeout 1 --max-time 3 "http://192.168.44.2:8000/$1"
}

start() {
    ./bin/ip link set lo up
    ./bin/ip tuntap add dev tap0 mode tap
    ./bin/ip addr add 192.168.44.1/30 dev tap0
    ./bin/ip link set tap0 up
    if [ "$1" = template ]; then
        ./bin/ip -details link show tap0
        echo TAP_OK
    fi

    socket="$PWD/run/fc-$1.sock"
    if [ -n "${HOST_UID:-}" ]; then
        /bin/busybox stat -c "KVM_DEVICE $1 inode=%i mode=%a uid=%u gid=%g" /dev/kvm
        if ! /bin/busybox true 3<>/dev/kvm; then
            echo "KVM_ACCESS $1 refused"
            /bin/busybox id
            exit 1
        fi
        echo "KVM_ACCESS $1 opened"
    fi

    ./bin/firecracker --api-sock "$socket" > "run/fc-$1.log" 2>&1 &
    pid=$!
    until [ -S "$socket" ]; do
        if ! kill -0 "$pid"; then
            /bin/busybox cat "run/fc-$1.log"
            exit 1
        fi
        /bin/busybox sleep 0.02
    done
}

stop() {
    kill -KILL "$pid"
    status=0
    wait "$pid" || status=$?
    [ "$status" -eq 137 ]
}

template() {
    start template
    request PUT machine-config '{"vcpu_count":1,"mem_size_mib":256}'
    request PUT boot-source '{"kernel_image_path":"vmlinux","initrd_path":"micro.cpio.gz","boot_args":"console=ttyS0 reboot=k panic=1 pci=off rdinit=/init"}'
    request PUT network-interfaces/eth0 '{"iface_id":"eth0","host_dev_name":"tap0","guest_mac":"06:00:ac:10:00:02"}'
    request PUT actions '{"action_type":"InstanceStart"}'

    attempts=0
    until [ "$(probe health)" = template ]; do
        attempts=$((attempts+1))
        [ "$attempts" -lt 50 ] || exit 1
        kill -0 "$pid"
        /bin/busybox sleep 0.1
    done
    request PATCH vm '{"state":"Paused"}'
    request PUT snapshot/create '{"snapshot_type":"Full","snapshot_path":"run/state","mem_file_path":"run/memory"}'
    stop
    echo TEMPLATE_SAVED
}

clone() {
    start "$1"
    request PUT snapshot/load '{"snapshot_path":"run/state","mem_backend":{"backend_type":"File","backend_path":"run/memory"},"resume_vm":true}'
    [ "$(probe "set/$1")" = "$1" ]
    /bin/busybox touch "run/ready-$1"
    until [ -e run/check ]; do
        /bin/busybox sleep 0.05
    done
    [ "$(probe health)" = "$1" ]
    echo "CLONE_OK $1"
    stop
}

case "${1:-boot}" in
    reply) reply; exit ;;
    template) template; exit ;;
    clone) clone "$2"; exit ;;
esac

failure() {
    echo PROBE_FAILED
    for log in run/fc-*.log; do
        if [ -f "$log" ]; then
            /bin/busybox tail -20 "$log"
        fi
    done
    if [ "$$" -eq 1 ] && [ "${mode}" = boot ]; then
        /bin/busybox poweroff -f
    fi
}

mode=${1:-boot}
if [ "$mode" = direct ]; then
    /bin/busybox cat /proc/self/uid_map
    read -r inside outside count < /proc/self/uid_map
    [ "$inside" -eq 0 ]
    [ "$outside" -eq "$HOST_UID" ]
    [ "$outside" -gt 0 ]
    [ "$count" -gt 0 ]
    current_net=$(/bin/busybox readlink /proc/self/ns/net)
    [ "$current_net" != "$HOST_NET" ]
    echo PRIVATE_NET_OK
else
    /bin/busybox mount -t devtmpfs devtmpfs /dev
    exec </dev/console >/dev/console 2>&1
    /bin/busybox mount -t proc proc /proc
    /bin/busybox mount -t sysfs sysfs /sys

    if [ -e /inner ]; then
        /bin/ip link set lo up
        /bin/ip addr add 192.168.44.2/30 dev eth0
        /bin/ip link set eth0 up
        printf template > /identity
        exec socat TCP4-LISTEN:8000,reuseaddr,fork 'EXEC:/init reply'
    fi

    echo OUTER_KVM_OK
    while read -r module; do
        /bin/busybox insmod "$module"
    done < /module-list
fi

trap failure EXIT
[ -c /dev/kvm ] || { echo NO_KVM; exit 1; }
[ -c /dev/net/tun ] || { echo NO_TUN; exit 1; }
/bin/busybox free -m

./bin/unshare --net ./init template
pids=
for i in 1 2 3 4 5 6 7 8; do
    (./bin/unshare --net ./init clone "$i" || { /bin/busybox touch run/failed; exit 1; }) &
    pids="$pids $!"
done

round=0
while [ "$round" -lt 600 ]; do
    [ ! -e run/failed ] || exit 1
    set -- run/ready-*
    [ "$#" -eq 8 ] && break
    /bin/busybox sleep 0.05
    round=$((round+1))
done
[ "$#" -eq 8 ] || { echo RESTORE_TIMEOUT; exit 1; }
/bin/busybox free -m
/bin/busybox touch run/check
for pid in $pids; do
    wait "$pid"
done

echo RESTORED_ALL
trap - EXIT
if [ "$mode" = boot ]; then
    /bin/busybox poweroff -f
fi
