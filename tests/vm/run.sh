#!/usr/bin/env bash
set -euo pipefail

fail() {
    echo "error: $*" >&2
    exit 1
}

refresh=false
if [[ ${1-} == --refresh ]]; then
    refresh=true
    shift
fi
[[ $# -le 1 ]] || fail 'Usage: nix run .#test-vm -- [--refresh] [20.04|22.04|24.04|26.04]'
case ${1-24.04} in
20.04)
    release=focal
    date=20250624
    digest=18f2977d77dfea1b74aee14533bd21c34f789139e949c57023b7364894b7e5e9
    ;;
22.04)
    release=jammy
    date=20261216
    digest=9d01286c70ac21a4ba3753e207d972644c4da213d1e71daa26e5544e94a25c91
    ;;
24.04)
    release=noble
    date=20261215
    digest=8b30889c4dd7210ebb9a875fb57ea0a678064afcbeea2c73fc921352dacf8757
    ;;
26.04)
    release=resolute
    date=20261212
    digest=3deac6366b7ab3a2f0c60e96292362ec707ea245c8a5d3cbdff02f5afaa6f1c0
    ;;
*) fail 'Expected Ubuntu 20.04, 22.04, 24.04 or 26.04.' ;;
esac
[[ -r /dev/kvm && -w /dev/kvm ]] || fail 'KVM access required.'
cache="${XDG_CACHE_HOME:-$HOME/.cache}/recall-vm"
mkdir --parents "$cache"
tmp=$(mktemp --directory "$cache/run.XXXXXXXX")
trap 'rm --recursive --force -- "$tmp"' EXIT
share=$tmp/share
mkdir "$share"
cp "${vm_dir:?}/"* "$share/"
cloud-localds --network-config="$share/network-config" "$tmp/seed.img" "$share/cloud-config"

boot() {
    local script=$1 marker=$2 log="$cache/desktop-$release-$1.log" net=user
    cp --remove-destination "$share/$script.sh" "$share/boot.sh"
    [[ $script == prepare ]] || net+=,restrict=on
    echo "Ubuntu $release $script. Console in $log"
    timeout 30m qemu-system-x86_64 -enable-kvm -cpu host -m 4096 -smp 4 \
        -drive "file=$tmp/disk,if=virtio,format=qcow2" \
        -drive "file=$tmp/seed.img,if=virtio,format=raw,readonly=on" \
        -virtfs "local,path=$share,mount_tag=repo,security_model=none,readonly=on" \
        -virtfs local,path=/nix/store,mount_tag=store,security_model=none,readonly=on \
        -nic "$net" -display none -serial stdio >"$log" 2>&1 || fail "VM failed. See $log"
    grep --quiet "$marker" "$log" || fail "Guest failed. See $log"
}

key=$(cat "$share/prepare.sh" "$share/cloud-config" "$share/network-config" | sha256sum)
desktop="$cache/$release-$digest-${key:0:16}.qcow2"
if $refresh || [[ ! -f $desktop ]]; then
    image="${XDG_CACHE_HOME:-$HOME/.cache}/workbench-vm/$digest.img"
    if [[ ! -f $image ]]; then
        image="$tmp/base"
        curl --fail --location --retry 3 --output "$image" \
            "https://cloud-images.ubuntu.com/$release/$date/$release-server-cloudimg-amd64.img"
    fi
    echo "$digest  $image" | sha256sum --check
    # The cached desktop must survive deletion of the source image.
    qemu-img convert -f qcow2 -O qcow2 "$image" "$tmp/disk"
    qemu-img resize -q "$tmp/disk" 16G
    boot prepare RECALL_VM_PREPARED
    mv "$tmp/disk" "$desktop"
fi

printf 'install=%q uninstall=%q settings=%q tmux=%q nix_bin=%q\n' \
    "${install:?}" "${uninstall:?}" "${settings:?}" "${tmux:?}" \
    "$(dirname "$(realpath "$(command -v nix)")")" >"$share/env"
nix-store --query --requisites "$install" "$uninstall" >"$tmp/paths"
xargs nix-store --dump-db <"$tmp/paths" >"$share/db"
qemu-img create -q -f qcow2 -F qcow2 -b "$desktop" "$tmp/disk"
boot test RECALL_VM_PASSED
echo "Ubuntu $release passed"
