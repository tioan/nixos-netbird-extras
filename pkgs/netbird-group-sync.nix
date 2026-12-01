# The Pocket ID -> NetBird group sync as a command (Python standard library
# only); the module services.netbirdGroupSync runs it on a timer.
{ writers }:
writers.writePython3Bin "netbird-group-sync" {
  flakeIgnore = [ "E501" ];
} (builtins.readFile ./netbird-group-sync.py)
