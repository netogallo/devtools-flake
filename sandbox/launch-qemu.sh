#!${bash}/bin/bash
set -e

usage="
Usage: launch-${sandbox-name} run
       launch-${sandbox-name} (-h | --help)

Modes:
  run                   Boot the QEMU virtual machine.
"

# The mode flags read below, pre-initialized so that they are
# always defined; docopts assigns the real values below.
run=false

# shellcheck disable=SC1091
source ${source-config}
# 'log_info', 'log_warn' and 'log_error' are defined by the
# 'source-config' prelude (see prelude/config-instance.nix).

# Parse the mode flags; docopts turns the usage text into the
# 'run' shell variable.
eval "$(${docopts}/bin/docopts -h "$usage" : "$@")"

if [ "$run" = "true" ]; then
  # The VM keeps the user's home directory outside of the ephemeral
  # root image (under the stable configuration path, see
  # 'container-home-dir') so that it survives re-creating the VM;
  # make sure it exists and is owned by the VM user before booting.
  # The share is mounted at '/home' inside the VM (see
  # 'host-launch-module' in sandbox/setup-qemu.nix), so the user's
  # home is '/home/<user>' on both sides. The directory is shared
  # through virtiofs with the VM running as root, so virtiofsd honors
  # the VM user's uid against the host tree: chowning the host
  # directory to 'vm-user-uid' makes it appear owned by the VM's
  # 'nixos' user inside the VM. The chown is idempotent and only
  # touches the directory itself (files created by the VM are already
  # owned by the VM user's uid through virtiofsd).
  mkdir -p "${container-home-dir}/${user-name}"
  sudo chown ${vm-user-uid}:${vm-user-gid} "${container-home-dir}/${user-name}"

  # The workspace is exposed to the VM through a bindfs mount at
  # 'container-workspace-dir' (then shared into the VM as
  # 'workspace-root' through a virtiofs mount declared in the VM
  # configuration, see sandbox/setup-qemu.nix). bindfs' '--map'
  # option rewrites the host uid and gid owning the launch directory
  # to the VM user's uid and gid, so that combined with virtiofsd's
  # uid translation (the VM runs as root) the workspace appears owned
  # by the VM's user inside the VM and writes are stored on the host
  # as the launching user.
  # The mount is created as root so that the VM (also root) can
  # traverse it; a trap unmounts it on exit.
  #
  # bindfs, fusermount and mountpoint are store paths from nixpkgs
  # (see sandbox/setup-qemu.nix), so they are always available
  # regardless of what is installed on the host. This mirrors the
  # systemd-nspawn launch path (see sandbox/launch.sh), which solves
  # the same uid/gid-remapping problem for bind mounts. The '--map'
  # option takes a colon-separated list of 'from/to' pairs; group
  # mappings must be prefixed with '@' (bindfs distinguishes users
  # from groups that way), so the gid mapping is passed as
  # '@<host_gid>/@<vm_gid>'.
  host_uid=$(stat -c %u .)
  host_gid=$(stat -c %g .)

  # If a previous launch left the workspace mounted (for example the
  # script was re-run after the VM exited without the EXIT trap
  # firing, or the process was killed), the bindfs mount at
  # 'container-workspace-dir' would already be present. A second
  # 'bindfs' call on the same mountpoint fails with EBUSY, so unmount
  # any stale mount first. The check is best-effort.
  if ${mountpoint} -q "${container-workspace-dir}" 2>/dev/null; then
    sudo ${fusermount} -u "${container-workspace-dir}" 2>/dev/null || true
  fi

  mkdir -p "${container-workspace-dir}"

  # Map both the host uid to the VM user's uid and the host gid to the
  # VM user's gid so that the workspace appears owned by the VM's user
  # and group inside the VM, mirroring the nspawn launch path.
  sudo ${bindfs} --map="$host_uid/${vm-user-uid}:@$host_gid/@${vm-user-gid}" "$PWD" "${container-workspace-dir}"

  # --- Host-side networking for the VM ---
  #
  # qemu-vm.nix's default SLiRP networking is replaced with a tap
  # interface attached to the 'br<vlan>' bridge (see
  # 'virtualisation.qemu.networkingOptions' in sandbox/setup-qemu.nix).
  # The bridge, the tap, the forwarding/masquerading rules and the
  # port-forwarding DNAT rules are set up here before the VM boots and
  # torn down on exit. Everything runs as root (the VM itself is run
  # as root below) so the tap can be opened and the firewall modified.
  #
  # 'ensure_rule'/'remove_rule' idempotently add or remove an iptables
  # rule, mirroring 'sandbox/setup.sh' used by the nspawn path.
  ensure_rule() {
    if ! sudo ${iptables} -C "$@" >/dev/null 2>&1; then
      sudo ${iptables} -I "$@"
    fi
  }
  remove_rule() {
    if sudo ${iptables} -C "$@" >/dev/null 2>&1; then
      sudo ${iptables} -D "$@"
    fi
  }

  # Create the bridge for the vlan if it does not exist yet, assign it
  # the gateway address ('.254') and bring it up. The bridge is shared
  # across VMs on the same vlan, so it is created idempotently and only
  # removed on teardown if no taps are left attached to it.
  if ! sudo ${ip} link show ${bridge} >/dev/null 2>&1; then
    sudo ${ip} link add ${bridge} type bridge
  fi
  sudo ${ip} addr add ${bridge-ip}/24 dev ${bridge} 2>/dev/null || true
  sudo ${ip} link set ${bridge} up

  # Create the tap the VM is attached through (if a previous launch
  # left it in place, reuse it) and attach it to the bridge. QEMU opens
  # the existing tap directly thanks to 'script=no,downscript=no' in the
  # netdev options.
  if ! sudo ${ip} tuntap add dev ${tap-iface} mode tap 2>/dev/null; then
    : # tap already exists; reuse it
  fi
  sudo ${ip} link set ${tap-iface} master ${bridge} 2>/dev/null || true
  sudo ${ip} link set ${tap-iface} up

  # Enable ip forwarding so the bridge can act as the VM's gateway.
  sudo ${sysctl} -w net.ipv4.ip_forward=1 >/dev/null

  # Let the VM's traffic leave through the host's interfaces, let the
  # replies come back in, and masquerade the subnet so replies find
  # their way back through the host. 'FORWARD -o ${bridge} -j ACCEPT'
  # additionally allows new inbound connections to the VM, which is
  # what the port-forwarding DNAT rules below rely on.
  ensure_rule FORWARD -i ${bridge} -j ACCEPT
  ensure_rule FORWARD -o ${bridge} -j ACCEPT
  ensure_rule FORWARD -o ${bridge} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  ensure_rule POSTROUTING -t nat -s ${ipv4-subnet} ! -o ${bridge} -j MASQUERADE

  # Install the port-forwarding DNAT rules (built in
  # 'sandbox/setup-qemu.nix' from 'sandbox.port-forwarding'). The whole
  # per-instance table is replaced so re-runs do not accumulate rules.
  sudo ${nft} delete table ${nft-table} 2>/dev/null || true
  sudo ${nft} -f - <<'NFT_RULESET' || true
