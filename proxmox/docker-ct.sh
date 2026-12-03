#!/bin/bash
# Builds the docker host as an unprivileged LXC container (CT 120 "docker", Debian 13), the
# successor of VM 110 (docker-vm.sh). See README.md here, "Docker host (LXC)".
# The container holds no data of its own: services come from the repo (docker-host and the stack
# areas), data from the four NAS LVs. Proxmox mounts each LV on the host (fstab, by LV path, under
# /srv/docker-ct/<label>) and passes it into the container as an idmapped bind mount: files keep
# their real owners on disk (no uid shift), so VM 110 can mount the same LVs again for a rollback.
# The Intel iGPU render node is shared with the container (Immich, Frigate).
#
# Usage (root on the Proxmox host, from a checkout of this repo):
#   SSH_KEYS=<file> [IP=..] [MAC=..] proxmox/docker-ct.sh create      container, stopped, NAS = empty stand-ins
#   proxmox/docker-ct.sh attach-nas   the real NAS LVs instead of the stand-ins (cutover; VM 110 must be off)
#   proxmox/docker-ct.sh detach-nas   back to the stand-ins, LVs unmounted on the host (rollback)
#   proxmox/docker-ct.sh status
# The stand-ins (/srv/docker-ct-stage/<label>) let the container be built and Docker images be
# pulled while VM 110 still runs on the LVs. Never formats, resizes or deletes an LV.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=proxmox/lib.sh
. "$HERE/lib.sh"

MODE=${1:-status}
CTID=${CTID:-120}
NAME=${NAME:-docker}
IP=${IP:-192.168.0.222/24}
GW=192.168.0.1
MAC=${MAC:-02:00:C0:A8:00:DE}
CORES=${CORES:-4}
MEMORY=${MEMORY:-7168}
SWAP=${SWAP:-2048}
DISK_GB=${DISK_GB:-40}
SSH_KEYS=${SSH_KEYS:-/home/claude/.ssh/vm-authorized_keys}
TEMPLATE=debian-13-standard_13.6-1_amd64.tar.zst
OLD_VMID=110
RENDER=/dev/dri/renderD128
# label:mount point in the container (same as docker-host/setup.sh)
NAS_DISKS=(nas-data:/srv/data nas-backup:/srv/nas/backup nas-dokuman:/srv/nas/dokuman nas-foto:/srv/nas/foto nas-frigate:/srv/frigate)
HOSTDIR=/srv/docker-ct
STAGEDIR=/srv/docker-ct-stage
CONF=/etc/pve/lxc/$CTID.conf

need_root

# The VM must not run on, or even hold, a NAS LV while the host mounts it.
vm_holds_nas() {
  qm status "$OLD_VMID" >/dev/null 2>&1 || return 1
  qm config "$OLD_VMID" | grep -qE '^[a-z]+[0-9]+: /dev/pve/nas-'   # a disk line, not the description
}

# mount entries for the container: idmapped bind mounts from <base>/<label>
mount_entries() {
  local base=$1 d label mnt
  for d in "${NAS_DISKS[@]}"; do
    label=${d%%:*}; mnt=${d#*:}
    echo "lxc.mount.entry: $base/$label ${mnt#/} none bind,create=dir,idmap=container 0 0"
  done
}

set_mounts() {   # set_mounts <base dir>: replaces the container's NAS mount entries
  local base=$1 tmp d
  if [ "$base" = "$STAGEDIR" ]; then   # stand-ins for every disk, also ones added later
    for d in "${NAS_DISKS[@]}"; do
      install -d -m 755 "$STAGEDIR/${d%%:*}"
      echo "${d%%:*}" > "$STAGEDIR/${d%%:*}/.nas-label"
    done
  fi
  tmp=$(mktemp)
  grep -v -e "^lxc.mount.entry: $HOSTDIR/" -e "^lxc.mount.entry: $STAGEDIR/" "$CONF" > "$tmp"
  { cat "$tmp"; mount_entries "$base"; } > "$CONF"
  rm -f "$tmp"
}

ct_running() { pct status "$CTID" 2>/dev/null | grep -q running; }

case "$MODE" in
status)
  pct status "$CTID" 2>/dev/null || echo "CT $CTID: none"
  qm status "$OLD_VMID" 2>/dev/null | sed "s/^/VM $OLD_VMID /" || true
  vm_holds_nas && echo "VM $OLD_VMID holds NAS LVs (scsi1-4)" || echo "VM $OLD_VMID holds no NAS LV"
  grep -E "^lxc.mount.entry" "$CONF" 2>/dev/null || true
  findmnt -rn -o TARGET,SOURCE | grep -E "^$HOSTDIR/" || echo "no NAS LV mounted on the host"
  ;;

