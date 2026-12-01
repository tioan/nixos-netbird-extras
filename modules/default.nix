# All modules of netbird-extras; each one does nothing until it is enabled.
# The exit node's and the group sync's metrics need services.textfileMetrics
# (github:tioan/nixos-textfile-metrics), which the flake's
# nixosModules.default brings along.
{
  imports = [
    ./forward-filter.nix
    ./exit-node.nix
    ./group-sync.nix
  ];
}
