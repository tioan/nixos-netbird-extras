# The exit node's traffic counters (../modules/exit-node.nix).
# The router stands in for an exit node: wg0 is its nb-mesh (a kernel
# WireGuard interface, as NetBird's), eth1 its public interface. The module
# is imported as it is; only NetBird's client is switched off.
#
# "out" must count what clients send through the router to the internet and
# nothing else. Packets the router sends itself into the mesh leave through
# the public interface as WireGuard's encrypted outer packets, and
# postrouting sees those with the tunnel as input interface - the first
# version of the rule counted them, so "out" followed all TX traffic of the
# mesh interface.
#
# Node numbers (alphabetical): neighbour 1, peer 2, router 3; each node gets
# 192.168.<vlan>.<n>/24 and 2001:db8:<vlan>::<n>/64 on every VLAN it joins.
# The tunnel addresses are 192.168.99.x and fd00:99::x.
{ pkgs, textfileMetrics }:
let
  # Throwaway keys of the tunnels, used nowhere else.
  keys = {
    router = {
      private = "aI2wWDZJlXtomoze07LRY0LqRFKjve6BuSKLrC6WJkQ=";
      public = "YdEZebQmjqpoZS2jVrgws1D3iqhVDWTWOCOqKlgt62w=";
    };
    peer = {
      private = "eMWxAX8nXMTBm6AiaEs+QVA89W6ind+710Pr2eU0EGU=";
      public = "VADpL8WrcU3M7Dt4UzKFMOB4vpyusCFmaIVQ1IsYBjM=";
    };
    neighbour = {
      private = "cNeUshvR1LeynWUyI8YkYHlMyggk1GwEc0pNrpWGiU0=";
      public = "7LhMcu6AMxG14hmXkHGw3m5bG62DXFEswrGfqUrKOTM=";
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "netbird-exit-counters";

  nodes = {
    # The internet: answers HTTP on both families and holds a tunnel to the
    # router, whose traffic the router sends itself.
    neighbour = {
      virtualisation.vlans = [ 1 ];
      networking.firewall.enable = false;
      networking.interfaces.eth1 = {
        # Replies to the client (the tunnel address, no NAT here).
        ipv4.routes = [
          {
            address = "192.168.99.2";
            prefixLength = 32;
            via = "192.168.1.3";
          }
        ];
        ipv6.routes = [
          {
            address = "fd00:99::2";
            prefixLength = 128;
            via = "2001:db8:1::3";
          }
        ];
      };
      networking.wireguard.interfaces.wg0 = {
        ips = [ "192.168.99.3/32" ];
        listenPort = 51820;
        privateKey = keys.neighbour.private;
        peers = [
          {
            publicKey = keys.router.public;
            allowedIPs = [ "192.168.99.1/32" ];
          }
        ];
      };
      systemd.services.listener = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8000 --bind :: --directory /etc/listener";
      };
      environment.etc."listener/index.html".text = "ok\n";
    };

    # A client of the exit node: reaches the internet's side through the
    # tunnel.
    peer = {
      virtualisation.vlans = [ 2 ];
      networking.firewall.enable = false;
      environment.systemPackages = [ pkgs.curl ];
      networking.wireguard.interfaces.wg0 = {
        ips = [
          "192.168.99.2/24"
          "fd00:99::2/64"
        ];
        listenPort = 51820;
        privateKey = keys.peer.private;
        peers = [
          {
            publicKey = keys.router.public;
            allowedIPs = [
              "192.168.99.1/32"
              "192.168.1.0/24"
              "fd00:99::1/128"
              "2001:db8:1::/64"
            ];
            endpoint = "192.168.2.3:51820";
            persistentKeepalive = 5;
          }
        ];
      };
    };

    router = {
      imports = [
        textfileMetrics
        ../modules/exit-node.nix
      ];
      virtualisation.vlans = [
        1
        2
      ];
      networking.nftables.enable = true;
      networking.firewall.allowedUDPPorts = [ 51820 ];
      environment.systemPackages = [
        pkgs.nftables
        pkgs.jq
        pkgs.curl
        pkgs.wireguard-tools
      ];

      # NetBird's client stays off; wg0 plays its interface.
      services.netbird.clients.mesh = {
        interface = "wg0";
        port = 51821;
      };
      systemd.services.netbird-mesh.enable = false;
      services.netbirdExitNode = {
        enable = true;
        wanInterface = "eth1";
        client = "mesh";
      };
      networking.forwardFilter = {
        enable = true;
        overlayInterfaces = [ "wg0" ];
      };

      networking.wireguard.interfaces.wg0 = {
        ips = [
          "192.168.99.1/24"
          "fd00:99::1/64"
        ];
        listenPort = 51820;
        privateKey = keys.router.private;
        peers = [
          {
            publicKey = keys.peer.public;
            allowedIPs = [
              "192.168.99.2/32"
              "fd00:99::2/128"
            ];
          }
          {
            publicKey = keys.neighbour.public;
            allowedIPs = [ "192.168.99.3/32" ];
            endpoint = "192.168.1.1:51820";
          }
        ];
      };
    };
  };

  testScript = ''
    import json

    start_all()
    neighbour.wait_for_unit("listener.service")
    neighbour.wait_for_open_port(8000)
    router.wait_for_unit("nftables.service")
    for m in [neighbour, peer, router]:
        m.wait_until_succeeds("! ip -6 addr show | grep -q tentative")

    def counters():
        out = router.succeed("nft -j list counters table inet netbird-exit-node")
        return {c["counter"]["name"]: c["counter"]["packets"]
                for c in json.loads(out)["nftables"] if "counter" in c}

    # A tunnel is up once a ping goes through it.
    peer.wait_until_succeeds("ping -c1 -W2 192.168.99.1")

    with subtest("traffic a client sends through the exit node moves out and in"):
        before = counters()
        peer.succeed("curl -sf --max-time 5 http://192.168.1.1:8000/")
        peer.succeed("curl -sf --max-time 5 'http://[2001:db8:1::1]:8000/'")
        after = counters()
        print(before, after)
        for k in ["ipv4_out", "ipv4_in", "ipv6_out", "ipv6_in"]:
            assert after[k] > before[k], (k, before, after)

    with subtest("traffic the router sends itself leaves both counters alone"):
        before = counters()
        # Plain traffic out of the public interface.
        router.succeed("curl -sf --max-time 5 http://192.168.1.1:8000/")
        # Into the tunnel to the neighbour: the encrypted outer packets leave
        # through eth1 with wg0 as input interface - the case the first version counted.
        router.succeed("ping -c5 -W2 192.168.99.3")
        # And into the tunnel to the client, whose outer packets leave
        # through eth2.
        router.succeed("ping -c3 -W2 192.168.99.2")
        # The outer packets really crossed eth1.
        tx = int(router.succeed("wg show wg0 transfer | grep -F $(wg show wg0 peers | sed -n 2p) | cut -f3").strip())
        assert tx > 0, tx
        after = counters()
        print(before, after)
        assert after == before, (before, after)
  '';
}
