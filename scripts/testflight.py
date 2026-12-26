#!/usr/bin/env python3
"""App Store Connect TestFlight helper for NyaTerminal iOS (v2).

Standard library only (requires `openssl` on PATH).

Preflight check (verify Bundle ID, App Store Connect App record & strict build monotonicity):
    ASC_KEY_PATH=…/AuthKey_XXXX.p8 ASC_KEY_ID=XXXX ASC_ISSUER_ID=… \
        python3 -I scripts/testflight.py --check [--bundle-id moe.lyn.nyaterminal.v2.ios] [--expect-build 20]

Post-upload automation (called by scripts/release-ios.sh):
    ASC_KEY_PATH=… ASC_KEY_ID=… ASC_ISSUER_ID=… \
        python3 -I scripts/testflight.py BUILD_NUMBER [--bundle-id ID] [--external] [--group Public] [--notes FILE]

Export compliance is answered by Info.plist's ITSAppUsesNonExemptEncryption=false,
so App Store Connect does not pause waiting for manual confirmation.
FILE holds "What to Test" paragraphs starting with "zh-Hans:" and/or "en-US:".
"""
import argparse
import base64
import http.client
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_BUNDLE_ID = "moe.lyn.nyaterminal.v2.ios"
DEFAULT_PUBLIC_GROUP = "Public"
API = "https://api.appstoreconnect.apple.com"
HTTP_TIMEOUT_SECONDS = 30

_CACHED_JWT: str | None = None
_CACHED_JWT_MONO_EXP: float = 0.0
_CACHED_JWT_WALL_EXP: float = 0.0


def log(*parts):
    print(time.strftime("%H:%M:%S"), *parts, flush=True)


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def raw_signature(der: bytes) -> bytes:
    """Convert openssl's DER ECDSA signature into raw r || s (64 bytes) for ES256 JWT."""
    index = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    out = b""
    for _ in range(2):
        length = der[index + 1]
        value = der[index + 2 : index + 2 + length].lstrip(b"\x00")
        out += value.rjust(32, b"\x00")
        index += 2 + length
    return out


def invalidate_token_cache() -> None:
    global _CACHED_JWT, _CACHED_JWT_MONO_EXP, _CACHED_JWT_WALL_EXP
    _CACHED_JWT = None
    _CACHED_JWT_MONO_EXP = 0.0
    _CACHED_JWT_WALL_EXP = 0.0


def token() -> str:
    """Returns a cached ES256 App Store Connect JWT (refreshed every ~15 min, sleep-safe)."""
    global _CACHED_JWT, _CACHED_JWT_MONO_EXP, _CACHED_JWT_WALL_EXP
    now_monotonic = time.monotonic()
    now_wall = time.time()
    if (
        _CACHED_JWT is not None
        and now_monotonic < _CACHED_JWT_MONO_EXP
        and now_wall < _CACHED_JWT_WALL_EXP
    ):
        return _CACHED_JWT

    for var in ("ASC_KEY_PATH", "ASC_KEY_ID", "ASC_ISSUER_ID"):
        if not os.environ.get(var):
            sys.exit(f"missing required environment variable: {var}")
    now = int(now_wall)
    header = b64(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}).encode())
    claims = b64(
        json.dumps(
            {
                "iss": os.environ["ASC_ISSUER_ID"],
                "iat": now,
                "exp": now + 1200,
                "aud": "appstoreconnect-v1",
            }
        ).encode()
    )
    der = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", os.environ["ASC_KEY_PATH"]],
        input=f"{header}.{claims}".encode(),
        capture_output=True,
        check=True,
    ).stdout
    _CACHED_JWT = f"{header}.{claims}.{b64(raw_signature(der))}"
    # Refresh 5 minutes before actual 20-minute JWT expiry (checking both monotonic & wall clock
    # so macOS system sleep cannot serve an expired token).
    _CACHED_JWT_MONO_EXP = now_monotonic + 900.0
    _CACHED_JWT_WALL_EXP = now_wall + 900.0
    return _CACHED_JWT


