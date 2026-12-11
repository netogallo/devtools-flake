usage="
Usage:
  setup-${sandbox-name} nat activate
  setup-${sandbox-name} nat deactivate
  setup-${sandbox-name} (-h | --help)

Modes:
  nat activate      Ensure the host is configured to run the
                    container: the 'br<vlan>' bridge is created and
                    brought up with its gateway address, ip forwarding
                    is active and the firewall forwards (and
                    masquerades) the container's traffic between the
                    container's bridge ('${bridge}') and the system's
                    network interfaces. All firewall rules are
                    installed in a dedicated per-sandbox chain
                    ('devtools-${sandbox-name}') so teardown is a
                    single chain deletion.
  nat deactivate    Undo the configuration created by
                    'nat activate': remove the dedicated firewall
                    chain and delete the bridge if no other
                    interface is still attached to it. Ip forwarding
                    is left enabled as it is a host-global setting
                    shared across sandboxes on the same bridge.
"

# The mode flags read below, pre-initialized so that they are
# always defined; docopts assigns the real values below.
nat=false
activate=false
deactivate=false

# Parse the mode flags; docopts turns the usage text into shell
# variables.
eval "$(docopts -h "$usage" : "$@")"

# The setup requires root priviledges as it modifies system
# settings such as routing tables and kernel parameters.
if [ "$(id -u)" != "0" ]; then
  echo "Error: this program must be run as root." >&2
  exit 1
fi

# The firewall backend used to hold the sandbox's rules. 'nft' is
# preferred when the host kernel exposes a working nf_tables
# subsystem (probed with 'nft list tables', which fails when the
# kernel has no nf_tables support even if the 'nft' binary is
# present); otherwise the legacy 'iptables' backend is used. The
# same backend is always used for both 'activate' and 'deactivate'
# so a deactivate undoes exactly what activate installed.
detect-backend() {
  if "${nft}" list tables >/dev/null 2>&1; then
    echo nft
  else
    echo iptables
  fi
}

# Idempotently ensure ('-C' checks the rule, '-I' inserts it at the
# top of the chain) an iptables rule inside the sandbox's chain.
ensure-rule() {
  # $1: the iptables binary, $2: the table, $3: the chain, rest: spec
  local tool=$1
  local table=$2
  local chain=$3
  shift 3
  if ! "$tool" -t "$table" -C "$chain" "$@" > /dev/null 2>&1; then
    "$tool" -t "$table" -I "$chain" "$@"
  fi
}

# Idempotently create ('-N') an iptables chain in the given table
# ('filter' or 'nat') if it does not exist yet. The chain holds all
# of this sandbox's rules so teardown is a single chain deletion and
# no other rules the host may have installed in FORWARD/POSTROUTING
# are touched.
ensure-chain() {
  local tool=$1
  local table=$2
  local chain=$3
  if ! "$tool" -t "$table" -n -L "$chain" > /dev/null 2>&1; then
    "$tool" -t "$table" -N "$chain"
  fi
}

# Idempotently jump from a parent chain to the sandbox's chain in the
# given table, so packets traverse the sandbox's rules.
ensure-jump() {
  local tool=$1
  local table=$2
  local from=$3
  local to=$4
  if ! "$tool" -t "$table" -C "$from" -j "$to" > /dev/null 2>&1; then
    "$tool" -t "$table" -I "$from" -j "$to"
  fi
}

# Best-effort teardown of the sandbox's iptables chain in the given
# table: remove the jump from the parent chain, flush the chain and
# delete it. Each step is guarded so a partial setup still cleans up
# cleanly.
destroy-chain() {
  local tool=$1
  local table=$2
  local parent=$3
  local chain=$4
  "$tool" -t "$table" -D "$parent" -j "$chain" 2>/dev/null || true
  "$tool" -t "$table" -F "$chain" 2>/dev/null || true
  "$tool" -t "$table" -X "$chain" 2>/dev/null || true
}

