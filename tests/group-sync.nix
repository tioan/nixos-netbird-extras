# The group sync (../pkgs/netbird-group-sync.py) against stand-ins for
# Pocket ID (HTTPS, own CA) and the NetBird API, no VM:
#  - late: both servers come up a few seconds after the run started, as
#    after a mesh or netbird-server restart - the run retries the refused
#    connections, succeeds and writes its metrics, which promtool checks.
#    Pocket ID 3 here: the user list is under /api/admin/users only.
#  - v2: Pocket ID 2.x, /api/admin/users answers 404 - the run takes
#    /api/users instead.
#  - fenced: /api/admin/users answers 403 (a proxy rule without the new
#    path) - the run fails instead of trying the other path.
#  - gone: Pocket ID's mesh name never resolves (the build sandbox has no
#    DNS) - the run retries for CONNECT_RETRY_SECONDS, then fails and writes
#    no metrics, so a staleness alert and the failed unit still show it.
{ pkgs }:
let
  sync = pkgs.callPackage ../pkgs/netbird-group-sync.nix { };

  config = pkgs.writeText "group-sync.json" (
    builtins.toJSON {
      groups = [
        {
          name = "members";
          netbird_id = "nb-members";
          pocketid_id = "pi-members";
        }
      ];
      required_groups = [ "members" ];
      people.alice = {
        pocketid_id = "pi-alice";
        netbird_id = "nb-alice";
      };
      sync_user_id = "nb-sync";
    }
  );

  # Answers just the GETs the sync makes, with alice already in sync. The
  # last argument picks Pocket ID's user list: v3, v2 or fenced (as above).
  server = pkgs.writers.writePython3 "fake-apis" { flakeIgnore = [ "E501" ]; } ''
    import json
    import ssl
    import sys
    import threading
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    cert, key, pocketid_port, netbird_port, version = sys.argv[1:6]
    page = {"pagination": {"totalPages": 1}}
    routes = {
        "/api/users" if version == "v2" else "/api/admin/users": {**page, "data": [{"id": "pi-alice", "username": "alice", "userGroups": [{"id": "pi-members"}], "disabled": False}]},
        "/api/api-keys": {**page, "data": [{"expiresAt": "2030-01-01T00:00:00Z"}]},
    }
    netbird_routes = {
        "/api/users": [{"id": "nb-alice", "role": "user", "auto_groups": ["nb-members"], "is_blocked": False}],
        "/api/users/nb-sync/tokens": [{"expiration_date": "2030-01-01T00:00:00.123456789Z"}],
    }


    def handler(table):
        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                path = self.path.split("?")[0]
                body = table.get(path)
                status = 200 if body is not None else 404
                if version == "fenced" and path == "/api/admin/users":
                    status = 403
                print(status, path, flush=True)
                self.send_response(status)
                self.end_headers()
                self.wfile.write(json.dumps(body).encode())

            def log_message(self, *args):
                pass
        return H


    pocketid = ThreadingHTTPServer(("127.0.0.1", int(pocketid_port)), handler(routes))
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(cert, key)
    pocketid.socket = tls.wrap_socket(pocketid.socket, server_side=True)
    netbird = ThreadingHTTPServer(("127.0.0.1", int(netbird_port)), handler(netbird_routes))
    threading.Thread(target=netbird.serve_forever, daemon=True).start()
    print("serving", flush=True)
    pocketid.serve_forever()
  '';