create)
  [ -s "$SSH_KEYS" ] || die "SSH_KEYS=$SSH_KEYS is missing or empty (public keys for sercan)"
  [ -c "$RENDER" ] || die "$RENDER not found (iGPU)"
  pct status "$CTID" >/dev/null 2>&1 && die "CT $CTID exists already (pct destroy it by hand if it must go)"
  pveam list local | grep -q "$TEMPLATE" || pveam download local "$TEMPLATE"
  for d in "${NAS_DISKS[@]}"; do
    label=${d%%:*}
    install -d -m 755 "$STAGEDIR/$label"
    echo "$label" > "$STAGEDIR/$label/.nas-label"
  done
  pct create "$CTID" "local:vztmpl/$TEMPLATE" \
    --hostname "$NAME" --tags docker --ostype debian \
    --unprivileged 1 --features nesting=1,keyctl=1 \
    --cores "$CORES" --memory "$MEMORY" --swap "$SWAP" \
    --rootfs "$STORAGE:$DISK_GB" \
    --net0 "name=eth0,bridge=$BRIDGE,hwaddr=$MAC,ip=$IP,gw=$GW,type=veth" \
    --nameserver "$GW" --timezone host \
    --onboot 0 --startup order=1 \
    --description "Built by ha-configs proxmox/docker-ct.sh. NAS LVs as idmapped bind mounts, see proxmox/README.md."
  set_mounts "$STAGEDIR"
  pct start "$CTID"
  sleep 3
  # The render group's gid inside the container decides who may use the iGPU.
  rgid=$(pct exec "$CTID" -- getent group render | cut -d: -f3)
  [ -n "$rgid" ] || die "no render group in CT $CTID"
  pct set "$CTID" --dev0 "$RENDER,gid=$rgid" >/dev/null
  # sercan: local admin with the LDAP uid (10001), so deploys work before LLDAP (which runs in
  # this container) is up; SSSD adds the LDAP groups once the auth area is deployed.
  pct exec "$CTID" -- bash -c '
    set -e
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -q >/dev/null && apt-get install -y -q sudo >/dev/null
    echo LANG=C.UTF-8 > /etc/default/locale   # the template sets en_US.UTF-8 without the locale
    # sshd as a service, as on the VM: the template socket-activates it, and then a reload of
    # ssh.service (auth area, ldap-client) fails with "Cannot bind any address"
    systemctl disable -q --now ssh.socket sshd-unix-local.socket 2>/dev/null || true
    systemctl enable -q ssh.service
    getent group sercan >/dev/null || groupadd -g 10001 sercan
    id sercan >/dev/null 2>&1 || useradd -m -u 10001 -g 10001 -G sudo -s /bin/bash -c Sercan sercan
    echo "sercan ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-sercan && chmod 440 /etc/sudoers.d/90-sercan
    install -d -m 700 -o sercan -g sercan /home/sercan/.ssh'
  pct push "$CTID" "$SSH_KEYS" /home/sercan/.ssh/authorized_keys --user 10001 --group 10001 --perms 600
  pct reboot "$CTID"
  echo "CT $CTID ($NAME) created: ${IP%/*}, MAC $MAC, NAS = stand-ins in $STAGEDIR, onboot 0"
  echo "next: docker-host/deploy.sh deploy (DOCKER_VM=sercan@${IP%/*}), then attach-nas at the cutover"
  ;;

attach-nas)
  pct status "$CTID" >/dev/null 2>&1 || die "CT $CTID does not exist"
  vm_holds_nas && die "VM $OLD_VMID still holds the NAS LVs: stop it and remove scsi1-4 first (README, cutover)"
  ct_running && die "stop CT $CTID first (pct shutdown $CTID)"
  for d in "${NAS_DISKS[@]}"; do
    label=${d%%:*}
    dev=/dev/pve/$label
    [ -b "$dev" ] || die "$dev not found"
    [ "$(blkid -s TYPE -o value "$dev")" = ext4 ] && [ "$(blkid -s LABEL -o value "$dev")" = "$label" ] \
      || die "$dev is not ext4 labelled $label"
    # by LV path, not UUID: a thin snapshot of the LV carries the same filesystem UUID
    line="$dev $HOSTDIR/$label ext4 defaults,discard,nofail,x-systemd.before=pve-guests.service 0 2"
    install -d -m 755 "$HOSTDIR/$label"
    if ! grep -qxF "$line" /etc/fstab; then
      sed -i "\| $HOSTDIR/$label |d" /etc/fstab
      echo "$line" >> /etc/fstab
    fi
  done
  systemctl daemon-reload
  for d in "${NAS_DISKS[@]}"; do
    label=${d%%:*}
    mountpoint -q "$HOSTDIR/$label" || mount "$HOSTDIR/$label"
    [ "$(cat "$HOSTDIR/$label/.nas-label" 2>/dev/null)" = "$label" ] || echo "$label" > "$HOSTDIR/$label/.nas-label"
  done
  set_mounts "$HOSTDIR"
  pct set "$CTID" --onboot 1 >/dev/null
  echo "CT $CTID: real NAS LVs attached, onboot 1; start it with: pct start $CTID"
  ;;

detach-nas)
  ct_running && die "stop CT $CTID first (pct shutdown $CTID)"
  set_mounts "$STAGEDIR"
  pct set "$CTID" --onboot 0 >/dev/null
  for d in "${NAS_DISKS[@]}"; do
    label=${d%%:*}
    mountpoint -q "$HOSTDIR/$label" && umount "$HOSTDIR/$label"
    sed -i "\| $HOSTDIR/$label |d" /etc/fstab
  done
  systemctl daemon-reload
  echo "CT $CTID: NAS LVs detached and unmounted on the host, onboot 0; VM $OLD_VMID may take them back"
  ;;

*) die "usage: $0 status|create|attach-nas|detach-nas" ;;
esac
