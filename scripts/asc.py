#!/usr/bin/env python3
"""scripts/asc.py - App Store Connect helper for scripts/testflight.sh (#1317, I2).

Key material arrives on STDIN as JSON (the output of `hub secret --format json`):
  {"APPSTORE_CONNECT_KEY_ID": "...", "APPSTORE_CONNECT_ISSUER_ID": "...",
   "APPSTORE_CONNECT_KEY_P8": "-----BEGIN PRIVATE KEY-----..."}
It is never read from argv or env and never written to disk or logs.

Commands:
  preflight  read-only checks: GET /v1/apps?filter[bundleId]=<bundle> and the bundle id's
             team (seedId). Prints key_id=, issuer_id=, team_id= lines (none is secret).
             Exit 0 ok, 3 auth rejected (401/403), 4 no app record, 5 anything else.
  p8         print the .p8 PEM to stdout (to be piped into ssh, nothing else).
  --self-test  offline unit test against a local HTTP server and a throwaway key.

ES256 signing uses `cryptography` (present on fd-dev). ASC_API_BASE overrides the API host
for tests only.
"""
import base64
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BUNDLE_ID = "dev.flavordrake.mobissh"
API_BASE = os.environ.get("ASC_API_BASE", "https://api.appstoreconnect.apple.com")
EXIT_AUTH, EXIT_NO_APP, EXIT_OTHER = 3, 4, 5


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def make_jwt(key_id, issuer_id, p8_pem, now=None):
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature

    now = int(now if now is not None else time.time())
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    payload = {"iss": issuer_id, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}
    signing_input = (
        b64url(json.dumps(header, separators=(",", ":")).encode())
        + "."
        + b64url(json.dumps(payload, separators=(",", ":")).encode())
    )
    key = serialization.load_pem_private_key(p8_pem.encode(), password=None)
    r, s = decode_dss_signature(key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256())))
    return signing_input + "." + b64url(r.to_bytes(32, "big") + s.to_bytes(32, "big"))


def load_secrets(raw):
    d = json.loads(raw)
    return (
        d["APPSTORE_CONNECT_KEY_ID"],
        d["APPSTORE_CONNECT_ISSUER_ID"],
        d["APPSTORE_CONNECT_KEY_P8"],
    )


def api_get(path, token):
    req = urllib.request.Request(API_BASE + path, headers={"Authorization": "Bearer " + token})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.load(resp)


def preflight(raw):
    key_id, issuer_id, p8 = load_secrets(raw)
    token = make_jwt(key_id, issuer_id, p8)
    q = urllib.parse.quote(BUNDLE_ID)
    try:
        apps = api_get("/v1/apps?filter[bundleId]=" + q, token)
        if not apps.get("data"):
            return EXIT_NO_APP, "no App Store Connect app record for " + BUNDLE_ID
        ids = api_get("/v1/bundleIds?filter[identifier]=" + q, token)
    except urllib.error.HTTPError as e:
        if e.code in (401, 403):
            return EXIT_AUTH, "App Store Connect rejected the key (HTTP %d)" % e.code
        return EXIT_OTHER, "App Store Connect HTTP %d" % e.code
    except (urllib.error.URLError, OSError) as e:
        return EXIT_OTHER, "App Store Connect unreachable: %s" % e
    team = ""
    for item in ids.get("data", []):
        if item.get("attributes", {}).get("identifier") == BUNDLE_ID:
            team = item["attributes"].get("seedId", "")
    if not team:
        return EXIT_OTHER, "bundle id %s has no team (seedId)" % BUNDLE_ID
    return 0, "key_id=%s\nissuer_id=%s\nteam_id=%s" % (key_id, issuer_id, team)


