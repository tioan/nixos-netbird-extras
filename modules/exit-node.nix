# This host as a NetBird exit node: filtered forwarding out of the mesh,
# traffic counters, and a guard for accept_ra on the public interface.
#
# Routing and NAT are NetBird's: with masquerade on the route, the client
# puts its own masquerade rules (v4 and v6) and the policy's forward ACL
# into its nftables tables. Which peers may use the exit node is a NetBird
# policy, not host configuration. What this module adds:
#  - forwarding for both families through networking.forwardFilter
#    (./forward-filter.nix), set here so it does not depend on the client
#    switching it on: new connections only from the mesh interface out of
#    the public interface, nothing from the public side into the mesh,
#  - counters of the forwarded traffic per family and direction, as
#    textfile metrics (<metricPrefix>netbird_exit_node_{bytes,packets}_total),
#  - accept_ra = 0 on the public interface around every client start and
#    stop (see below).
#
# Do not combine it with services.netbird.useRoutingFeatures = "server" or
# "both": that turns forwarding on as well, without any filter.
#
# Reverse-path filtering can stay strict: client packets arrive on the mesh
# interface from the overlay ranges (connected routes there), the
# internet's replies on the public interface, whose default routes cover
# them.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.netbirdExitNode;
  client = config.services.netbird.clients.${cfg.client};
  mesh = client.interface;
  table = "netbird-exit-node";
  prefix = cfg.metricPrefix;

  # Named counters, one per family and direction: "out" is client ->
  # internet (counted before masquerade, which runs in postrouting), "in"
  # the internet's replies.
  #
  # "out" also requires a source address that is not the host's own. The
  # kernel's WireGuard sends its encrypted outer packets on the skb of the
  # plaintext packet, so postrouting sees them with the mesh interface as
  # input interface as well, and "iifname <mesh> oifname <wan>" alone
  # counted everything the host itself sends into the mesh. Those packets
  # carry the host's own address; forwarded client packets still carry the
  # client's overlay address, as masquerade runs later. "in" needs no such
  # condition: locally generated packets have no input interface on the way
  # out through the mesh interface, and inbound WireGuard packets never
  # reach postrouting.
  counters = lib.cartesianProduct {
    family = [
      "ipv4"
      "ipv6"
    ];
    direction = [
      "out"
      "in"
    ];
  };
  counterName = c: "${c.family}_${c.direction}";
  counterRule =
    c:
    let
      iif = if c.direction == "out" then mesh else cfg.wanInterface;
      oif = if c.direction == "out" then cfg.wanInterface else mesh;
      notLocal = lib.optionalString (c.direction == "out") " fib saddr type != local";
    in
    ''iifname "${iif}" oifname "${oif}" meta nfproto ${c.family}${notLocal} counter name "${counterName c}"'';
