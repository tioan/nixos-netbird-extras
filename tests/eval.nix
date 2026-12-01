# Evaluates every module of the flake in an x86_64-linux system, without
# building it, so it also runs on a workstation of another system: the
# options with their defaults, the units the modules render and their key
# settings. Builds a file reading "ok", or fails evaluation naming the check.
{
  pkgs,
  nixpkgs,
  modules,
}:
let
  inherit (nixpkgs) lib;
  eval =
    config:
    (lib.nixosSystem {
      system = "x86_64-linux";
      modules = modules ++ [
        {
          system.stateVersion = lib.trivial.release;
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/null";
            fsType = "ext4";
          };
          networking.nftables.enable = true;
          # Writers become units only with the collector on.
          services.textfileMetrics.enable = true;
        }
        config
      ];
    }).config;

  plain = s: builtins.unsafeDiscardStringContext (toString s);

  exitNode = eval {
    services.netbird.clients.mesh.port = 51821;
    services.netbirdExitNode = {
      enable = true;
      wanInterface = "eth1";
      client = "mesh";
    };
  };
  exitWriter = exitNode.systemd.services.netbird-exit-node-metrics;

  groupSync = eval {
    services.netbirdGroupSync = {
      enable = true;
      settings = {
        groups = [ ];
        required_groups = [ ];
        people = { };
        sync_user_id = "sync";
      };
      netbirdApiUrl = "http://127.0.0.1:8080";
      pocketId.url = "https://id.example.com/";
      netbirdTokenFile = "/run/secrets/token";
      pocketIdApiKeyFile = "/run/secrets/key";
      tokenUsers.tofu = "tofu-user";
      metricPrefix = "lab_";
    };
  };
  sync = groupSync.systemd.services.netbird-group-sync;

  nothing = eval { };

  checks = {
    "exit node: forwarding filtered from the client's interface" =
      exitNode.networking.forwardFilter.enable
      &&
        exitNode.networking.forwardFilter.allow == [
          {
            from = "nb-mesh";
            to = "eth1";
          }
        ];
    "exit node: forwarding on for both families" =
      exitNode.boot.kernel.sysctl."net.ipv4.ip_forward" == 1
      && exitNode.boot.kernel.sysctl."net.ipv6.conf.all.forwarding" == 1;
    "exit node: accept_ra guard on the client's unit" = lib.any (
      c: lib.hasSuffix "net.ipv6.conf.eth1.accept_ra=0" (plain c)
    ) exitNode.systemd.services.netbird-mesh.serviceConfig.ExecStopPost;
    "exit node: counter table" = exitNode.networking.nftables.tables ? netbird-exit-node;
    "exit node: metrics writer with a timer" =
      exitWriter.serviceConfig ? ExecStart && exitNode.systemd.timers ? netbird-exit-node-metrics;
    "group sync: environment" =
      sync.environment.NETBIRD_API == "http://127.0.0.1:8080"
      && sync.environment.POCKETID_HOST == "id.example.com"
      && !(sync.environment ? POCKETID_CONNECT)
      && sync.environment.METRIC_PREFIX == "lab_"
      && sync.environment.TOKEN_USERS == ''{"tofu":"tofu-user"}'';
    "group sync: credentials" =
      sync.serviceConfig.LoadCredential == [
        "netbird-token:/run/secrets/token"
        "pocketid-key:/run/secrets/key"
      ];
    "group sync: timer" =
      groupSync.systemd.timers.netbird-group-sync.timerConfig.OnUnitActiveSec == "1min";
    "nothing enabled: no units" =
      !(nothing.systemd.services ? netbird-group-sync)
      && !(nothing.systemd.services ? netbird-exit-node-metrics)
      && !nothing.networking.forwardFilter.enable;
  };
  failed = lib.attrNames (lib.filterAttrs (_: ok: !ok) checks);
in
if failed == [ ] then
  pkgs.writeText "netbird-extras-eval" "ok\n"
else
  throw "netbird-extras eval checks failed: ${lib.concatStringsSep "; " failed}"
