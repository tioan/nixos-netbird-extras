# The forward filter (../modules/forward-filter.nix): a router with an overlay
# interface, a neighbour on its "public" side and a container bridge. The
# overlay and the containers may open connections out; nothing from the
# neighbour may get into the overlay or onto the container bridge - not over
# IPv4, not over IPv6, not even ICMPv6, which the firewall's own forward
# chain accepts before any rule of ours.
#
# The test framework numbers the nodes alphabetically (container 1,
# neighbour 2, peer 3, router 4) and gives each one 192.168.<vlan>.<n>/24
# and 2001:db8:<vlan>::<n>/64 on every VLAN it joins. IPv6 goes by
# explicit routes: eth0 (the driver's user-mode network) brings an RA
# default route that would win over a static default.
{ pkgs }:
let
  # Answers HTTP on every address, both families.
  listener = {
    networking.firewall.enable = false;
    systemd.services.listener = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8000 --bind :: --directory /etc/listener";
    };
    environment.etc."listener/index.html".text = "ok\n";
    environment.systemPackages = [ pkgs.curl ];
  };
in
pkgs.testers.runNixOSTest {
  name = "forwarding";

  nodes = {
    # Stands in for the routing host: eth1 public side, eth2 the overlay
    # (nb-mesh), eth3 a container bridge (podman0).
    router = {
      imports = [ ../modules/forward-filter.nix ];
      virtualisation.vlans = [
        1
        2
        3
      ];
      networking.nftables.enable = true;
      networking.forwardFilter = {
        enable = true;
        overlayInterfaces = [ "eth2" ];
        allow = [
          {
            from = "eth2";
            to = "eth1";
          }
          { from = "eth3"; }
        ];
      };
      environment.systemPackages = [
        pkgs.nftables
        pkgs.iproute2
      ];
    };

    # An on-link neighbour that routes the overlay and the container range
    # via the router - what an attacker in the same segment would do.
    neighbour = {
      imports = [ listener ];
      virtualisation.vlans = [ 1 ];
      networking.interfaces.eth1 = {
        ipv4.routes = [
          {
            address = "192.168.2.0";
            prefixLength = 24;
            via = "192.168.1.4";
          }
          {
            address = "192.168.3.0";
            prefixLength = 24;
            via = "192.168.1.4";
          }
        ];
        ipv6.routes = [
          {
            address = "2001:db8:2::";
            prefixLength = 64;
            via = "2001:db8:1::4";
          }
        ];
      };
    };

    # A peer behind the overlay interface.
    peer = {
      imports = [ listener ];
      virtualisation.vlans = [ 2 ];
      networking.defaultGateway = {
        address = "192.168.2.4";
        interface = "eth1";
      };
      networking.interfaces.eth1.ipv6.routes = [
        {
          address = "2001:db8:1::";
          prefixLength = 64;
          via = "2001:db8:2::4";
        }
      ];
    };

    # A container on the bridge.
    container = {
      imports = [ listener ];
      virtualisation.vlans = [ 3 ];
      networking.defaultGateway = {
        address = "192.168.3.4";
        interface = "eth1";
      };
    };
  };

  testScript = ''
    start_all()
    for m in [neighbour, peer, container]:
        m.wait_for_unit("listener.service")
        m.wait_for_open_port(8000)
    router.wait_for_unit("nftables.service")
    # IPv6 addresses stay tentative until duplicate address detection is done.
    for m in [router, neighbour, peer, container]:
        m.wait_until_succeeds("! ip -6 addr show | grep -q tentative")

    def get(url):
        return f"curl -sf --max-time 5 '{url}'"

    with subtest("overlay -> public side: allowed (exit node, routing peer)"):
        peer.succeed(get("http://192.168.1.2:8000/"))
        peer.succeed(get("http://[2001:db8:1::2]:8000/"))
        peer.succeed("ping -c1 -W2 192.168.1.2")

    with subtest("container -> overlay and public side: allowed"):
        container.succeed(get("http://192.168.2.3:8000/"))
        container.succeed(get("http://192.168.1.2:8000/"))

    with subtest("neighbour -> overlay: dropped, IPv4 and IPv6, ICMP too"):
        neighbour.fail(get("http://192.168.2.3:8000/"))
        neighbour.fail(get("http://[2001:db8:2::3]:8000/"))
        neighbour.fail("ping -c1 -W2 192.168.2.3")
        neighbour.fail("ping -6 -c1 -W2 2001:db8:2::3")

    with subtest("neighbour -> container bridge: dropped"):
        neighbour.fail(get("http://192.168.3.1:8000/"))

    with subtest("forward-probe.sh on the router: every attempt blocked"):
        # The probe's own neighbour (a namespace on the router) towards the
        # peer; exit 0 only if each attempt was dropped in the forward hook.
        print(router.succeed("bash ${./forward-probe.sh} 192.0.2.2 peer 8000"))

    with subtest("the guard chain counted the drops"):
        out = router.succeed("nft list table inet forward-guard")
        assert "counter packets 0 " not in out, out
  '';
}