in
{
  options.services.netbirdExitNode = {
    enable = lib.mkEnableOption "this host as a NetBird exit node";
    wanInterface = lib.mkOption {
      type = lib.types.str;
      example = "ens18";
      description = "The public interface exit traffic leaves through.";
    };
    client = lib.mkOption {
      type = lib.types.str;
      default = "default";
      example = "mesh";
      description = ''
        The NetBird client (services.netbird.clients.<name>) whose
        interface and unit are the exit node's. `services.netbird.enable`
        creates the client "default".
      '';
    };
    metricPrefix = lib.mkOption {
      type = lib.types.str;
      default = config.services.textfileMetrics.metricPrefix;
      defaultText = lib.literalExpression "config.services.textfileMetrics.metricPrefix";
      example = "";
      description = "Prefix of the exit node's metric names.";
    };
  };

  imports = [ ./forward-filter.nix ];

  config = lib.mkIf cfg.enable {
    networking.forwardFilter = {
      enable = true;
      allow = [
        {
          from = mesh;
          to = cfg.wanInterface;
        }
      ];
    };

    # A host with static addresses on its public interface should ignore
    # router advertisements there (accept_ra = 0; systemd-networkd's
    # IPv6AcceptRA = false writes that when it configures the link). The 0
    # alone does not survive a client restart: when routing starts, the
    # client raises every accept_ra that is 1 to 2 (2 accepts RAs despite
    # forwarding) and remembers the 1; when it stops, it writes the
    # remembered value back unconditionally - EnableV6IPForwarding and
    # DisableV6IPForwarding in
    # client/internal/routemanager/systemops/v6forwarding_linux.go
    # (netbirdio/netbird v0.81.0). Once the interface had been 1 at a
    # start, every restart turned a pinned 0 into 1 on stop and 2 on start.
    # Set back to 0 right before each start, so the client finds 0, leaves
    # it alone and remembers nothing, and after each stop, so a plain stop
    # does not leave its restored 1 behind either.
    systemd.services.${client.service.name}.serviceConfig =
      let
        acceptRaOff = "${pkgs.procps}/bin/sysctl -w net.ipv6.conf.${cfg.wanInterface}.accept_ra=0";
      in
      {
        ExecStartPre = lib.mkAfter [ acceptRaOff ];
        ExecStopPost = [ acceptRaOff ];
      };

    # A table of its own that only counts: its chain accepts everything, so
    # it cannot let through what NetBird's chains drop - a drop in any base
    # chain is final.
    #
    # Postrouting, not forward: the client puts "iifname <mesh> accept" (and
    # an established rule for oifname <mesh>) at the top of every foreign
    # filter chain on the forward and input hooks - its external chain
    # monitor, applyExternalChainAccept in
    # client/firewall/nftables/chains_linux.go (netbirdio/netbird) - and an
    # accept ends that chain before any counter below it. Postrouting
    # chains are left alone; forwarded packets still carry their input
    # interface there, and only what the forward chains let through gets
    # this far.
    #
    # Tables declared here are recreated on firewall reloads, which resets
    # the counters; rate()/increase() take that as a counter reset.
    networking.nftables.tables.${table} = {
      family = "inet";
      content = ''
        ${lib.concatMapStringsSep "\n        " (c: "counter ${counterName c} { }") counters}
        chain postrouting {
          type filter hook postrouting priority 0; policy accept;
          ${lib.concatMapStringsSep "\n          " counterRule counters}
        }
      '';
    };

    # Into node_exporter's textfile collector (services.textfileMetrics):
    # reading the counters takes CAP_NET_ADMIN and a netlink socket, nothing
    # else.
    services.textfileMetrics.writers.netbird-exit-node-metrics = {
      description = "NetBird exit node traffic counters for node_exporter's textfile collector";
      file = "netbird-exit-node.prom";
      path = [
        pkgs.nftables
        pkgs.jq
      ];
      unit.after = [ "nftables.service" ];
      hardening = {
        network = "netlink";
        capabilities = [ "CAP_NET_ADMIN" ];
      };
      script = ''
        nft -j list counters table inet ${table} | jq -r '
          [.nftables[] | select(.counter) | .counter | (.name | split("_")) as [$f, $d] | {f: $f, d: $d, bytes, packets}] as $c
          | "# HELP ${prefix}netbird_exit_node_bytes_total Bytes forwarded between ${mesh} and the public interface.",
            "# TYPE ${prefix}netbird_exit_node_bytes_total counter",
            ($c[] | "${prefix}netbird_exit_node_bytes_total{family=\"\(.f)\",direction=\"\(.d)\"} \(.bytes)"),
            "# HELP ${prefix}netbird_exit_node_packets_total Packets forwarded between ${mesh} and the public interface.",
            "# TYPE ${prefix}netbird_exit_node_packets_total counter",
            ($c[] | "${prefix}netbird_exit_node_packets_total{family=\"\(.f)\",direction=\"\(.d)\"} \(.packets)")
        '
      '';
      timer = {
        OnBootSec = "1min";
        OnUnitActiveSec = "30s";
      };
    };
  };
}