def call(method: str, path: str, body=None, retries: int = 4):
    payload = json.dumps(body).encode() if body is not None else None
    last_err: Exception | None = None
    refreshed_on_401 = False
    for attempt in range(1, retries + 1):
        request = urllib.request.Request(API + path, method=method, data=payload)
        request.add_header("Authorization", "Bearer " + token())
        if payload is not None:
            request.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(request, timeout=HTTP_TIMEOUT_SECONDS) as response:
                text = response.read()
                return response.status, json.loads(text) if text else None
        except urllib.error.HTTPError as error:
            text = error.read()
            if error.code == 401 and not refreshed_on_401 and attempt < retries:
                refreshed_on_401 = True
                invalidate_token_cache()
                log(f"ASC {method} {path} returned HTTP 401; refreshing JWT and retrying ({attempt}/{retries})")
                continue
            if error.code in (429, 500, 502, 503, 504) and attempt < retries:
                retry_after = error.headers.get("Retry-After") if error.headers else None
                delay = float(retry_after) if (retry_after and retry_after.isdigit()) else float(2 ** attempt)
                delay = min(max(delay, 1.0), 60.0)
                log(f"ASC {method} {path} returned HTTP {error.code}; retrying in {delay:.0f}s ({attempt}/{retries})")
                time.sleep(delay)
                continue
            try:
                return error.code, json.loads(text)
            except ValueError:
                return error.code, text.decode(errors="replace")
        except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError) as error:
            last_err = error
            if attempt < retries:
                delay = min(float(2 ** attempt), 30.0)
                log(f"ASC {method} {path} transient network error: {error}; retrying in {delay:.0f}s ({attempt}/{retries})")
                time.sleep(delay)
                continue
            raise
    assert last_err is not None
    raise last_err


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


def parse_notes(path: str | None) -> dict[str, str]:
    if not path:
        return {}
    texts: dict[str, str] = {}
    locale: str | None = None
    with open(path, encoding="utf-8") as handle:
        for line in handle.read().splitlines():
            for candidate in ("zh-Hans", "en-US"):
                if line.startswith(candidate + ":"):
                    locale, line = candidate, line[len(candidate) + 1 :]
            if locale:
                texts[locale] = (texts.get(locale, "") + "\n" + line).strip()
    return texts


def find_app(bundle_id: str) -> dict | None:
    q_bid = urllib.parse.quote(bundle_id, safe="")
    apps = get(f"/v1/apps?filter[bundleId]={q_bid}")
    exact = [a for a in apps if a["attributes"].get("bundleId") == bundle_id]
    return exact[0] if exact else None


def preflight(
    bundle_id: str,
    public_group: str,
    require_external: bool,
    expect_build: str | None = None,
) -> int:
    q_bid = urllib.parse.quote(bundle_id, safe="")
    log("checking Bundle ID in Developer Portal:", bundle_id)
    bundle_ids = get(f"/v1/bundleIds?filter[identifier]={q_bid}")
    exact_bid = [b for b in bundle_ids if b["attributes"].get("identifier") == bundle_id]
    if exact_bid:
        b = exact_bid[0]
        log("  Bundle ID OK:", b["attributes"]["identifier"], f"(name={b['attributes']['name']}, id={b['id']})")
    else:
        log("  Bundle ID NOT FOUND:", bundle_id)
        log("  -> Register it in Apple Developer Portal (Certificates, Identifiers & Profiles -> Identifiers)")
        log("     or allow Xcode automatic signing to register it before creating the App record.")

    log("checking App record in App Store Connect:", bundle_id)
    app = find_app(bundle_id)
    if not app:
        log("  App record NOT FOUND in App Store Connect for:", bundle_id)
        log("  -> Create a new iOS App in App Store Connect (Apps -> '+' -> New App)")
        log(f"     with Bundle ID '{bundle_id}' before uploading a build.")
        return 1
    app_id = app["id"]
    attrs = app["attributes"]
    log("  App record OK:", attrs.get("name"), f"(id={app_id}, sku={attrs.get('sku')}, bundleId={attrs.get('bundleId')})")

    builds = get(
        f"/v1/builds?filter[app]={app_id}&sort=-uploadedDate&limit=20"
        "&fields[builds]=version,processingState,uploadedDate"
    )
    max_existing_build = 0
    if builds:
        log("  Recent builds:")
        for item in builds[:5]:
            ba = item["attributes"]
            log(f"    build {ba.get('version')} ({ba.get('processingState')}, uploaded {ba.get('uploadedDate')})")
        for item in builds:
            v = str(item["attributes"].get("version") or "").strip()
            if v.isdigit():
                max_existing_build = max(max_existing_build, int(v))
    else:
        log("  Recent builds: none yet (first upload!)")

    if expect_build is not None:
        exp_str = expect_build.strip()
        if not exp_str.isdigit():
            log(f"  ERROR: expected build number '{exp_str}' is not a positive integer.")
            return 1
        exp_int = int(exp_str)
        if exp_int <= max_existing_build:
            log(
                f"  ERROR: CURRENT_PROJECT_VERSION ({exp_int}) must be strictly greater than "
                f"existing App Store Connect max build ({max_existing_build})."
            )
            return 1
        log(f"  Build monotonicity OK: target {exp_int} > existing max {max_existing_build}")

    groups = get(f"/v1/apps/{app_id}/betaGroups")
    if groups:
        log("  TestFlight beta groups:")
        for g in groups:
            ga = g["attributes"]
            kind = "internal" if ga.get("isInternalGroup") else "external"
            link = ga.get("publicLink") or "-"
            log(f"    - {ga.get('name')} ({kind}, publicLink={link})")
    else:
        log("  TestFlight beta groups: none yet")

    if require_external and not any(g["attributes"].get("name") == public_group for g in groups):
        log(f"  WARNING: external beta group '{public_group}' does not exist yet in App Store Connect.")
        return 1

    return 0


