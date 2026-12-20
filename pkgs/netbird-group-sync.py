# Carry Pocket ID's group memberships and disabled flags over to NetBird
# users: for every managed person, the NetBird user's auto_groups get the
# person groups of the Pocket ID groups the person is in, and is_blocked
# follows Pocket ID's disabled flag. Run by the group-sync module
# (services.netbirdGroupSync) on a timer.
#
# Only the person groups (CONFIG's "groups") and only the people listed
# there are touched; any other group in a user's auto_groups stays where it
# is, behind the person groups. A person in none of the required groups is
# left alone and fails the run.
#
# Also exported as metrics: Pocket ID users in a required group but missing
# from the people list, and when this sync's own NetBird token(s) and
# Pocket ID key(s) expire. Metrics go to METRICS_FILE; the unit publishes
# them only after a run that exited 0, so the last-success time stays put
# on failure.
#
# Environment: CONFIG (JSON, see the README), NETBIRD_API (http://host:port),
# POCKETID_HOST (name[:port] for TLS and Host), POCKETID_CONNECT (address to
# connect to instead; optional), CA_FILE, METRICS_FILE, METRIC_PREFIX,
# CONNECT_RETRY_SECONDS, TOKEN_USERS (JSON {"label": "netbird user id"}:
# more users whose token expiry to export), USER_AGENT, PEOPLE_SOURCE (where
# the people list is maintained, for messages), CREDENTIALS_DIRECTORY
# (systemd: netbird-token, pocketid-key).

import errno
import http.client
import json
import os
import re
import socket
import ssl
import sys
import time
from datetime import datetime
from pathlib import Path
from urllib.parse import quote, urlencode

TIMEOUT = 30

config = json.loads(Path(os.environ["CONFIG"]).read_text())
creds = Path(os.environ["CREDENTIALS_DIRECTORY"])
netbird_token = (creds / "netbird-token").read_text().strip()
pocketid_key = (creds / "pocketid-key").read_text().strip()
netbird_api = os.environ["NETBIRD_API"]
pocketid_host = os.environ["POCKETID_HOST"]
pocketid_connect = os.environ.get("POCKETID_CONNECT") or pocketid_host.split(":")[0]
tls = ssl.create_default_context(cafile=os.environ["CA_FILE"])
retry_seconds = float(os.environ.get("CONNECT_RETRY_SECONDS", "20"))
prefix = os.environ.get("METRIC_PREFIX", "")
user_agent = os.environ.get("USER_AGENT", "nixos-netbird-group-sync")
people_source = os.environ.get("PEOPLE_SOURCE", "the group sync's people list")
token_users = json.loads(os.environ.get("TOKEN_USERS") or "{}")

# Errors of a connection that could not be made at all - what a restarting
# mesh client (no DNS, no route) or a restarting server (refused) looks
# like. Timeouts, TLS and HTTP errors are not retried: those reached the
# other side and would not get better by asking again.
TRANSIENT_ERRNOS = {errno.ECONNREFUSED, errno.EHOSTUNREACH, errno.ENETUNREACH}


def log(msg):
    print(msg, flush=True)


def connect_with_retry(address, timeout):
    """socket.create_connection, retried with backoff while the error is
    transient and CONNECT_RETRY_SECONDS have not passed; then it raises."""
    deadline = time.monotonic() + retry_seconds
    delay, attempt = 0.5, 1
    while True:
        try:
            return socket.create_connection(address, timeout)
        except OSError as e:
            transient = isinstance(e, socket.gaierror) or e.errno in TRANSIENT_ERRNOS
            left = deadline - time.monotonic()
            if not transient or left <= 0:
                raise
            log(f"retry: {address[0]}:{address[1]}: {type(e).__name__}: {e} (attempt {attempt})")
            # The last wait ends at the deadline, for one attempt right there.
            time.sleep(min(delay, left))
            delay, attempt = min(delay * 2, 4), attempt + 1


class RetryingHTTPConnection(http.client.HTTPConnection):
    def connect(self):
        self.sock = connect_with_retry((self.host, self.port), self.timeout)


class PinnedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPS to `host` (SNI, certificate, Host header), but over a TCP
    connection to `connect_to`."""

    def __init__(self, host, connect_to, **kwargs):
        super().__init__(host, **kwargs)
        self.connect_to = connect_to

    def connect(self):
        sock = connect_with_retry((self.connect_to, self.port), self.timeout)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)


class HTTPStatusError(RuntimeError):
    """An answer with an HTTP status of 300 or more."""

    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def call(conn, method, path, headers, body=None):
    # http.client sends no User-Agent of its own, and WAFs (CrowdSec's AppSec
    # among them) flag requests without one.
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers = {**headers, "Content-Type": "application/json"}
    try:
        conn.request(method, path, body=data, headers={**headers, "Accept": "application/json", "User-Agent": user_agent})
        resp = conn.getresponse()
        payload = resp.read()
    finally:
        conn.close()
    if resp.status >= 300:
        raise HTTPStatusError(resp.status, f"{method} {path}: HTTP {resp.status} {payload[:300]!r}")
    return json.loads(payload) if payload else None


def netbird(method, path, body=None):
    host, port = netbird_api.removeprefix("http://").split(":")
    conn = RetryingHTTPConnection(host, int(port), timeout=TIMEOUT)
    return call(conn, method, "/api" + path, {"Authorization": f"Token {netbird_token}"}, body)


def pocketid(path):
    conn = PinnedHTTPSConnection(pocketid_host, pocketid_connect, context=tls, timeout=TIMEOUT)
    return call(conn, "GET", "/api" + path, {"X-API-Key": pocketid_key})


def pocketid_list(path):
    items, page = [], 1
    while True:
        res = pocketid(f"{path}?" + urlencode({"pagination[limit]": 100, "pagination[page]": page}))
        items += res["data"]
        if page >= res["pagination"]["totalPages"]:
            return items
        page += 1


def pocketid_user_list():
    """Every Pocket ID user. Pocket ID 3 has the list under /api/admin/users;
    2.x does not know that path (404) and has it under /api/users."""
    try:
        return pocketid_list("/admin/users")
    except HTTPStatusError as e:
        if e.status != 404:
            raise
    return pocketid_list("/users")


def epoch(stamp):
    """RFC 3339 from Go (up to nanoseconds, maybe "Z") -> Unix time."""
    stamp = re.sub(r"(\.\d{6})\d+", r"\1", stamp).replace("Z", "+00:00")
    return int(datetime.fromisoformat(stamp).timestamp())


def label(value):
    return value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")


groups = config["groups"]
group_name = {g["netbird_id"]: g["name"] for g in groups}
person_ids = set(group_name)
required = {g["pocketid_id"] for g in groups if g["name"] in config["required_groups"]}
managed = {p["pocketid_id"] for p in config["people"].values()}
errors = 0

pocketid_users = {u["id"]: u for u in pocketid_user_list()}
netbird_users = {u["id"]: u for u in netbird("GET", "/users")}

changed = 0
for key, person in sorted(config["people"].items()):
    pu = pocketid_users.get(person["pocketid_id"])
    nu = netbird_users.get(person["netbird_id"])
    if pu is None or nu is None:
        log(f"error: {key}: not found in {'Pocket ID' if pu is None else 'NetBird'}")
        errors += 1
        continue
    member_of = {g["id"] for g in pu.get("userGroups") or []}
    if not member_of & required:
        log(f"error: {key} is in neither {' nor '.join(config['required_groups'])} in Pocket ID - left unchanged")
        errors += 1
        continue

    # The person groups in CONFIG's order, followed by whatever else the
    # user has.
    current = nu.get("auto_groups") or []
    wanted = [g["netbird_id"] for g in groups if g["pocketid_id"] in member_of]
    wanted += [g for g in current if g not in person_ids]
    blocked = bool(pu.get("disabled"))
    if wanted == current and blocked == bool(nu.get("is_blocked")):
        continue

    added = [group_name.get(g, g) for g in wanted if g not in current]
    removed = [group_name.get(g, g) for g in current if g not in wanted]
    what = []
    if added:
        what.append("+" + ",".join(added))
    if removed:
        what.append("-" + ",".join(removed))
    if not added and not removed and wanted != current:
        what.append("reordered")
    if blocked != bool(nu.get("is_blocked")):
        what.append("blocked" if blocked else "unblocked")
    try:
        netbird("PUT", f"/users/{quote(nu['id'])}", {
            "role": nu["role"],
            "auto_groups": wanted,
            "is_blocked": blocked,
        })
    except RuntimeError as e:
        log(f"error: {key}: {e}")
        errors += 1
        continue
    log(f"{key}: {' '.join(what)}")
    changed += 1

# Pocket ID users who can log in to NetBird but are not in the people
# list, so this sync gives them no person groups.
unmanaged = sorted(
    u["username"] for u in pocketid_users.values()
    if u["id"] not in managed and {g["id"] for g in u.get("userGroups") or []} & required
)
for name in unmanaged:
    log(f"warning: {name} is in {' or '.join(config['required_groups'])} in Pocket ID but not in {people_source}")

# The earliest expiry of each credential: the service user's NetBird tokens
# and the Pocket ID user's API keys (old ones left behind count too), and
# the tokens of TOKEN_USERS, read with the sync's admin token.
expiry = {}
tokens = netbird("GET", f"/users/{quote(config['sync_user_id'])}/tokens")
if tokens:
    expiry["netbird"] = min(epoch(t["expiration_date"]) for t in tokens)
for name, user_id in sorted(token_users.items()):
    tokens = netbird("GET", f"/users/{quote(user_id)}/tokens")
    if tokens:
        expiry[name] = min(epoch(t["expiration_date"]) for t in tokens)
keys = pocketid_list("/api-keys")
if keys:
    expiry["pocketid"] = min(epoch(k["expiresAt"]) for k in keys)

# Runs every minute: a summary only when there is something to read.
if changed or errors:
    log(f"done: {changed} of {len(config['people'])} people updated, {errors} errors")

metrics = [
    f"# HELP {prefix}netbird_group_sync_last_success_timestamp_seconds Unix time of the last group sync run without errors.",
    f"# TYPE {prefix}netbird_group_sync_last_success_timestamp_seconds gauge",
    f"{prefix}netbird_group_sync_last_success_timestamp_seconds {int(time.time())}",
    f"# HELP {prefix}netbird_group_sync_credential_expiry_timestamp_seconds Unix time the group sync's credential expires.",
    f"# TYPE {prefix}netbird_group_sync_credential_expiry_timestamp_seconds gauge",
]
metrics += [f'{prefix}netbird_group_sync_credential_expiry_timestamp_seconds{{credential="{label(c)}"}} {t}' for c, t in sorted(expiry.items())]
metrics += [
    f"# HELP {prefix}netbird_group_sync_unmanaged_person Pocket ID user in a required group but not in {label(people_source)}.",
    f"# TYPE {prefix}netbird_group_sync_unmanaged_person gauge",
]
metrics += [f'{prefix}netbird_group_sync_unmanaged_person{{username="{label(n)}"}} 1' for n in unmanaged]
Path(os.environ["METRICS_FILE"]).write_text("\n".join(metrics) + "\n")

sys.exit(1 if errors else 0)
