{
  description = "NixOS modules around a self-hosted NetBird mesh: an exit node with filtered forwarding and traffic metrics, and a Pocket ID to NetBird group sync";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  inputs.textfile-metrics.url = "github:tioan/nixos-textfile-metrics/v0.1.0";
  inputs.textfile-metrics.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    { nixpkgs, textfile-metrics, ... }:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      # The exit node's and the group sync's metrics are textfile-metrics
      # writers.
      withMetrics = module: {
        imports = [
          textfile-metrics.nixosModules.default
          module
        ];
      };
      nixosModules = {
        default = withMetrics ./modules/default.nix;
        exit-node = withMetrics ./modules/exit-node.nix;
        group-sync = withMetrics ./modules/group-sync.nix;
        forward-filter = ./modules/forward-filter.nix;
      };
    in
    {
      inherit nixosModules;

      packages = forSystems (pkgs: {
        default = pkgs.callPackage ./pkgs/netbird-group-sync.nix { };
        netbird-group-sync = pkgs.callPackage ./pkgs/netbird-group-sync.nix { };
      });

      checks =
        let
          common = pkgs: {
            # Every module evaluated in an x86_64-linux system, unbuilt.
            eval = import ./tests/eval.nix {
              inherit pkgs nixpkgs;
              modules = [ nixosModules.default ];
            };
            # Builds, and so lints (flake8), the sync script.
            netbird-group-sync = pkgs.callPackage ./pkgs/netbird-group-sync.nix { };
          };
        in
        forSystems common
        // {
          x86_64-linux =
            let
              pkgs = nixpkgs.legacyPackages.x86_64-linux;
            in
            common pkgs
            // {
              # The sync against stand-in APIs: connect retries into a clean
              # run, a name that never resolves fails without metrics.
              group-sync = import ./tests/group-sync.nix { inherit pkgs; };
              # NixOS VM tests: the forward filter (nothing from a neighbour
              # into the overlay or onto a container bridge) and the exit
              # node's counters (forwarded client traffic only).
              forward-filter = import ./tests/forward-filter.nix { inherit pkgs; };
              exit-node = import ./tests/exit-node.nix {
                inherit pkgs;
                textfileMetrics = textfile-metrics.nixosModules.default;
              };
            };
        };

      formatter = forSystems (pkgs: pkgs.nixfmt-tree);
    };
}
