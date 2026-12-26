#!/usr/bin/env python3
"""
Reconcile-before-push one-way mirror from GitHub Releases + `channels` branch to cnb.cool.

Guarantees zero 404 races, integrity verification, and automatic self-healing:
1. Scans the checked-out `channels` directory (host/relay JSON manifests + mac appcast-cnb.xml)
   to find every release tag currently referenced on CNB and their expected SHA-256 digests.
2. For each referenced tag (plus any explicit --tag), ensures the git tag exists on CNB using
   `http.extraheader` auth (never embedding secrets in git URLs), ensures the CNB Release exists,
   verifies SHA-256 integrity of downloaded/local assets, and streams missing/mismatched assets to
   CNB OpenAPI (`asset-upload-url` -> streaming PUT -> `verify_url`).
3. ONLY after every referenced release asset is verified present on CNB does it push the `channels`
   branch to CNB.

Zero external dependencies (Python 3 stdlib only).
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import http.client
import json
import os
import re
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

CNB_API_BASE = "https://api.cnb.cool"
GH_API_BASE = "https://api.github.com"
CNB_RELEASE_URL_RE = re.compile(r"/-/releases/download/([^/]+)/([^/?#]+)")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def cnb_git_env(token: str) -> dict[str, str]:
    """Pass CNB HTTP Basic credentials via GIT_CONFIG_* env vars (never in CLI args or git URL)."""
    basic = base64.b64encode(f"cnb:{token}".encode("utf-8")).decode("ascii")
    env = dict(os.environ)
    env["GIT_CONFIG_COUNT"] = "1"
    env["GIT_CONFIG_KEY_0"] = "http.https://cnb.cool/.extraheader"
    env["GIT_CONFIG_VALUE_0"] = f"AUTHORIZATION: basic {basic}"
    env["GIT_TERMINAL_PROMPT"] = "0"
    return env


def http_json(
    method: str,
    url: str,
    headers: dict[str, str],
    body: dict[str, Any] | None = None,
    timeout: int = 30,
    retries: int = 4,
) -> tuple[int, Any]:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    last_err: Exception | None = None
    for attempt in range(1, retries + 1):
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read()
                parsed = json.loads(raw.decode("utf-8")) if raw else None
                return resp.status, parsed
        except urllib.error.HTTPError as e:
            raw = e.read()
            if e.code in (429, 500, 502, 503, 504) and attempt < retries:
                time.sleep(attempt * 2)
                continue
            try:
                parsed = json.loads(raw.decode("utf-8")) if raw else None
            except Exception:
                parsed = raw.decode("utf-8", errors="replace")
            return e.code, parsed
        except (
            urllib.error.URLError,
            http.client.HTTPException,
            TimeoutError,
            OSError,
        ) as e:
            last_err = e
            if attempt < retries:
                print(
                    f"  [retry {attempt}/{retries}] transient HTTP error on {method} {url}: {e}",
                    file=sys.stderr,
                )
                time.sleep(attempt * 2)
                continue
            raise
    assert last_err is not None
    raise last_err


def cnb_headers(token: str) -> dict[str, str]:
    return {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.cnb.api+json",
        "Content-Type": "application/json",
        "User-Agent": "nyaterminal-cnb-sync/1.1",
    }


def gh_headers(gh_token: str | None) -> dict[str, str]:
    h = {
        "Accept": "application/vnd.github+json",
        "User-Agent": "nyaterminal-cnb-sync/1.1",
    }
    if gh_token:
        h["Authorization"] = f"Bearer {gh_token}"
    return h


def collect_referenced_tags_and_digests(
    channels_dir: Path,
) -> tuple[list[str], dict[str, dict[str, str]]]:
    tags: list[str] = []
    seen: set[str] = set()
    digests_by_tag: dict[str, dict[str, str]] = {}

    def add(tag: str) -> None:
        t = tag.strip()
        if t and t not in seen:
            seen.add(t)
            tags.append(t)

    v1 = channels_dir / "v1"
    if not v1.is_dir():
        return tags, digests_by_tag

    for json_file in sorted(v1.glob("*/*.json")):
        try:
            data = json.loads(json_file.read_text(encoding="utf-8"))
            if isinstance(data, dict) and data.get("tag"):
                tag = str(data["tag"]).strip()
                add(tag)
                assets = data.get("assets")
                if isinstance(assets, dict):
                    tag_map = digests_by_tag.setdefault(tag, {})
                    for info in assets.values():
                        if isinstance(info, dict) and info.get("filename") and info.get("sha256"):
                            tag_map[str(info["filename"])] = str(info["sha256"]).lower()
        except Exception as e:
            print(f"WARN: failed to parse {json_file}: {e}", file=sys.stderr)

    appcast_cnb = v1 / "mac" / "appcast-cnb.xml"
    if appcast_cnb.is_file():
        try:
            tree = ET.parse(appcast_cnb)
            for enc in tree.getroot().findall(".//enclosure"):
                url = enc.attrib.get("url", "")
                m = CNB_RELEASE_URL_RE.search(url)
                if m:
                    add(urllib.parse.unquote(m.group(1)))
        except Exception as e:
            print(f"WARN: failed to parse {appcast_cnb}: {e}", file=sys.stderr)

    return tags, digests_by_tag


def ensure_cnb_tag(repo_dir: Path, cnb_repo: str, token: str, tag: str, dry_run: bool) -> None:
    remote_url = f"https://cnb.cool/{cnb_repo}.git"
    env = cnb_git_env(token)

    res = subprocess.run(
        ["git", "-C", str(repo_dir), "rev-parse", "--verify", f"refs/tags/{tag}"],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        subprocess.run(
            ["git", "-C", str(repo_dir), "fetch", "origin", f"refs/tags/{tag}:refs/tags/{tag}"],
            check=True,
        )
    local_tag_sha = subprocess.check_output(
        ["git", "-C", str(repo_dir), "rev-parse", f"refs/tags/{tag}"],
        text=True,
    ).strip()
    local_commit_sha = subprocess.check_output(
        ["git", "-C", str(repo_dir), "rev-parse", f"refs/tags/{tag}^{{commit}}"],
        text=True,
    ).strip()

    if dry_run:
        print(f"[dry-run] would ensure git tag {tag} ({local_commit_sha[:12]}) on cnb.cool/{cnb_repo}")
        return

    ls_proc = subprocess.run(
        ["git", "-C", str(repo_dir), "ls-remote", remote_url, f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}"],
        capture_output=True,
        text=True,
        env=env,
    )
    if ls_proc.returncode == 0:
        remote_shas = {
            line.split()[0].strip()
            for line in ls_proc.stdout.splitlines()
            if line.strip()
        }
        if remote_shas & {local_tag_sha, local_commit_sha}:
            print(f"Git tag {tag} already synced on cnb.cool/{cnb_repo} ({local_commit_sha[:12]})")
            return

    proc = subprocess.run(
        ["git", "-C", str(repo_dir), "push", "--force", remote_url, f"{local_commit_sha}:refs/tags/{tag}"],
        capture_output=True,
        text=True,
        env=env,
    )
    if proc.returncode != 0:
        sanitized = proc.stderr.replace(token, "***")
        raise RuntimeError(f"git push tag {tag} to CNB failed: {sanitized}")
    print(f"Synced git tag {tag} -> cnb.cool/{cnb_repo}")


def get_github_release(gh_repo: str, tag: str, gh_token: str | None) -> dict[str, Any]:
    url = f"{GH_API_BASE}/repos/{gh_repo}/releases/tags/{urllib.parse.quote(tag, safe='')}"
    status, data = http_json("GET", url, gh_headers(gh_token))
    if status != 200 or not isinstance(data, dict):
        raise RuntimeError(f"GitHub release {tag} unavailable (HTTP {status}): {data}")
    return data


def get_or_create_cnb_release(
    cnb_repo: str,
    token: str,
    tag: str,
    title: str,
    body: str,
    prerelease: bool,
    dry_run: bool,
) -> dict[str, Any]:
    headers = cnb_headers(token)
    tag_q = urllib.parse.quote(tag, safe="")
    get_url = f"{CNB_API_BASE}/{cnb_repo}/-/releases/tags/{tag_q}"
    status, data = http_json("GET", get_url, headers)
    if status == 200 and isinstance(data, dict):
        return data
    if dry_run:
        print(f"[dry-run] would create CNB release {tag} on {cnb_repo}")
        return {"id": "dry-run", "assets": []}

    create_url = f"{CNB_API_BASE}/{cnb_repo}/-/releases"
    payload = {
        "tag_name": tag,
        "name": title or tag,
        "body": body or "",
        "prerelease": bool(prerelease),
        "draft": False,
        "make_latest": "false",
    }
    status, data = http_json("POST", create_url, headers, payload)
    if status not in (200, 201) or not isinstance(data, dict):
        raise RuntimeError(f"failed to create CNB release {tag} (HTTP {status}): {data}")
    print(f"Created CNB release {tag} (id={data.get('id')})")
    return data


class _SafeRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Strips Authorization header when following cross-host redirects (e.g. GitHub -> CDN)."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        redirected = super().redirect_request(req, fp, code, msg, headers, newurl)
        if redirected is None:
            return None
        old_host = urllib.parse.urlsplit(req.full_url).netloc.lower()
        new_host = urllib.parse.urlsplit(newurl).netloc.lower()
        if old_host != new_host:
            redirected.remove_header("Authorization")
            redirected.headers.pop("Authorization", None)
            redirected.unredirected_hdrs.pop("Authorization", None)
        return redirected


_SAFE_OPENER = urllib.request.build_opener(_SafeRedirectHandler())


def stream_put_file(upload_url: str, file_path: Path, size: int, asset_name: str) -> None:
    """Streams file bytes in 64 KiB chunks to HTTPS pre-signed COS URL without buffering entire file in RAM."""
    ssl_ctx = ssl.create_default_context()

    for attempt in range(1, 4):
        current_url = upload_url
        try:
            for _hop in range(4):
                parsed = urllib.parse.urlsplit(current_url)
                if parsed.scheme != "https" or not parsed.hostname:
                    raise RuntimeError(
                        f"refusing non-HTTPS pre-signed upload URL for {asset_name}"
                    )
                target = parsed.path or "/"
                if parsed.query:
                    target += "?" + parsed.query

                conn = http.client.HTTPSConnection(
                    parsed.hostname,
                    parsed.port or 443,
                    timeout=300,
                    context=ssl_ctx,
                )
                try:
                    conn.putrequest("PUT", target)
                    conn.putheader("Content-Type", "application/octet-stream")
                    conn.putheader("Content-Length", str(size))
                    conn.endheaders()

                    bytes_sent = 0
                    with file_path.open("rb") as f:
                        while True:
                            chunk = f.read(65536)
                            if not chunk:
                                break
                            conn.send(chunk)
                            bytes_sent += len(chunk)

                    if bytes_sent != size:
                        raise RuntimeError(
                            f"file size changed while streaming {asset_name}: sent={bytes_sent} expected={size}"
                        )

                    resp = conn.getresponse()
                    resp.read()
                    if resp.status in (200, 201, 204):
                        return
                    if resp.status in (307, 308):
                        loc = resp.getheader("Location")
                        if not loc:
                            raise RuntimeError(
                                f"PUT asset {asset_name} redirect HTTP {resp.status} missing Location"
                            )
                        current_url = urllib.parse.urljoin(current_url, loc)
                        continue
                    if resp.status in (429, 500, 502, 503, 504) and attempt < 3:
                        time.sleep(attempt * 2)
                        break
                    raise RuntimeError(f"PUT asset {asset_name} failed: HTTP {resp.status}")
                finally:
                    try:
                        conn.close()
                    except Exception:
                        pass
            else:
                raise RuntimeError(f"PUT asset {asset_name} exceeded redirect limit")
        except (http.client.HTTPException, TimeoutError, OSError) as e:
            if attempt < 3:
                print(
                    f"  [retry {attempt}/3] transient streaming PUT error for {asset_name}: {e}",
                    file=sys.stderr,
                )
                time.sleep(attempt * 2)
                continue
            raise RuntimeError(f"PUT asset {asset_name} failed: {e}") from None


def upload_asset_to_cnb(
    cnb_repo: str,
    token: str,
    release_id: str,
    asset_name: str,
    file_path: Path,
    dry_run: bool,
) -> None:
    size = file_path.stat().st_size
    if dry_run:
        print(f"[dry-run] would upload {asset_name} ({size} bytes) to CNB release {release_id}")
        return

    headers = cnb_headers(token)
    req_url = f"{CNB_API_BASE}/{cnb_repo}/-/releases/{release_id}/asset-upload-url"
    status, info = http_json(
        "POST",
        req_url,
        headers,
        {"asset_name": asset_name, "size": size, "overwrite": True},
    )
    if status not in (200, 201) or not isinstance(info, dict) or not info.get("upload_url"):
        raise RuntimeError(f"failed to get CNB upload_url for {asset_name} (HTTP {status}): {info}")

    upload_url = str(info["upload_url"])
    verify_url = info.get("verify_url")

    # Step 2: Stream file bytes to pre-signed COS URL (never log upload_url!).
    stream_put_file(upload_url, file_path, size, asset_name)

    # Step 3: Call verify_url to commit the asset on CNB.
    if verify_url:
        v_url = str(verify_url)
        if v_url.startswith("/"):
            v_url = CNB_API_BASE + v_url
        v_status, v_data = http_json("POST", v_url, headers, {})
        if v_status not in (200, 201, 204):
            raise RuntimeError(
                f"CNB verify_url failed for {asset_name} (HTTP {v_status}): {v_data}"
            )

    print(f"Uploaded {asset_name} ({size} bytes) -> CNB release {release_id}")


def download_github_asset(url: str, dest: Path, gh_token: str | None) -> None:
    headers = {"User-Agent": "nyaterminal-cnb-sync/1.1"}
    if gh_token:
        headers["Authorization"] = f"Bearer {gh_token}"
    for attempt in range(1, 4):
        req = urllib.request.Request(url, headers=headers)
        try:
            with _SAFE_OPENER.open(req, timeout=300) as resp, dest.open("wb") as out:
                while True:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    out.write(chunk)
            return
        except (urllib.error.URLError, http.client.HTTPException, TimeoutError, OSError) as e:
            if attempt < 3:
                print(f"  [retry {attempt}/3] download error: {e}", file=sys.stderr)
                time.sleep(attempt * 2)
                continue
            raise


def parse_sha256sums(path: Path) -> dict[str, str]:
    digests: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        parts = line.strip().split()
        if len(parts) >= 2 and len(parts[0]) == 64:
            digests[parts[1].lstrip("*")] = parts[0].lower()
    return digests


def merge_sha256sums_strict(
    tag: str, signed_digests: dict[str, str], sums_path: Path
) -> None:
    """Cross-checks SHA256SUMS.txt against signed manifest digests without ever overwriting signed entries."""
    for fname, sha in parse_sha256sums(sums_path).items():
        if fname in signed_digests and signed_digests[fname] != sha:
            raise RuntimeError(
                f"SHA256SUMS.txt conflicts with signed channel manifest for {tag}/{fname}: "
                f"manifest={signed_digests[fname]} sums={sha}"
            )
        signed_digests.setdefault(fname, sha)


def reconcile_tag(
    repo_dir: Path,
    gh_repo: str,
    cnb_repo: str,
    cnb_token: str,
    gh_token: str | None,
    tag: str,
    expected_digests: dict[str, str],
    local_assets_tag: str | None,
    local_assets_dir: Path | None,
    force_reupload: bool,
    dry_run: bool,
) -> None:
    print(f"==> Reconciling release tag: {tag}")
    ensure_cnb_tag(repo_dir, cnb_repo, cnb_token, tag, dry_run)
    gh_rel = get_github_release(gh_repo, tag, gh_token)
    cnb_rel = get_or_create_cnb_release(
        cnb_repo=cnb_repo,
        token=cnb_token,
        tag=tag,
        title=str(gh_rel.get("name") or tag),
        body=str(gh_rel.get("body") or ""),
        prerelease=bool(gh_rel.get("prerelease", False)),
        dry_run=dry_run,
    )
    release_id = str(cnb_rel.get("id") or "")
    existing_assets: dict[str, int] = {}
    for a in cnb_rel.get("assets") or []:
        if isinstance(a, dict) and a.get("name"):
            existing_assets[str(a["name"])] = int(a.get("size") or 0)

    gh_assets = gh_rel.get("assets") or []
    digests = dict(expected_digests)

    with tempfile.TemporaryDirectory() as td:
        tmp_dir = Path(td)

        # Cross-check SHA256SUMS.txt against Ed25519-signed channel manifests (never overwrite signed hashes).
        if local_assets_dir and local_assets_tag == tag and (local_assets_dir / "SHA256SUMS.txt").is_file():
            merge_sha256sums_strict(tag, digests, local_assets_dir / "SHA256SUMS.txt")
        else:
            for asset in gh_assets:
                if str(asset.get("name") or "") == "SHA256SUMS.txt" and not dry_run:
                    sums_path = tmp_dir / "SHA256SUMS.txt"
                    download_github_asset(str(asset["browser_download_url"]), sums_path, gh_token)
                    merge_sha256sums_strict(tag, digests, sums_path)
                    break

        for asset in gh_assets:
            name = str(asset["name"])
            size = int(asset.get("size") or 0)
            # For historical releases, skip already-mirrored assets matching size; for explicit
            # or active releases (e.g. after --clobber), always re-verify and upload cleanly.
            if not force_reupload and existing_assets.get(name) == size and size > 0:
                print(f"  [ok] {name} ({size} bytes) already mirrored on CNB")
                continue

            local_candidate = (
                local_assets_dir / name
                if (local_assets_dir and local_assets_tag == tag and (local_assets_dir / name).is_file())
                else None
            )
            if local_candidate:
                src_path = local_candidate
            else:
                src_path = tmp_dir / name
                if not dry_run:
                    print(f"  downloading {name} from GitHub Release {tag}...")
                    download_github_asset(str(asset["browser_download_url"]), src_path, gh_token)
                else:
                    src_path.write_bytes(b"")

            if not dry_run and name in digests:
                actual_sha = sha256_file(src_path)
                expected_sha = digests[name]
                if actual_sha != expected_sha:
                    raise RuntimeError(
                        f"SHA-256 mismatch for {tag}/{name}: expected={expected_sha} actual={actual_sha}"
                    )
                print(f"  [verified sha256] {name} ({actual_sha[:12]}...)")

            upload_asset_to_cnb(cnb_repo, cnb_token, release_id, name, src_path, dry_run)


def push_channels_branch_to_cnb(channels_dir: Path, cnb_repo: str, token: str, dry_run: bool) -> None:
    if dry_run:
        print(f"[dry-run] would push `channels` branch to cnb.cool/{cnb_repo}")
        return
    if (channels_dir / ".git" / "shallow").is_file():
        unshallow = subprocess.run(
            ["git", "-C", str(channels_dir), "fetch", "--unshallow"],
            capture_output=True,
            text=True,
        )
        if unshallow.returncode != 0:
            raise RuntimeError(f"failed to unshallow channels clone: {unshallow.stderr}")
    remote_url = f"https://cnb.cool/{cnb_repo}.git"
    proc = subprocess.run(
        ["git", "-C", str(channels_dir), "push", "--force", remote_url, "HEAD:refs/heads/channels"],
        capture_output=True,
        text=True,
        env=cnb_git_env(token),
    )
    if proc.returncode != 0:
        sanitized = proc.stderr.replace(token, "***")
        raise RuntimeError(f"git push channels to CNB failed: {sanitized}")
    print(f"Pushed reconciled `channels` branch -> cnb.cool/{cnb_repo}")


def check_anonymous_cnb(cnb_repo: str, sample_path: str) -> None:
    url = f"https://cnb.cool/{cnb_repo}/-/git/raw/channels/{sample_path.lstrip('/')}"
    print(f"Checking anonymous CNB raw URL: {url}")
    req = urllib.request.Request(url, headers={"User-Agent": "nyaterminal-smoke/1.0"})
    with urllib.request.urlopen(req, timeout=15) as resp:
        body = resp.read(256)
        print(f"HTTP {resp.status} ({len(body)} bytes preview): {body[:120]!r}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Reconcile GitHub Releases & channels branch to cnb.cool")
    parser.add_argument("--repo-dir", default=".", help="Path to main git repository checkout")
    parser.add_argument("--channels-dir", default="", help="Path to checked-out `channels` branch")
    parser.add_argument("--github-repo", default=os.environ.get("GITHUB_REPOSITORY", "metolab/nyaterminal"))
    parser.add_argument("--cnb-repo", default=os.environ.get("CNB_REPO", "lynmoe/nyaterminal"))
    parser.add_argument("--tag", action="append", default=[], help="Extra release tag(s) to sync")
    parser.add_argument("--local-assets-tag", default="", help="Tag matching --local-assets-dir")
    parser.add_argument("--local-assets-dir", default="", help="Optional local assets dir to avoid re-downloading")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument(
        "--require-token",
        action="store_true",
        help="Fail with exit code 1 if CNB_TOKEN is missing (use in strict scheduled sync workflows)",
    )
    parser.add_argument("--check-anonymous", default="", help="Verify anonymous raw access for path under channels/")
    args = parser.parse_args()

    if args.check_anonymous:
        check_anonymous_cnb(args.cnb_repo.strip("/"), args.check_anonymous)
        return

    cnb_token = (os.environ.get("CNB_TOKEN") or "").strip()
    if not cnb_token and not args.dry_run:
        if args.require_token:
            print("ERROR: CNB_TOKEN is required but not set.", file=sys.stderr)
            sys.exit(1)
        print("CNB_TOKEN is not set; skipping CNB mirror sync.", file=sys.stderr)
        sys.exit(0)
    gh_token = (os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or "").strip() or None

    repo_dir = Path(args.repo_dir)
    channels_dir = Path(args.channels_dir) if args.channels_dir else None
    local_dir = Path(args.local_assets_dir) if args.local_assets_dir else None

    explicit_tags = {t for t in args.tag if t}
    tags: list[str] = []
    digests_by_tag: dict[str, dict[str, str]] = {}
    if channels_dir and channels_dir.is_dir():
        ref_tags, ref_digests = collect_referenced_tags_and_digests(channels_dir)
        tags.extend(ref_tags)
        digests_by_tag.update(ref_digests)
    for t in args.tag:
        if t and t not in tags:
            tags.append(t)

    if not tags:
        print("No release tags found to reconcile.")
        return

    for tag in tags:
        reconcile_tag(
            repo_dir=repo_dir,
            gh_repo=args.github_repo.strip("/"),
            cnb_repo=args.cnb_repo.strip("/"),
            cnb_token=cnb_token,
            gh_token=gh_token,
            tag=tag,
            expected_digests=digests_by_tag.get(tag, {}),
            local_assets_tag=args.local_assets_tag or None,
            local_assets_dir=local_dir,
            force_reupload=(tag in explicit_tags or args.local_assets_tag == tag),
            dry_run=args.dry_run,
        )

    if channels_dir and channels_dir.is_dir():
        push_channels_branch_to_cnb(channels_dir, args.cnb_repo.strip("/"), cnb_token, args.dry_run)


if __name__ == "__main__":
    main()
