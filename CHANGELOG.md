# Changelog

## v0.2.0 – 2026-12-12

**Breaking:** the group sync's timestamp metrics follow the [Prometheus naming conventions](https://prometheus.io/docs/practices/naming/) (`_timestamp_seconds` for Unix times). The values are unchanged.

| Before (v0.1.0) | Now |
|---|---|
| `<prefix>netbird_group_sync_last_success_seconds` | `<prefix>netbird_group_sync_last_success_timestamp_seconds` |
| `<prefix>netbird_group_sync_credential_expiry_seconds{credential}` | `<prefix>netbird_group_sync_credential_expiry_timestamp_seconds{credential}` |

`checks.x86_64-linux.group-sync` runs `promtool check metrics` over the metrics of the successful run.

## v0.1.0 – 2026-12-01

First release: exit node with filtered forwarding, forward filter, and the Pocket ID to NetBird group sync.