${nft-forward-ruleset}
NFT_RULESET

  # Teardown runs on exit, after the VM has shut down: unmount the
  # bindfs workspace, remove the firewall rules, delete the tap and, if
  # it was the last port on the bridge, delete the bridge too. Each step
  # is best-effort so a partial setup still cleans up cleanly.
  cleanup() {
    sudo ${fusermount} -u "${container-workspace-dir}" 2>/dev/null || true
    sudo ${nft} delete table ${nft-table} 2>/dev/null || true
    remove_rule FORWARD -i ${bridge} -j ACCEPT
    remove_rule FORWARD -o ${bridge} -j ACCEPT
    remove_rule FORWARD -o ${bridge} -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    remove_rule POSTROUTING -t nat -s ${ipv4-subnet} ! -o ${bridge} -j MASQUERADE
    sudo ${ip} link set ${tap-iface} down 2>/dev/null || true
    sudo ${ip} tuntap del dev ${tap-iface} mode tap 2>/dev/null || true
    # Remove the bridge only if no other interface is still attached to
    # it (another VM on the same vlan may still be running). 'ip link
    # show master' prints nothing when the bridge has no ports left.
    if sudo ${ip} link show master ${bridge} 2>/dev/null | grep -q .; then
      :
    else
      sudo ${ip} link set ${bridge} down 2>/dev/null || true
      sudo ${ip} link del ${bridge} 2>/dev/null || true
    fi
  }
  trap cleanup EXIT

  # Do not 'exec' the VM: the EXIT trap above must run after the VM
  # shuts down to tear down the network and unmount the bindfs
  # workspace. The VM is run as root so that virtiofsd can honor the VM
  # user's uid against the bindfs-mounted workspace.
  log_info "Spawning the VM ${run-nixos-vm}"

  # The VM volume (the qcow2 disk image) is pinned under the stable
  # configuration path through 'virtualisation.diskImage' in
  # sandbox/setup-qemu.nix, so it is created alongside the rest of the
  # instance's persistent state regardless of the directory this script
  # is launched from.
  sudo ${run-nixos-vm}
fi
