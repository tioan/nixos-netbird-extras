# Pocket ID -> NetBird group sync: on a timer, every managed person's NetBird
# user gets the auto_groups that follow from their Pocket ID groups, and
# is_blocked from Pocket ID's disabled flag (../pkgs/netbird-group-sync.py).
# A membership change reaches NetBird - its SSO group checks and the
# person's devices - within one interval.
#
# Credentials, each in a file of its own so either can be renewed alone:
#  - NetBird: a personal access token of a service user that may update
#    users (NetBird 0.81: role admin; updating a user checks Users/Create).
#  - Pocket ID: an API key of an admin user. Pocket ID cannot scope API
#    keys on 2.x, so fence the key in front of Pocket ID: from this host's
#    address only GET on /api/admin/users (Pocket ID 3), /api/users (2.x)
#    and /api/api-keys.
#
# A sandboxed services.textfileMetrics writer: it publishes the script's
# metrics only after a run that exited 0, so a failing run never moves the
# last-success time. A connection that cannot be made (name not resolving,
# refused, no route) is retried for connectRetrySeconds: a run that falls
# into a mesh or NetBird server restart then succeeds instead of failing.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.netbirdGroupSync;
  inherit (lib) mkOption types;
in
{
  options.services.netbirdGroupSync = {
    enable = lib.mkEnableOption "the Pocket ID -> NetBird group sync";

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ../pkgs/netbird-group-sync.nix { };
      defaultText = lib.literalMD "the sync script of this flake";
      description = "The sync command (`bin/netbird-group-sync`).";
    };

    settings = mkOption {
      type = types.nullOr (types.attrsOf types.anything);
      default = null;
      description = ''
        The sync's configuration, written to a JSON file: `groups` (list of
        `{ name, netbird_id, pocketid_id }`, the person groups in the order
        they go into auto_groups), `required_groups` (names; a person must
        be in one of them), `people` (`{ <key> = { pocketid_id, netbird_id };
        }`) and `sync_user_id` (the NetBird service user whose tokens'
        expiry is exported). Ignored when `configFile` is set.
      '';
    };

    configFile = mkOption {
      type = types.path;
      default =
        if cfg.settings == null then
          throw "services.netbirdGroupSync: set settings or configFile"
        else
          pkgs.writeText "netbird-group-sync.json" (builtins.toJSON cfg.settings);
      defaultText = lib.literalMD "a JSON file of `settings`";
      description = "The configuration as a JSON file, e.g. written by OpenTofu; see `settings` for the format.";
    };

    netbirdApiUrl = mkOption {
      type = types.str;
      example = "http://127.0.0.1:8080";
      description = "Plain HTTP base URL of NetBird's management API, without /api.";
    };

    pocketId = {
      url = mkOption {
        type = types.str;
        example = "https://id.example.com";
        description = "Pocket ID's base URL (https; the name is used for TLS and the Host header).";
      };
      connectAddress = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "id-host.mesh.example.com";
        description = "Address to open the TCP connection to instead of the URL's host, e.g. its overlay name; TLS still checks the URL's name.";
      };
    };

    caFile = mkOption {
      type = types.path;
      default = config.security.pki.caBundle;
      defaultText = lib.literalExpression "config.security.pki.caBundle";
      description = "CA bundle Pocket ID's certificate is checked against.";
    };

    netbirdTokenFile = mkOption {
      type = types.str;
      example = "/run/secrets/netbird-group-sync-token";
      description = "File with the NetBird service user's token (read by systemd, LoadCredential).";
    };

    pocketIdApiKeyFile = mkOption {
      type = types.str;
      example = "/run/secrets/pocketid-group-sync-key";
      description = "File with the Pocket ID API key (read by systemd, LoadCredential).";
    };

    tokenUsers = mkOption {
      type = types.attrsOf types.str;
      default = { };
      example = {
        netbird-terraform = "d1x2...";
      };
      description = ''
        More NetBird users whose tokens' earliest expiry to export, as
        `credential` label -> user id - e.g. the user OpenTofu applies as.
        Read with the sync's own token.
      '';
    };

    peopleSource = mkOption {
      type = types.str;
      default = "the group sync's people list";
      example = "people.tf";
      description = "Where the people list is maintained, named in warnings and the unmanaged-person metric's help text.";
    };

    userAgent = mkOption {
      type = types.str;
      default = "nixos-netbird-group-sync";
      description = "User-Agent of the sync's requests.";
    };

    interval = mkOption {
      type = types.str;
      default = "1min";
      description = "Time between runs (OnUnitActiveSec); the first run is that long after boot. A run is a handful of GETs.";
    };

    after = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "netbird.service" ];
      description = "More units to start after, e.g. the NetBird client through which Pocket ID is reached; the sync waits for network-online.target anyway.";
    };

    connectRetrySeconds = mkOption {
      type = types.ints.positive;
      default = 20;
      description = "How long connections that cannot be made at all are retried before the run fails.";
    };

    metricPrefix = mkOption {
      type = types.str;
      default = config.services.textfileMetrics.metricPrefix;
      defaultText = lib.literalExpression "config.services.textfileMetrics.metricPrefix";
      description = "Prefix of the sync's metric names (<prefix>netbird_group_sync_*).";
    };
  };

  config = lib.mkIf cfg.enable {
    services.textfileMetrics.writers.netbird-group-sync = {
      description = "Sync Pocket ID group memberships to NetBird users";
      file = null;
      path = [ cfg.package ];
      hardening.network = "any";
      unit = {
        after = [ "network-online.target" ] ++ cfg.after;
        wants = [ "network-online.target" ];
        environment = {
          CONFIG = "${cfg.configFile}";
          NETBIRD_API = cfg.netbirdApiUrl;
          POCKETID_HOST = lib.removePrefix "https://" (lib.removeSuffix "/" cfg.pocketId.url);
          CA_FILE = "${cfg.caFile}";
          CONNECT_RETRY_SECONDS = toString cfg.connectRetrySeconds;
          METRIC_PREFIX = cfg.metricPrefix;
          USER_AGENT = cfg.userAgent;
          PEOPLE_SOURCE = cfg.peopleSource;
          # The private /tmp of the unit.
          METRICS_FILE = "/tmp/metrics.prom";
        }
        // lib.optionalAttrs (cfg.pocketId.connectAddress != null) {
          POCKETID_CONNECT = cfg.pocketId.connectAddress;
        }
        // lib.optionalAttrs (cfg.tokenUsers != { }) {
          TOKEN_USERS = builtins.toJSON cfg.tokenUsers;
        };
        serviceConfig = {
          LoadCredential = [
            "netbird-token:${cfg.netbirdTokenFile}"
            "pocketid-key:${cfg.pocketIdApiKeyFile}"
          ];
          TimeoutStartSec = "5min";
        };
      };
      script = ''
        netbird-group-sync
        write-prom "$TEXTFILE_DIR/netbird-group-sync.prom" cat "$METRICS_FILE"
      '';
      timer = {
        OnBootSec = cfg.interval;
        OnUnitActiveSec = cfg.interval;
      };
      # The timer is enough; no extra run on each switch.
      startOnActivation = false;
    };
  };
}
