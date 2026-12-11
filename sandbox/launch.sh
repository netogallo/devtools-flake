#!${bash}/bin/bash
set -e

usage="
Usage: launch-${sandbox-name} run [--delete]
       launch-${sandbox-name} setup nat activate
       launch-${sandbox-name} setup nat deactivate
       launch-${sandbox-name} (-h | --help)

Modes:
  run                   Boot the nspawn container.
  setup nat activate    Ensure the host is configured to run the
                        container: ip forwarding is active and the
                        firewall forwards the container's traffic
                        between the container's bridge
                        ('${bridge}') and the system's network
                        interfaces.
  setup nat deactivate  Undo the configuration created by
                        'setup activate'.

Options:
  --delete              (run only) Delete the container's root
                        filesystem before booting, so the next boot
                        starts from a clean root. The persistent home
                        directory (kept outside of the root) is
                        preserved.
"

# The mode flags read below, pre-initialized so that they are
# always defined; docopts assigns the real values below.
run=false
setup=false
delete=false

# shellcheck disable=SC1091
source ${source-config}
# 'log_info', 'log_warn' and 'log_error' are defined by the
# 'source-config' prelude (see prelude/config-instance.nix).

# Parse the mode flags; docopts turns the usage text into the
# 'run', 'setup', 'activate', 'deactivate' and 'delete' shell
# variables.
eval "$(${docopts}/bin/docopts -h "$usage" : "$@")"