def post_upload(build_number: str, bundle_id: str, external: bool, public_group: str, notes_file: str | None) -> None:
    app_obj = find_app(bundle_id)
    if not app_obj:
        sys.exit(
            f"App Store Connect app record not found for bundle ID '{bundle_id}'. "
            "Create the app in App Store Connect first."
        )
    app = app_obj["id"]

    deadline = time.time() + 3600
    build = None
    while time.time() < deadline:
        found = get(
            f"/v1/builds?filter[app]={app}&filter[version]={urllib.parse.quote(build_number, safe='')}"
            "&fields[builds]=processingState"
        )
        state = found[0]["attributes"]["processingState"] if found else "not listed yet"
        log("build", build_number, state)
        if state in ("FAILED", "INVALID"):
            sys.exit(f"App Store Connect could not process build {build_number} (state={state})")
        if state == "VALID":
            build = found[0]["id"]
            break
        time.sleep(30)
    if not build:
        sys.exit("build processing timed out")

    answered = get(f"/v1/builds/{build}?fields[builds]=usesNonExemptEncryption")["attributes"][
        "usesNonExemptEncryption"
    ]
    if answered is None:
        sys.exit(
            "export compliance is unanswered: Info.plist lacks ITSAppUsesNonExemptEncryption; "
            "answer it in App Store Connect"
        )
    log("export compliance:", "uses" if answered else "no", "non-exempt encryption")

    texts = parse_notes(notes_file)
    if texts:
        existing = {
            item["attributes"]["locale"]: item["id"]
            for item in get(f"/v1/builds/{build}/betaBuildLocalizations")
        }
        for locale, text in texts.items():
            if locale in existing:
                status, result = call(
                    "PATCH",
                    f"/v1/betaBuildLocalizations/{existing[locale]}",
                    {
                        "data": {
                            "type": "betaBuildLocalizations",
                            "id": existing[locale],
                            "attributes": {"whatsNew": text},
                        }
                    },
                )
            else:
                status, result = call(
                    "POST",
                    "/v1/betaBuildLocalizations",
                    {
                        "data": {
                            "type": "betaBuildLocalizations",
                            "attributes": {"locale": locale, "whatsNew": text},
                            "relationships": {"build": {"data": {"type": "builds", "id": build}}},
                        }
                    },
                )
            log("what to test", locale, "set" if status < 300 else detail(result))

    state = {}
    while time.time() < deadline:
        state = get(f"/v1/builds/{build}/buildBetaDetail")["attributes"]
        if state.get("externalBuildState") != "MISSING_EXPORT_COMPLIANCE":
            break
        time.sleep(15)
    log("internal testing:", state.get("internalBuildState"))
    if not external:
        return

    groups = get(f"/v1/apps/{app}/betaGroups")
    group = next((g for g in groups if g["attributes"].get("name") == public_group), None)
    if group is None:
        available = ", ".join(g["attributes"].get("name", "?") for g in groups) or "(none)"
        sys.exit(
            f"External TestFlight group '{public_group}' not found (available: {available}). "
            "Create it in App Store Connect -> TestFlight -> External Testing first."
        )

    status, result = call(
        "POST",
        f"/v1/betaGroups/{group['id']}/relationships/builds",
        {"data": [{"type": "builds", "id": build}]},
    )
    log(f"group '{public_group}':", "added" if status < 300 else detail(result))
    status, result = call(
        "POST",
        "/v1/betaAppReviewSubmissions",
        {"data": {"type": "betaAppReviewSubmissions", "relationships": {"build": {"data": {"type": "builds", "id": build}}}}},
    )
    if status < 300:
        log("submitted for Beta App Review; public link:", group["attributes"].get("publicLink"))
    else:
        log("not submitted for review:", detail(result))