in
pkgs.runCommand "netbird-group-sync-retry"
  {
    nativeBuildInputs = [
      pkgs.openssl
      pkgs.coreutils
      pkgs.prometheus.cli
    ];
  }
  ''
    set -euo pipefail
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 \
      -subj /CN=test-ca -addext basicConstraints=critical,CA:TRUE \
      -addext keyUsage=critical,keyCertSign,cRLSign -keyout ca.key -out ca.pem 2>/dev/null
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -subj /CN=auth.test -keyout srv.key -out srv.csr 2>/dev/null
    printf 'subjectAltName=DNS:auth.test\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n' > ext
    openssl x509 -req -in srv.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 1 \
      -extfile ext -out srv.pem 2>/dev/null

    mkdir creds
    echo token > creds/netbird-token
    echo key > creds/pocketid-key
    export CONFIG=${config} CREDENTIALS_DIRECTORY=$PWD/creds CA_FILE=$PWD/ca.pem \
      NETBIRD_API=http://127.0.0.1:18095 POCKETID_HOST=auth.test:18443 \
      CONNECT_RETRY_SECONDS=20 METRIC_PREFIX=test_

    echo "== late: servers start 3 s after the run"
    ( sleep 3; exec ${server} srv.pem srv.key 18443 18095 v3 ) > server.log 2>&1 &
    pid=$!
    rc=0
    METRICS_FILE=$PWD/late.prom POCKETID_CONNECT=127.0.0.1 ${sync}/bin/netbird-group-sync > late.log 2>&1 || rc=$?
    kill $pid
    wait $pid || true
    cat late.log
    [ "$rc" -eq 0 ] || { echo "FAIL: late run exited $rc"; exit 1; }
    grep -q '^retry: 127.0.0.1:18443: ConnectionRefusedError' late.log \
      || { echo "FAIL: no retry logged"; exit 1; }
    grep -q '^test_netbird_group_sync_last_success_timestamp_seconds ' late.prom \
      || { echo "FAIL: no success metric"; exit 1; }
    grep -q '^test_netbird_group_sync_credential_expiry_timestamp_seconds{credential="pocketid"} 1893456000$' late.prom \
      || { echo "FAIL: no Pocket ID expiry metric"; exit 1; }
    # Format and promtool's lint (HELP, TYPE, naming).
    promtool check metrics < late.prom
    ! grep -q ' /api/users$' <(grep '^404' server.log) \
      || { echo "FAIL: 2.x path asked on Pocket ID 3"; exit 1; }

    echo "== v2: the user list under its 2.x path"
    ${server} srv.pem srv.key 18443 18095 v2 > v2-server.log 2>&1 &
    pid=$!
    rc=0
    METRICS_FILE=$PWD/v2.prom POCKETID_CONNECT=127.0.0.1 ${sync}/bin/netbird-group-sync > v2.log 2>&1 || rc=$?
    kill $pid
    wait $pid || true
    cat v2.log v2-server.log
    [ "$rc" -eq 0 ] || { echo "FAIL: v2 run exited $rc"; exit 1; }
    grep -q '^404 /api/admin/users$' v2-server.log \
      || { echo "FAIL: the 3.x path was not tried first"; exit 1; }
    grep -q '^test_netbird_group_sync_last_success_timestamp_seconds ' v2.prom \
      || { echo "FAIL: no success metric on 2.x"; exit 1; }

    echo "== fenced: 403 on the 3.x path is an error, not a 2.x server"
    ${server} srv.pem srv.key 18443 18095 fenced > fenced-server.log 2>&1 &
    pid=$!
    rc=0
    METRICS_FILE=$PWD/fenced.prom POCKETID_CONNECT=127.0.0.1 ${sync}/bin/netbird-group-sync > fenced.log 2>&1 || rc=$?
    kill $pid
    wait $pid || true
    cat fenced.log
    [ "$rc" -ne 0 ] || { echo "FAIL: fenced run succeeded"; exit 1; }
    grep -q 'GET /api/admin/users.*HTTP 403' fenced.log \
      || { echo "FAIL: no 403 in the log"; exit 1; }
    [ ! -e fenced.prom ] || { echo "FAIL: metrics written after a fenced run"; exit 1; }

    echo "== gone: the mesh name never resolves"
    start=$(date +%s)
    rc=0
    METRICS_FILE=$PWD/gone.prom POCKETID_CONNECT=pocketid.mesh.invalid CONNECT_RETRY_SECONDS=3 \
      ${sync}/bin/netbird-group-sync > gone.log 2>&1 || rc=$?
    took=$(( $(date +%s) - start ))
    cat gone.log
    [ "$rc" -ne 0 ] || { echo "FAIL: gone run succeeded"; exit 1; }
    grep -q 'socket.gaierror' gone.log || { echo "FAIL: not a resolver error"; exit 1; }
    grep -q '^retry: pocketid.mesh.invalid:18443: gaierror' gone.log \
      || { echo "FAIL: resolver error not retried"; exit 1; }
    [ ! -e gone.prom ] || { echo "FAIL: metrics written after a failed run"; exit 1; }
    [ "$took" -ge 2 ] && [ "$took" -le 10 ] || { echo "FAIL: gave up after $took s, not ~3"; exit 1; }

    echo ok > $out
  ''
