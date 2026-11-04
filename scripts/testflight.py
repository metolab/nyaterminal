"""After an upload: waits for App Store Connect to process the build, answers its export compliance, sets what to test, and with
--external puts it in the Public group and submits it for Beta App Review. Called by scripts/release-ios.sh; standard library only.

    ASC_KEY_PATH=… ASC_KEY_ID=… ASC_ISSUER_ID=… python3 -I scripts/testflight.py BUILD_NUMBER [--external] [--notes FILE]

Export compliance: the app's SSH is standard encryption, through its own OpenSSL and libssh2, and it is not on the French store.
App Store Connect takes no declaration for that and so gives no code for the Info.plist; each build is answered here instead.
FILE holds what to test, a "zh-Hans:" and an "en-US:" paragraph.
"""
import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

BUNDLE_ID = "moe.lyn.nyaterminal"
PUBLIC_GROUP = "Public"
API = "https://api.appstoreconnect.apple.com"


def log(*parts):
    print(time.strftime("%H:%M:%S"), *parts, flush=True)


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def raw_signature(der: bytes) -> bytes:
    """openssl's DER ECDSA signature as the r || s a JWT wants."""
    index = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    out = b""
    for _ in range(2):
        length = der[index + 1]
        out += der[index + 2:index + 2 + length].lstrip(b"\x00").rjust(32, b"\x00")
        index += 2 + length
    return out


def token() -> str:
    now = int(time.time())
    header = b64(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}).encode())
    claims = b64(json.dumps({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1200,
                             "aud": "appstoreconnect-v1"}).encode())
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", os.environ["ASC_KEY_PATH"]],
                         input=f"{header}.{claims}".encode(), capture_output=True, check=True).stdout
    return f"{header}.{claims}.{b64(raw_signature(der))}"


def call(method: str, path: str, body=None):
    request = urllib.request.Request(API + path, method=method,
                                     data=json.dumps(body).encode() if body is not None else None)
    request.add_header("Authorization", "Bearer " + token())
    if body is not None:
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request) as response:
            text = response.read()
            return response.status, json.loads(text) if text else None
    except urllib.error.HTTPError as error:
        text = error.read()
        try:
            return error.code, json.loads(text)
        except ValueError:
            return error.code, text.decode(errors="replace")


def get(path: str):
    status, result = call("GET", path)
    if status >= 300:
        sys.exit(f"GET {path}: {status} {result}")
    return result["data"]


def detail(result) -> str:
    try:
        return result["errors"][0]["detail"]
    except (TypeError, KeyError, IndexError):
        return str(result)


def notes(path):
    if not path:
        return {}
    texts, locale = {}, None
    for line in open(path, encoding="utf-8").read().splitlines():
        for candidate in ("zh-Hans", "en-US"):
            if line.startswith(candidate + ":"):
                locale, line = candidate, line[len(candidate) + 1:]
        if locale:
            texts[locale] = (texts.get(locale, "") + "\n" + line).strip()
    return texts


def main():
    args = sys.argv[1:]
    if not args:
        sys.exit(__doc__)
    number, external = args[0], "--external" in args
    notes_file = args[args.index("--notes") + 1] if "--notes" in args else None
    app = get(f"/v1/apps?filter[bundleId]={BUNDLE_ID}")[0]["id"]

    deadline = time.time() + 3600
    build = None
    while time.time() < deadline:
        found = get(f"/v1/builds?filter[app]={app}&filter[version]={number}&fields[builds]=processingState")
        state = found[0]["attributes"]["processingState"] if found else "not listed yet"
        log("build", number, state)
        if state in ("FAILED", "INVALID"):
            sys.exit(f"App Store Connect could not process build {number}")
        if state == "VALID":
            build = found[0]["id"]
            break
        time.sleep(30)
    if not build:
        sys.exit("build processing timed out")

    answered = get(f"/v1/builds/{build}?fields[builds]=usesNonExemptEncryption")["attributes"]["usesNonExemptEncryption"]
    if answered is None:
        status, result = call("PATCH", f"/v1/builds/{build}", {"data": {
            "type": "builds", "id": build, "attributes": {"usesNonExemptEncryption": True}}})
        if status >= 300:
            sys.exit(f"export compliance: {status} {detail(result)}")
        log("export compliance answered: standard encryption, not on the French store")
    else:
        log("export compliance already answered:", "uses" if answered else "no", "non-exempt encryption")

    texts = notes(notes_file)
    for item in get(f"/v1/builds/{build}/betaBuildLocalizations"):
        locale = item["attributes"]["locale"]
        if locale in texts:
            status, result = call("PATCH", f"/v1/betaBuildLocalizations/{item['id']}", {"data": {
                "type": "betaBuildLocalizations", "id": item["id"], "attributes": {"whatsNew": texts[locale]}}})
            log("what to test", locale, "set" if status < 300 else detail(result))

    while time.time() < deadline:
        state = get(f"/v1/builds/{build}/buildBetaDetail")["attributes"]
        if state["externalBuildState"] != "MISSING_EXPORT_COMPLIANCE":
            break
        time.sleep(15)
    log("internal testing:", state["internalBuildState"])
    if not external:
        return

    group = next(g for g in get(f"/v1/apps/{app}/betaGroups") if g["attributes"]["name"] == PUBLIC_GROUP)
    status, result = call("POST", f"/v1/betaGroups/{group['id']}/relationships/builds",
                          {"data": [{"type": "builds", "id": build}]})
    log("Public group", "added" if status < 300 else detail(result))
    status, result = call("POST", "/v1/betaAppReviewSubmissions", {"data": {
        "type": "betaAppReviewSubmissions", "relationships": {"build": {"data": {"type": "builds", "id": build}}}}})
    if status < 300:
        log("submitted for Beta App Review; public link:", group["attributes"].get("publicLink"))
    else:
        log("not submitted for review:", detail(result))


if __name__ == "__main__":
    main()