def bootstrap(bundle_id: str, public_group: str, copy_from_bundle_id: str | None) -> int:
    """One-time TestFlight setup for a newly created App Store Connect app record."""
    app_obj = find_app(bundle_id)
    if not app_obj:
        log("App record NOT FOUND in App Store Connect for:", bundle_id)
        log("-> Create the iOS App in App Store Connect (Apps -> '+' -> New App) first.")
        return 1
    app_id = app_obj["id"]
    log("bootstrapping TestFlight for:", app_obj["attributes"].get("name"), f"(id={app_id}, bundleId={bundle_id})")

    contact = {}
    feedback_email = None
    if copy_from_bundle_id:
        src_app = find_app(copy_from_bundle_id)
        if src_app:
            src_id = src_app["id"]
            st, res = call("GET", f"/v1/apps/{src_id}/betaAppReviewDetail")
            if st < 300 and res and res.get("data"):
                attrs = res["data"].get("attributes", {})
                for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail"):
                    if attrs.get(k):
                        contact[k] = attrs[k]
            for loc in get(f"/v1/apps/{src_id}/betaAppLocalizations"):
                if loc["attributes"].get("feedbackEmail"):
                    feedback_email = loc["attributes"]["feedbackEmail"]
                    break

    groups = get(f"/v1/apps/{app_id}/betaGroups")
    by_name = {g["attributes"].get("name"): g for g in groups}

    internal_group = next((g for g in groups if g["attributes"].get("isInternalGroup")), None)
    if internal_group is None:
        st, res = call(
            "POST",
            "/v1/betaGroups",
            {
                "data": {
                    "type": "betaGroups",
                    "attributes": {
                        "name": "Internal",
                        "isInternalGroup": True,
                        "hasAccessToAllBuilds": True,
                        "feedbackEnabled": True,
                    },
                    "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
                }
            },
        )
        if st < 300:
            internal_group = res["data"]
            log("created Internal beta group:", internal_group["id"])
        else:
            log("could not create Internal group:", detail(res))
    else:
        log("Internal beta group already exists:", internal_group["attributes"].get("name"))

    if internal_group is not None:
        existing_testers = {
            t["attributes"].get("email")
            for t in get(f"/v1/betaGroups/{internal_group['id']}/betaTesters?limit=50")
        }
        for u in get("/v1/users?limit=20"):
            email = u["attributes"].get("username")
            if not email or email in existing_testers:
                continue
            st, res = call(
                "POST",
                "/v1/betaTesters",
                {
                    "data": {
                        "type": "betaTesters",
                        "attributes": {
                            "email": email,
                            "firstName": u["attributes"].get("firstName") or "",
                            "lastName": u["attributes"].get("lastName") or "",
                        },
                        "relationships": {
                            "betaGroups": {"data": [{"type": "betaGroups", "id": internal_group["id"]}]}
                        },
                    }
                },
            )
            log("internal tester", email, "added" if st < 300 else detail(res))

    if public_group not in by_name:
        st, res = call(
            "POST",
            "/v1/betaGroups",
            {
                "data": {
                    "type": "betaGroups",
                    "attributes": {
                        "name": public_group,
                        "isInternalGroup": False,
                        "publicLinkEnabled": True,
                        "publicLinkLimitEnabled": True,
                        "publicLinkLimit": 200,
                        "feedbackEnabled": True,
                    },
                    "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
                }
            },
        )
        if st < 300:
            log(f"created external group '{public_group}':", res["data"]["attributes"].get("publicLink"))
        else:
            log(f"could not create external group '{public_group}':", detail(res))
    else:
        log(f"external group '{public_group}' already exists:", by_name[public_group]["attributes"].get("publicLink"))

    descriptions = {
        "zh-Hans": (
            "NyaTerminal Next 是面向自托管 nyaterminald 与 nyaterminal-relay 的原生 iPhone、iPad 持久化终端客户端。"
            "支持端到端加密（E2EE）的局域网直连与 WSS 中继、基于 libghostty (Metal) 的高性能终端渲染、远程文件浏览与预览，以及 AI Agent 状态指示。\n\n"
            "需要配合您自己部署的 nyaterminald 主机与 nyaterminal-relay 使用。"
        ),
        "en-US": (
            "NyaTerminal Next is a native iPhone and iPad client for self-hosted nyaterminald hosts and nyaterminal-relay. "
            "It provides end-to-end encrypted LAN direct and WSS relay connections, Metal-accelerated terminal rendering powered by libghostty, remote file browsing & preview, and AI agent status indicators.\n\n"
            "Requires your own self-hosted nyaterminald host(s) and nyaterminal-relay."
        ),
    }
    existing_locs = {
        item["attributes"]["locale"]: item["id"]
        for item in get(f"/v1/apps/{app_id}/betaAppLocalizations")
    }
    for locale, desc in descriptions.items():
        attrs = {"description": desc}
        if feedback_email:
            attrs["feedbackEmail"] = feedback_email
        if locale in existing_locs:
            st, res = call(
                "PATCH",
                f"/v1/betaAppLocalizations/{existing_locs[locale]}",
                {"data": {"type": "betaAppLocalizations", "id": existing_locs[locale], "attributes": attrs}},
            )
        else:
            attrs["locale"] = locale
            st, res = call(
                "POST",
                "/v1/betaAppLocalizations",
                {
                    "data": {
                        "type": "betaAppLocalizations",
                        "attributes": attrs,
                        "relationships": {"app": {"data": {"type": "apps", "id": app_id}}},
                    }
                },
            )
        log("beta app localization", locale, "set" if st < 300 else detail(res))

    st, res = call("GET", f"/v1/apps/{app_id}/betaAppReviewDetail")
    if st < 300 and res and res.get("data"):
        detail_id = res["data"]["id"]
        review_attrs = {
            "demoAccountRequired": False,
            "notes": (
                "NyaTerminal Next is a client for self-hosted nyaterminald terminal daemons and a self-hosted "
                "nyaterminal-relay server operated by the user on their own infrastructure. There is no hosted "
                "account or backend operated by us. To connect, open Settings > Relay & Nodes, enter your "
                "self-hosted relay URL, and authorize the device via Passkey in the relay's web UI."
            ),
            **contact,
        }
        st2, res2 = call(
            "PATCH",
            f"/v1/betaAppReviewDetails/{detail_id}",
            {"data": {"type": "betaAppReviewDetails", "id": detail_id, "attributes": review_attrs}},
        )
        log("beta app review detail:", "updated" if st2 < 300 else detail(res2))
    else:
        log("beta app review detail not fetched:", detail(res))

    return 0


