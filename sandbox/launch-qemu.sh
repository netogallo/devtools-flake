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
  # option rewrites the host uid owning the launch directory to the
  # VM user's uid, so that combined with virtiofsd's uid translation
  # (the VM runs as root) the workspace appears owned by the VM's
  # user inside the VM and writes are stored on the host as the
  # launching user.
  # The mount is created as root so that the VM (also root) can
  # traverse it; a trap unmounts it on exit.
  #
  # bindfs, fusermount and mountpoint are store paths from nixpkgs
  # (see sandbox/setup-qemu.nix), so they are always available
  # regardless of what is installed on the host. This mirrors the
  # systemd-nspawn launch path (see sandbox/launch.sh), which solves
  # the same uid-remapping problem for bind mounts.
  host_uid=$(stat -c %u .)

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
  # Todo: also map the mapped container group to the user's group
  # (see the matching todo in sandbox/launch.sh).
  sudo ${bindfs} --map="$host_uid/${vm-user-uid}" "$PWD" "${container-workspace-dir}"

  trap 'sudo ${fusermount} -u "${container-workspace-dir}" 2>/dev/null || true' EXIT

  # Do not 'exec' the VM: the EXIT trap above must run after the VM
  # shuts down to unmount the bindfs workspace. The VM is run as root
  # so that virtiofsd can honor the VM user's uid against the
  # bindfs-mounted workspace.
  log_info "Spawning the VM ${run-nixos-vm}"

  # The VM volume (the qcow2 disk image) is pinned under the stable
  # configuration path through 'virtualisation.diskImage' in
  # sandbox/setup-qemu.nix, so it is created alongside the rest of the
  # instance's persistent state regardless of the directory this script
  # is launched from.
  sudo ${run-nixos-vm}
fi