if [[ "$nat" = "true" && "$activate" = "true" ]]; then
  backend="$(detect-backend)"

  echo "Enabling ip forwarding..."
  "${sysctl}" -w net.ipv4.ip_forward=1
  "${sysctl}" -w net.ipv6.conf.all.forwarding=1

  # Create the bridge for the vlan if it does not exist yet, assign it
  # the gateway address ('.254') and bring it up. The bridge is shared
  # across containers on the same vlan, so it is created idempotently
  # and only removed on teardown if no interfaces are left attached to
  # it (another container on the same vlan may still be running). This
  # used to live in sandbox/launch.sh; it has been moved here so all
  # host-side networking setup is performed by this script.
  if ! "${ip}" link show "${bridge}" >/dev/null 2>&1; then
    "${ip}" link add "${bridge}" type bridge
  fi
  "${ip}" addr add "${bridge-ip}/24" dev "${bridge}" 2>/dev/null || true
  "${ip}" link set "${bridge}" up

  echo "Ensuring firewall rules for the container's bridge '${bridge}' (backend: $backend)..."
  # Let the container's traffic leave through the host's
  # interfaces and let the replies come back in, then masquerade the
  # container's traffic so that replies find their way back through
  # the host. 'FORWARD -o ${bridge} -j ACCEPT' additionally allows
  # new inbound connections to the container, which is what the
  # port-forwarding DNAT rules installed by systemd-nspawn's '--port'
  # option rely on (see sandbox/setup-nspawn.nix). All rules are
  # installed in a dedicated per-sandbox chain named
  # 'devtools-${sandbox-name}' (nft) so teardown is a single table
  # deletion.
  if [ "$backend" = "nft" ]; then
    # Replace any prior ruleset for this sandbox idempotently. The
    # whole per-sandbox table is recreated so re-runs do not
    # accumulate rules. nft table names have no length limit, so the
    # full 'devtools-${sandbox-name}' identifier is used.
    #
    # Note: nft 'accept' only ends evaluation of this base chain, not
    # of other base chains the host may have hooked at 'forward' with a
    # later priority (only 'drop' is globally final). On hosts whose
    # own forward chain drops by default, the bridge traffic may need
    # that chain to permit it; the iptables backend below inserts into
    # the canonical FORWARD chain where 'ACCEPT' is final and so does
    # not have this limitation.
    "${nft}" delete table inet "${chain-name}" 2>/dev/null || true
    "${nft}" -f - <<NFT_RULESET
table inet "${chain-name}" {
    chain forward {
        type filter hook forward priority 0; policy accept;
        iifname "${bridge}" accept
        oifname "${bridge}" accept
        oifname "${bridge}" ct state related,established accept
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr ${ipv4-subnet} oifname != "${bridge}" masquerade
    }
}
NFT_RULESET
  else
    # iptables backend. iptables limits chain names to 28 characters,
    # so the per-sandbox chain name is truncated when it would
    # overflow (nft has no such limit). The same chain name is used in
    # both the 'filter' and 'nat' tables (chain names are per-table).
    ensure-chain "${iptables}" filter "${chain-name-iptables}"
    ensure-jump "${iptables}" filter FORWARD "${chain-name-iptables}"
    ensure-rule "${iptables}" filter "${chain-name-iptables}" -i "${bridge}" -j ACCEPT
    ensure-rule "${iptables}" filter "${chain-name-iptables}" -o "${bridge}" -j ACCEPT
    ensure-rule "${iptables}" filter "${chain-name-iptables}" -o "${bridge}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    # Masquerade the container's traffic so that replies find
    # their way back through the host.
    ensure-chain "${iptables}" nat "${chain-name-iptables}"
    ensure-jump "${iptables}" nat POSTROUTING "${chain-name-iptables}"
    ensure-rule "${iptables}" nat "${chain-name-iptables}" -s "${ipv4-subnet}" ! -o "${bridge}" -j MASQUERADE
  fi
fi

if [[ "$nat" = "true" && "$deactivate" = "true" ]]; then
  backend="$(detect-backend)"

  echo "Removing firewall rules for the container's bridge '${bridge}' (backend: $backend)..."
  if [ "$backend" = "nft" ]; then
    # Deleting the table drops every rule the activate step installed.
    "${nft}" delete table inet "${chain-name}" 2>/dev/null || true
  else
    destroy-chain "${iptables}" filter FORWARD "${chain-name-iptables}"
    destroy-chain "${iptables}" nat POSTROUTING "${chain-name-iptables}"
  fi

  # Remove the bridge only if no other interface is still attached to
  # it (another container on the same vlan may still be running). 'ip
  # link show master' prints nothing when the bridge has no ports
  # left. systemd-nspawn removes its own veth on exit, so this only
  # catches interfaces left by other launches. This used to live in
  # the launch script's cleanup trap; it has been moved here so all
  # host-side networking teardown is performed by this script.
  if "${ip}" link show master "${bridge}" 2>/dev/null | grep -q .; then
    :
  else
    "${ip}" link set "${bridge}" down 2>/dev/null || true
    "${ip}" link del "${bridge}" 2>/dev/null || true
  fi

  # Ip forwarding is intentionally left enabled: it is a host-global
  # setting shared across sandboxes attached to the same bridge, so
  # disabling it here would break a sibling sandbox still running on
  # the same vlan. With this sandbox's dedicated firewall chain
  # removed above, no traffic is forwarded on its behalf anymore, so
  # leaving forwarding enabled is inert.
fi