if [ "$run" = "true" ]; then
  # When '--delete' is set, remove the container's root filesystem
  # before booting so that the next boot starts from a clean root.
  # The persistent home directory (kept outside of the root, see
  # 'container-home-dir') is preserved. Removal requires root as
  # the container's root files are owned by root.
  if [ "$delete" = "true" ]; then
    log_info "Removing the container's root filesystem at '${container-root-dir}'..."
    sudo rm -rf "${container-root-dir}"
  fi

  # The container keeps the user's home directory outside of the
  # root filesystem so that it survives rebuilds; make sure it
  # exists before booting (the home bind mount below would otherwise
  # fail). Because the container runs with '--private-users', the
  # home directory must be owned (on the host) by the container's
  # mapped uid ('private-users-base + user-uid') for the container's
  # user to see it as its own inside the user namespace; chown it
  # accordingly. The chown is idempotent and only touches the
  # directory itself (files created by the container are already
  # owned by the mapped uid).
  mkdir -p "${container-home-dir}"
  sudo chown ${mapped-user-uid}:${mapped-user-gid} "${container-home-dir}"

  # The workspace is exposed to the container through a bindfs mount
  # at 'container-workspace-dir' (then bind-mounted into the container
  # as 'workspace-root' by the nspawn options). bindfs' '--map' option
  # rewrites the host uid and gid owning the launch directory to the
  # container's mapped uid and gid, so that combined with
  # '--private-users' the workspace appears owned by the container's
  # user inside the container. The mount is created as root so that
  # the container's mapped users can traverse it; a trap unmounts it
  # on exit.
  #
  # bindfs, fusermount and mountpoint are store paths from nixpkgs (see
  # sandbox/setup.nix), so they are always available regardless of what
  # is installed on the host. The '--map' option takes a
  # colon-separated list of 'from/to' pairs; group mappings must be
  # prefixed with '@' (bindfs distinguishes users from groups that way),
  # so the gid mapping is passed as '@<host_gid>/@<mapped_gid>'.
  host_uid=$(stat -c %u .)
  host_gid=$(stat -c %g .)

  # If a previous launch left the workspace mounted (for example the
  # script was re-run after the container exited without the EXIT trap
  # firing, or the process was killed), the bindfs mount at
  # 'container-workspace-dir' would already be present. A second
  # 'bindfs' call on the same mountpoint fails with EBUSY, so unmount
  # any stale mount first. The check is best-effort: if the path is not
  # a mountpoint nothing happens, and unmount failures are ignored
  # (the bindfs call below will surface a real error if the mountpoint
  # is still busy for a different reason).
  if ${mountpoint} -q "${container-workspace-dir}" 2>/dev/null; then
    sudo ${fusermount} -u "${container-workspace-dir}" 2>/dev/null || true
  fi

  mkdir -p "${container-workspace-dir}"

  # Map both the host uid to the container's mapped uid and the host
  # gid to the container's mapped gid so that the workspace appears
  # owned by the container's user and group inside the user namespace.
  sudo ${bindfs} --map="$host_uid/${mapped-user-uid}:@$host_gid/@${mapped-user-gid}" "$PWD" "${container-workspace-dir}"

  # --- Host-side networking for the container ---
  #
  # The container is attached to the 'br<vlan>' bridge through a veth
  # pair that systemd-nspawn itself creates when given
  # '--network-bridge=br<vlan>' (see sandbox/setup-nspawn.nix). The
  # bridge, the gateway address, ip forwarding and the
  # forwarding/masquerading rules are set up by the sandbox's setup
  # script (sandbox/setup.sh) before the container boots and torn down
  # again on exit. This replaces the bridge that the upstream
  # 'run-nspawn' helper used to create (and which it created as host
  # root, denying the user-namespaced container any network
  # administration). Everything runs as root (the container is run as
  # root below) so the setup script can create the bridge and modify
  # the firewall.
  #
  # The setup is only performed when 'host-firewall-management' is
  # enabled (the default, see sandbox/config.nix). When it is disabled
  # the launch script assumes the host-side networking is managed
  # externally: it neither creates the bridge nor installs any firewall
  # rule, so the bridge must already exist when the container boots.
  if [ "${host-firewall-management-enable}" = "true" ]; then
    sudo "${setup-app}" nat activate
  fi

  # The container runs inside its own user namespace with
  # '--private-users=<base>:65536'; the container's root (uid 0) maps
  # to the host uid 'private-users-base'. The root filesystem must be
  # owned by that mapped uid on the host so that the container's root
  # can manage it (create /etc, /var, /bin, ...) inside the user
  # namespace. Without this, files created by previous boots appear
  # as owned by 'nobody' inside the namespace and the activation
  # scripts fail with 'Operation not permitted'.
  #
  # systemd-nspawn does not chown the rootfs itself: it treats
  # '--directory=' as a pre-existing directory tree whose ownership
  # is the caller's responsibility (it may be a bind mount or a
  # shared tree, and recursively chowning would be expensive and
  # potentially destructive). The launcher, which is what decides to
  # use '--private-users', is therefore responsible for matching the
  # ownership to the mapped range.
  #
  # The 'usr/bin' skeleton is pre-created here (in addition to the
  # chown) so that the recursive chown reaches it; systemd-nspawn
  # does not create it itself (the upstream 'run-nspawn' helper did,
  # after the chown ran, which the pre-creation in the previous
  # implementation worked around).
  mkdir -p "${container-root-dir}"
  mkdir -p "${container-root-dir}/usr/bin"
  sudo chown -R ${private-users-base}:${private-users-base} "${container-root-dir}"

  # Teardown runs on exit, after the container has shut down: unmount
  # the bindfs workspace, tear down the host-side networking through
  # the setup script (which removes the firewall rules and deletes the
  # bridge if no other interface is still attached to it) and clear
  # the immutable bit NixOS sets on 'var/empty' (so the root directory
  # can be removed by a later '--delete'). Each step is best-effort so
  # a partial setup still cleans up cleanly. The immutable-bit cleanup
  # replaces the same step the upstream 'run-nspawn' helper did on
  # teardown. The networking teardown is only performed when
  # 'host-firewall-management' is enabled, mirroring the activate step
  # above; the call is best-effort so a failed activate does not
  # prevent the rest of the cleanup from running.
  cleanup() {
    sudo ${fusermount} -u "${container-workspace-dir}" 2>/dev/null || true
    if [ "${host-firewall-management-enable}" = "true" ]; then
      sudo "${setup-app}" nat deactivate 2>/dev/null || true
    fi
    sudo ${chattr} -i "${container-root-dir}/var/empty" 2>/dev/null || true
  }
  trap cleanup EXIT

  # Do not 'exec' nspawn: the EXIT trap above must run after the
  # container shuts down to tear down the network and unmount the
  # bindfs workspace.
  log_info "Spawning the container ${nspawn}"
  sudo ${nspawn}
fi

if [ "$setup" = "true" ]; then
  shift
  sudo "${setup-app}" "$@"
fi
