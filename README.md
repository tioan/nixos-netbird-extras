# nixos-netbird-extras

NixOS modules for the parts around a self-hosted [NetBird](https://netbird.io) mesh that nixpkgs does not cover:

- **Exit node with filtered forwarding.** NetBird routes and masquerades exit traffic itself, but only judges traffic coming *out* of the mesh. Traffic from any other interface into the mesh passes its chains, and NetBird masquerades it as the routing host – an on-link neighbour that routes the mesh's range via the exit node reaches the mesh peers with the exit node's identity. The module turns forwarding on with a default-drop filter (new connections only from the mesh out of the public interface, nothing into the mesh), counts the forwarded traffic per family and direction, and keeps `accept_ra = 0` on the public interface across client restarts.
- **Forward filter.** The filter on its own (`networking.forwardFilter`), for any host that routes between interfaces: routing peers into a LAN, container bridges, other overlays.
- **Pocket ID → NetBird group sync.** On a timer, each managed person's NetBird user gets the auto-groups that follow from their [Pocket ID](https://pocket-id.org) groups, and is blocked when the Pocket ID user is disabled – a membership change reaches NetBird's access checks within a minute instead of at the next apply of your IaC. It exports when it last succeeded, when its credentials expire, and Pocket ID users missing from its people list.

Tested with nixpkgs 26.11 (x86_64-linux) and NetBird 0.82.

| Output | What it is |
|---|---|
| `nixosModules.default` | All modules below, with [nixos-textfile-metrics](https://github.com/tioan/nixos-textfile-metrics) for their metrics |
| `nixosModules.exit-node` | `services.netbirdExitNode` (imports the forward filter) |
| `nixosModules.forward-filter` | `networking.forwardFilter` |
| `nixosModules.group-sync` | `services.netbirdGroupSync` |
| `packages.<system>.netbird-group-sync` | The sync as a command |

The metrics are files for node_exporter's textfile collector, written by sandboxed units of nixos-textfile-metrics: turn the collector on with `services.textfileMetrics.enable = true` (and `services.prometheus.exporters.node` with the textfile collector reading `services.textfileMetrics.directory`). Metric names start with `services.textfileMetrics.metricPrefix` (default empty); each module has its own `metricPrefix` that defaults to it.

## Usage

```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  inputs.netbird-extras.url = "github:tioan/nixos-netbird-extras/v0.2.0";
  inputs.netbird-extras.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    { nixpkgs, netbird-extras, ... }:
    {
      nixosConfigurations.exit1 = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          netbird-extras.nixosModules.default
          ./hosts/exit1.nix
        ];
      };
    };
}
```

### Exit node

```nix
{
  services.netbird.enable = true; # the client "default", interface wt0
  networking.nftables.enable = true;

  services.netbirdExitNode = {
    enable = true;
    wanInterface = "ens18";
  };
}
```

Which peers may use the exit node, and the IPv4 and IPv6 default routes with masquerade, are NetBird settings (dashboard, API or the Terraform provider), not host configuration. Leave `services.netbird.useRoutingFeatures` off on the exit node: it turns forwarding on as well, without a filter.

| Option | Default | |
|---|---|---|
| `enable` | `false` | |
| `wanInterface` | – | The public interface exit traffic leaves through |
| `client` | `"default"` | The client under `services.netbird.clients` whose interface and unit are used |
| `metricPrefix` | `services.textfileMetrics.metricPrefix` | |

Metrics, from a writer every 30 s: `<prefix>netbird_exit_node_bytes_total` and `<prefix>netbird_exit_node_packets_total`, labels `family` (`ipv4`, `ipv6`) and `direction` (`out`: client → internet, `in`: the replies). Only forwarded client traffic counts: the host's own traffic, including the encrypted WireGuard packets it sends into the mesh, does not. The counters live in nftables table `inet netbird-exit-node` and reset when the firewall reloads; `rate()` and `increase()` take that as a counter reset.

### Forward filter

```nix
{
  networking.nftables.enable = true;
  networking.forwardFilter = {
    enable = true;
    allow = [
      { from = "wt0"; to = "eth1"; } # routing peer: mesh -> LAN
      { from = "podman0"; } # containers: anywhere
    ];
    overlayInterfaces = [ "wt0" ];
  };
}
```

It turns forwarding on (IPv4, and IPv6 unless `ipv6 = false`), switches on the NixOS firewall's forward chain (policy drop; replies and DNAT port forwards pass on their own) and accepts new connections only along the `allow` pairs. For `overlayInterfaces` a guard chain of its own drops new connections into them from any other interface unless an `allow` pair names that way – needed because the firewall's forward chain accepts all ICMPv6 before any extra rule. The guard counts its drops: `nft list table inet forward-guard`. Needs the firewall on its nftables backend.

### Group sync

```nix
{ config, ... }:
{
  services.netbirdGroupSync = {
    enable = true;
    netbirdApiUrl = "http://127.0.0.1:8080";
    pocketId.url = "https://id.example.com";
    netbirdTokenFile = "/run/secrets/netbird-group-sync-token";
    pocketIdApiKeyFile = "/run/secrets/pocketid-group-sync-key";
    settings = {
      groups = [
        { name = "staff"; netbird_id = "d4..."; pocketid_id = "0b2f..."; }
        { name = "admins"; netbird_id = "d5..."; pocketid_id = "71ac..."; }
      ];
      required_groups = [ "staff" "admins" ];
      people.alice = { pocketid_id = "5e1c..."; netbird_id = "8a03..."; };
      sync_user_id = "d6...";
    };
  };
}
```

What it does per person in `people`: reads the Pocket ID user's groups and disabled flag, and the NetBird user's `auto_groups` and `is_blocked`. The wanted `auto_groups` are the person groups (`groups`, in that order) whose Pocket ID group the person is in, followed by every other group the NetBird user already has – the sync never touches groups outside `groups`. A person in none of `required_groups` is left unchanged and fails the run (so you notice). Each change is a line in the journal (`alice: +admins`); otherwise a run prints nothing.

The configuration is usually generated by whatever manages NetBird's users and groups. With the [NetBird Terraform provider](https://registry.terraform.io/providers/netbirdio/netbird) and Pocket ID's, for example:

```hcl
resource "local_file" "group_sync" {
  filename = "${path.module}/group-sync.json"
  content = jsonencode({
    groups = [for name, g in netbird_group.person : {
      name        = name
      netbird_id  = g.id
      pocketid_id = pocketid_group.person[name].id
    }]
    required_groups = ["staff", "admins"]
    people = { for key, p in local.people : key => {
      pocketid_id = pocketid_user.person[key].id
      netbird_id  = netbird_user.person[key].id
    } }
    sync_user_id = netbird_user.group_sync.id
  })
}
```

and `configFile = ./group-sync.json;` instead of `settings`. When the IaC computes the same `auto_groups` and `blocked` as the sync, its next plan shows no drift; `auto_groups` is a list, so `groups` must be in the order the IaC uses (above: Terraform's lexical order of the map keys).

Credentials:

- **NetBird:** a personal access token of a service user that may update users. NetBird 0.81+ requires the role `admin` for that (updating a user checks the users-create permission).
- **Pocket ID:** an API key, best of a dedicated admin user. Pocket ID 2.x cannot scope API keys, so there this key can do anything an admin can – fence it in front of Pocket ID: from the sync host's address, allow only `GET` on `/api/admin/users` (Pocket ID 3), `/api/users` (2.x) and `/api/api-keys`, and refuse every other request carrying an `X-API-Key`. If the host reaches Pocket ID over an overlay, set `pocketId.connectAddress` to Pocket ID's overlay name; TLS still checks the name in `pocketId.url`.

| Option | Default | |
|---|---|---|
| `enable` | `false` | |
| `settings` / `configFile` | – | The configuration, as Nix or as a JSON file |
| `netbirdApiUrl` | – | Plain HTTP base URL of the management API, without `/api` |
| `pocketId.url` | – | Pocket ID's https URL |
| `pocketId.connectAddress` | `null` | Connect here instead of the URL's host |
| `caFile` | `security.pki.caBundle` | CA bundle for Pocket ID's certificate |
| `netbirdTokenFile`, `pocketIdApiKeyFile` | – | Read by systemd (`LoadCredential`) |
| `tokenUsers` | `{ }` | More NetBird users whose token expiry to export, label → user id |
| `peopleSource` | `"the group sync's people list"` | Named in warnings |
| `userAgent` | `"nixos-netbird-group-sync"` | |
| `interval` | `"1min"` | |
| `connectRetrySeconds` | `20` | How long connections that cannot be made at all are retried |
| `metricPrefix` | `services.textfileMetrics.metricPrefix` | |

Connections that cannot be made at all (name not resolving, refused, no route) are retried for `connectRetrySeconds`, so a run that falls into a mesh or management restart still succeeds; timeouts, TLS and HTTP errors are not retried.

Metrics, published only after a run that succeeded:

- `<prefix>netbird_group_sync_last_success_timestamp_seconds` – alert when it is older than, say, an hour
- `<prefix>netbird_group_sync_credential_expiry_timestamp_seconds{credential="netbird"|"pocketid"|<tokenUsers label>}` – the earliest expiry per credential
- `<prefix>netbird_group_sync_unmanaged_person{username}` – a Pocket ID user in a required group who is not in `people`

## Tests

`nix flake check` runs, on every system, an evaluation of all modules in an x86_64-linux system and a lint of the sync script; on x86_64-linux also:

- `group-sync`: the sync against stand-in APIs (Pocket ID over HTTPS with its own CA): servers that come up late are retried into a clean run, a name that never resolves fails after the retry window and writes no metrics.
- `forward-filter` (NixOS VM test): a router with an overlay interface, a neighbour on its public side and a container bridge – overlay and containers get out, nothing from the neighbour gets into the overlay or onto the bridge, over IPv4, IPv6 or ICMPv6.
- `exit-node` (NixOS VM test): WireGuard in place of NetBird's interface; forwarded client traffic moves all four counters, the router's own traffic – plain and encrypted into the tunnel – moves none.

## Licence

MIT