def main():
    parser = argparse.ArgumentParser(description="App Store Connect TestFlight helper for NyaTerminal iOS")
    parser.add_argument("build_number", nargs="?", help="CFBundleVersion of the uploaded build")
    parser.add_argument(
        "--bundle-id",
        default=os.environ.get("IOS_BUNDLE_ID", DEFAULT_BUNDLE_ID),
        help=f"iOS Bundle Identifier (default: {DEFAULT_BUNDLE_ID})",
    )
    parser.add_argument("--check", action="store_true", help="Run App Store Connect preflight check and exit")
    parser.add_argument(
        "--expect-build",
        default=None,
        help="Optional target CFBundleVersion verified to be strictly higher than existing ASC builds during --check",
    )
    parser.add_argument(
        "--bootstrap",
        action="store_true",
        help="Initialize TestFlight groups, descriptions, and review detail for a newly created App record",
    )
    parser.add_argument(
        "--copy-from",
        default="moe.lyn.nyaterminal",
        help="Existing Bundle ID to copy Beta App Review contact & feedback email from during --bootstrap",
    )
    parser.add_argument("--external", action="store_true", help="Add build to external group and submit for Beta App Review")
    parser.add_argument("--group", default=DEFAULT_PUBLIC_GROUP, help=f"External TestFlight group name (default: {DEFAULT_PUBLIC_GROUP})")
    parser.add_argument("--notes", help="Path to What to Test file (zh-Hans: / en-US: paragraphs)")
    args = parser.parse_args()

    if args.check:
        sys.exit(preflight(args.bundle_id, args.group, args.external, args.expect_build))

    if args.bootstrap:
        sys.exit(bootstrap(args.bundle_id, args.group, args.copy_from))

    if not args.build_number:
        parser.print_help(sys.stderr)
        sys.exit(2)

    post_upload(args.build_number, args.bundle_id, args.external, args.group, args.notes)


if __name__ == "__main__":
    main()