def encryption(raw):
    """List the app's export-compliance declarations (not secret: state, exempt, code)."""
    key_id, issuer_id, p8 = load_secrets(raw)
    token = make_jwt(key_id, issuer_id, p8)
    try:
        apps = api_get("/v1/apps?filter[bundleId]=" + urllib.parse.quote(BUNDLE_ID), token)
        if not apps.get("data"):
            return EXIT_NO_APP, "no App Store Connect app record for " + BUNDLE_ID
        decls = api_get("/v1/appEncryptionDeclarations?filter[app]=" + apps["data"][0]["id"], token)
    except urllib.error.HTTPError as e:
        return (EXIT_AUTH if e.code in (401, 403) else EXIT_OTHER), "App Store Connect HTTP %d" % e.code
    except (urllib.error.URLError, OSError) as e:
        return EXIT_OTHER, "App Store Connect unreachable: %s" % e
    keys = ("appEncryptionDeclarationState", "usesEncryption", "exempt", "containsProprietaryCryptography",
            "containsThirdPartyCryptography", "availableOnFrenchStore", "codeValue", "createdDate")
    lines = [" ".join("%s=%s" % (k, d.get("attributes", {}).get(k)) for k in keys) for d in decls.get("data", [])]
    return 0, "\n".join(lines) or "no encryption declarations"


def self_test():
    import http.server
    import threading

    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature

    priv = ec.generate_private_key(ec.SECP256R1())
    pem = priv.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    ).decode()
    jwt = make_jwt("KID1", "ISS1", pem, now=1000)
    h, p, s = jwt.split(".")
    pad = lambda x: x + "=" * (-len(x) % 4)
    assert json.loads(base64.urlsafe_b64decode(pad(h))) == {"alg": "ES256", "kid": "KID1", "typ": "JWT"}
    claims = json.loads(base64.urlsafe_b64decode(pad(p)))
    assert claims == {"iss": "ISS1", "iat": 1000, "exp": 1600, "aud": "appstoreconnect-v1"}, claims
    sig = base64.urlsafe_b64decode(pad(s))
    assert len(sig) == 64
    der = encode_dss_signature(int.from_bytes(sig[:32], "big"), int.from_bytes(sig[32:], "big"))
    priv.public_key().verify(der, (h + "." + p).encode(), ec.ECDSA(hashes.SHA256()))

    mode = {"v": "ok"}

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            assert self.headers["Authorization"].startswith("Bearer ")
            if mode["v"] in ("401", "403"):
                self.send_response(int(mode["v"]))
                self.end_headers()
                return
            if mode["v"] == "500":
                self.send_response(500)
                self.end_headers()
                return
            if "/v1/apps" in self.path:
                body = {"data": [] if mode["v"] == "noapp" else [{"id": "1"}]}
            else:
                body = {"data": [{"attributes": {"identifier": BUNDLE_ID, "seedId": "TEAM123"}}]}
            raw = json.dumps(body).encode()
            self.send_response(200)
            self.end_headers()
            self.wfile.write(raw)

    srv = http.server.HTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    global API_BASE
    API_BASE = "http://127.0.0.1:%d" % srv.server_port
    raw = json.dumps(
        {
            "APPSTORE_CONNECT_KEY_ID": "KID1",
            "APPSTORE_CONNECT_ISSUER_ID": "ISS1",
            "APPSTORE_CONNECT_KEY_P8": pem,
        }
    )
    for v, want in (("ok", 0), ("401", EXIT_AUTH), ("403", EXIT_AUTH), ("noapp", EXIT_NO_APP), ("500", EXIT_OTHER)):
        mode["v"] = v
        rc, msg = preflight(raw)
        assert rc == want, (v, rc, msg)
        assert "BEGIN" not in msg
    mode["v"] = "ok"
    assert preflight(raw)[1] == "key_id=KID1\nissuer_id=ISS1\nteam_id=TEAM123"
    srv.shutdown()
    print("asc.py self-test ok")


def main(argv):
    if argv[1:] == ["--self-test"]:
        self_test()
        return 0
    if argv[1:] == ["preflight"]:
        rc, msg = preflight(sys.stdin.read())
        print(msg, file=sys.stdout if rc == 0 else sys.stderr)
        return rc
    if argv[1:] == ["p8"]:
        sys.stdout.write(load_secrets(sys.stdin.read())[2])
        return 0
    if argv[1:] == ["encryption"]:
        rc, msg = encryption(sys.stdin.read())
        print(msg, file=sys.stdout if rc == 0 else sys.stderr)
        return rc
    print("usage: asc.py preflight|encryption|p8|--self-test (secrets JSON on stdin)", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
