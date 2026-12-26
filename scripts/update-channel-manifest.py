#!/usr/bin/env python3
"""
Builds and signs NyaTerminal channel manifests and Sparkle 2 appcast XML files
for the orphan `channels` branch (GitHub SSOT + CNB mirror).

Subcommands:
  channel  Generate v1/<component>/<channel>.json (+ .sig, + .txt & .txt.sig for host)
  appcast  Update v1/mac/appcast.xml & v1/mac/appcast-cnb.xml from sparkle-meta.json
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import html
import json
import os
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any

MANIFEST_SCHEMA = 1
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"
ET.register_namespace("sparkle", SPARKLE_NS)
ET.register_namespace("dc", DC_NS)

ASSET_PLATFORM_RE = re.compile(
    r"^(?:nyaterminald|nyaterminal-relay|nyaterminal-cli)-.+-(linux|darwin)-(x86_64|aarch64)\.tar\.gz$"
)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def resolve_openssl3_bin() -> str:
    """Finds an OpenSSL 3+ binary supporting Ed25519 `-rawin` (handles macOS Homebrew keg-only openssl@3)."""
    candidates = [
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/usr/local/opt/openssl@3/bin/openssl",
        "openssl",
    ]
    for cand in candidates:
        try:
            out = subprocess.check_output([cand, "version"], text=True, stderr=subprocess.DEVNULL)
            if out.startswith("OpenSSL ") and not out.startswith("OpenSSL 1.0"):
                return cand
        except Exception:
            continue
    return "openssl"


def sign_ed25519(seed_hex: str, payload: bytes) -> str:
    seed = seed_hex.strip().lower()
    if len(seed) != 64 or not all(c in "0123456789abcdef" for c in seed):
        raise ValueError("NYATERMINAL_RELEASE_SIGNING_KEY must be a 64-char hex Ed25519 seed")

    openssl_bin = resolve_openssl3_bin()
    # PKCS#8 DER prefix for raw 32-byte Ed25519 private key seed (RFC 8410)
    pkcs8_der = bytes.fromhex("302e020100300506032b657004220420" + seed)

    with tempfile.TemporaryDirectory() as td:
        key_path = Path(td) / "key.der"
        msg_path = Path(td) / "msg.bin"
        key_fd = os.open(key_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(key_fd, "wb") as kf:
            kf.write(pkcs8_der)
        msg_path.write_bytes(payload)

        pub_der = subprocess.check_output(
            [openssl_bin, "pkey", "-inform", "DER", "-in", str(key_path), "-pubout", "-outform", "DER"]
        )
        pub_hex = pub_der[-32:].hex()

        sig_bytes = subprocess.check_output(
            [
                openssl_bin,
                "pkeyutl",
                "-sign",
                "-keyform",
                "DER",
                "-inkey",
                str(key_path),
                "-rawin",
                "-in",
                str(msg_path),
            ]
        )
        if len(sig_bytes) != 64:
            raise RuntimeError(f"unexpected Ed25519 signature length: {len(sig_bytes)}")
        return f"nyaterminal-ed25519-v1:{pub_hex}:{sig_bytes.hex()}\n"


def normalize_version(tag: str) -> str:
    s = tag.strip()
    for prefix in ("host-", "relay-", "mac-", "ios-", "cli-"):
        if s.startswith(prefix):
            s = s[len(prefix) :]
            break
    return s.lstrip("vV")


def next_release_seq(existing_json: Path, explicit_seq: int | None) -> int:
    prev_seq = 0
    if existing_json.is_file():
        try:
            prev = json.loads(existing_json.read_text(encoding="utf-8"))
        except Exception as e:
            raise SystemExit(
                f"ERROR: existing channel manifest '{existing_json}' is malformed JSON: {e}"
            ) from None
        if not isinstance(prev, dict):
            raise SystemExit(f"ERROR: existing channel manifest '{existing_json}' must be a JSON object")
        raw_seq = prev.get("release_seq")
        if raw_seq is not None:
            if not isinstance(raw_seq, int) or isinstance(raw_seq, bool) or raw_seq < 0:
                raise SystemExit(
                    f"ERROR: existing channel manifest '{existing_json}' has invalid release_seq: {raw_seq!r}"
                )
            prev_seq = raw_seq
    if explicit_seq is not None:
        if explicit_seq <= prev_seq:
            raise SystemExit(
                f"ERROR: --release-seq {explicit_seq} must be strictly greater than previous {prev_seq}"
            )
        return explicit_seq
    return prev_seq + 1


def cmd_channel(args: argparse.Namespace) -> None:
    assets_dir = Path(args.assets_dir)
    out_root = Path(args.channels_dir)
    version = normalize_version(args.version or args.tag)
    channel = args.channel
    if not channel:
        channel = "beta" if "-" in version else "stable"

    assets: dict[str, dict[str, Any]] = {}
    for file_path in sorted(assets_dir.glob("*.tar.gz")):
        m = ASSET_PLATFORM_RE.match(file_path.name)
        if not m:
            continue
        os_name, arch = m.group(1), m.group(2)
        platform_key = f"{os_name}-{arch}"
        assets[platform_key] = {
            "filename": file_path.name,
            "sha256": sha256_file(file_path),
            "size": file_path.stat().st_size,
        }

    if not assets:
        raise SystemExit(f"ERROR: no matching *.tar.gz release assets found in {assets_dir}")

    signing_key = (args.signing_key or os.environ.get("NYATERMINAL_RELEASE_SIGNING_KEY") or "").strip()
    if not signing_key:
        raise SystemExit("ERROR: missing NYATERMINAL_RELEASE_SIGNING_KEY for mandatory channel signing")

    target_dir = out_root / "v1" / args.component
    target_dir.mkdir(parents=True, exist_ok=True)
    json_path = target_dir / f"{channel}.json"

    release_seq = next_release_seq(json_path, args.release_seq)
    published_at = args.published_at or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    manifest = {
        "schema": MANIFEST_SCHEMA,
        "component": args.component,
        "channel": channel,
        "release_seq": release_seq,
        "version": version,
        "tag": args.tag,
        "protocol_version": args.protocol_version,
        "min_protocol_version": args.min_protocol_version,
        "published_at": published_at,
        "assets": assets,
    }

    json_bytes = (json.dumps(manifest, indent=2, sort_keys=False) + "\n").encode("utf-8")
    sig_text = sign_ed25519(signing_key, json_bytes)
    json_path.write_bytes(json_bytes)
    sig_path = target_dir / f"{channel}.json.sig"
    sig_path.write_text(sig_text, encoding="utf-8")

    # Emit POSIX sh-friendly flat index + detached Ed25519 signature for `install.sh`.
    if args.component == "host":
        lines = [
            f"{platform} {args.tag} {info['filename']} {info['sha256']}"
            for platform, info in sorted(assets.items())
        ]
        txt_bytes = ("\n".join(lines) + "\n").encode("utf-8")
        txt_path = target_dir / f"{channel}.txt"
        txt_path.write_bytes(txt_bytes)

        txt_sig = sign_ed25519(signing_key, txt_bytes)
        txt_sig_path = target_dir / f"{channel}.txt.sig"
        txt_sig_path.write_text(txt_sig, encoding="utf-8")
        print(f"Wrote {txt_path} and {txt_sig_path}")

    print(
        f"Wrote {json_path} and {sig_path} "
        f"(release_seq={release_seq}, assets={len(assets)}, version={version})"
    )


def format_rfc2822(iso_ts: str | None) -> str:
    if iso_ts:
        try:
            parsed = dt.datetime.fromisoformat(iso_ts.replace("Z", "+00:00"))
        except ValueError:
            parsed = dt.datetime.now(dt.timezone.utc)
    else:
        parsed = dt.datetime.now(dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc).strftime("%a, %d %b %Y %H:%M:%S +0000")


def notes_to_html(notes: str, version: str) -> str:
    lines = [ln.rstrip() for ln in (notes or "").strip().splitlines() if ln.strip()]
    if not lines:
        return f"<p>NyaTerminal Next {html.escape(version)}</p>"
    items = []
    for ln in lines:
        cleaned = ln.lstrip("-*• ").strip()
        items.append(f"<li>{html.escape(cleaned)}</li>")
    return "<ul>" + "".join(items) + "</ul>"


def parse_build_sort_key(build: Any) -> tuple[int, str]:
    s = str(build).strip()
    if s.isdigit():
        return (int(s), s)
    return (-1, s)


def build_appcast_xml(
    existing_path: Path,
    meta: dict[str, Any],
    enclosure_url: str,
    max_items: int,
) -> str:
    items_data: list[dict[str, Any]] = []

    if existing_path.is_file():
        try:
            tree = ET.parse(existing_path)
            root = tree.getroot()
            channel_el = root.find("channel")
            if channel_el is not None:
                for item in channel_el.findall("item"):
                    enc = item.find("enclosure")
                    if enc is None:
                        continue
                    build_ver = (
                        item.findtext(f"{{{SPARKLE_NS}}}version")
                        or enc.attrib.get(f"{{{SPARKLE_NS}}}version")
                        or ""
                    ).strip()
                    short_ver = (
                        item.findtext(f"{{{SPARKLE_NS}}}shortVersionString")
                        or enc.attrib.get(f"{{{SPARKLE_NS}}}shortVersionString")
                        or ""
                    ).strip()
                    if not build_ver:
                        continue
                    items_data.append(
                        {
                            "title": item.findtext("title") or f"Version {short_ver}",
                            "pub_date": item.findtext("pubDate") or format_rfc2822(None),
                            "build": build_ver,
                            "version": short_ver,
                            "min_os": item.findtext(f"{{{SPARKLE_NS}}}minimumSystemVersion") or "14.0",
                            "description_html": item.findtext("description") or "",
                            "url": enc.attrib.get("url", ""),
                            "length": enc.attrib.get("length", "0"),
                            "ed_signature": enc.attrib.get(f"{{{SPARKLE_NS}}}edSignature", ""),
                        }
                    )
        except ET.ParseError:
            items_data = []

    new_build = str(meta["build"]).strip()
    new_version = str(meta["version"]).strip()
    new_entry = {
        "title": f"NyaTerminal Next {new_version}",
        "pub_date": format_rfc2822(meta.get("published_at")),
        "build": new_build,
        "version": new_version,
        "min_os": str(meta.get("min_os") or "14.0"),
        "description_html": notes_to_html(str(meta.get("notes") or ""), new_version),
        "url": enclosure_url,
        "length": str(meta["length"]),
        "ed_signature": str(meta["ed_signature"]),
    }

    # Deduplicate by build number, sort strictly by numeric build descending, bounded to `max_items`.
    filtered = [it for it in items_data if it["build"] != new_build]
    merged = sorted([new_entry] + filtered, key=lambda it: parse_build_sort_key(it["build"]), reverse=True)
    merged = merged[:max_items]

    parts = [
        '<?xml version="1.0" encoding="utf-8"?>',
        '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">',
        "  <channel>",
        "    <title>NyaTerminal Next Updates</title>",
        "    <language>en</language>",
    ]
    for it in merged:
        desc = it["description_html"].replace("]]>", "]]]]><![CDATA[>")
        parts.extend(
            [
                "    <item>",
                f"      <title>{html.escape(it['title'])}</title>",
                f"      <pubDate>{html.escape(it['pub_date'])}</pubDate>",
                f"      <sparkle:version>{html.escape(it['build'])}</sparkle:version>",
                f"      <sparkle:shortVersionString>{html.escape(it['version'])}</sparkle:shortVersionString>",
                f"      <sparkle:minimumSystemVersion>{html.escape(it['min_os'])}</sparkle:minimumSystemVersion>",
                f"      <description><![CDATA[{desc}]]></description>",
                (
                    f'      <enclosure url="{html.escape(it["url"], quote=True)}" '
                    f'length="{html.escape(it["length"], quote=True)}" '
                    f'type="application/octet-stream" '
                    f'sparkle:edSignature="{html.escape(it["ed_signature"], quote=True)}" />'
                ),
                "    </item>",
            ]
        )
    parts.extend(["  </channel>", "</rss>", ""])
    return "\n".join(parts)


def cmd_appcast(args: argparse.Namespace) -> None:
    meta_path = Path(args.meta)
    meta = json.loads(meta_path.read_text(encoding="utf-8"))
    for key in ("version", "build", "tag", "filename", "length", "ed_signature"):
        if not meta.get(key):
            raise SystemExit(f"ERROR: sparkle-meta.json missing required field '{key}'")

    out_dir = Path(args.channels_dir) / "v1" / "mac"
    out_dir.mkdir(parents=True, exist_ok=True)

    tag = meta["tag"]
    filename = meta["filename"]
    gh_repo = args.github_repo.strip("/")
    cnb_repo = args.cnb_repo.strip("/")

    gh_url = f"https://github.com/{gh_repo}/releases/download/{tag}/{filename}"
    cnb_url = f"https://cnb.cool/{cnb_repo}/-/releases/download/{tag}/{filename}"

    gh_appcast = out_dir / "appcast.xml"
    cnb_appcast = out_dir / "appcast-cnb.xml"

    gh_xml = build_appcast_xml(gh_appcast, meta, gh_url, args.max_items)
    cnb_xml = build_appcast_xml(cnb_appcast, meta, cnb_url, args.max_items)

    gh_appcast.write_text(gh_xml, encoding="utf-8")
    cnb_appcast.write_text(cnb_xml, encoding="utf-8")
    print(f"Updated {gh_appcast} and {cnb_appcast} (v{meta['version']} build {meta['build']})")


def main() -> None:
    parser = argparse.ArgumentParser(description="NyaTerminal channel manifest & appcast builder")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_ch = sub.add_parser("channel", help="Build signed JSON channel manifest (+ host .txt & .txt.sig)")
    p_ch.add_argument("--component", required=True, choices=["host", "relay", "cli"])
    p_ch.add_argument("--tag", required=True, help="Release tag, e.g. host-v0.4.0")
    p_ch.add_argument("--version", default="", help="Override semver (defaults to tag stripped)")
    p_ch.add_argument("--channel", default="", choices=["", "stable", "beta"])
    p_ch.add_argument("--protocol-version", type=int, required=True)
    p_ch.add_argument("--min-protocol-version", type=int, required=True)
    p_ch.add_argument("--assets-dir", required=True, help="Directory containing *.tar.gz archives")
    p_ch.add_argument("--channels-dir", required=True, help="Checkout directory of `channels` branch")
    p_ch.add_argument("--published-at", default="")
    p_ch.add_argument("--release-seq", type=int, default=None, help="Explicit monotonic release_seq override")
    p_ch.add_argument("--signing-key", default="", help="64-hex Ed25519 seed (or env NYATERMINAL_RELEASE_SIGNING_KEY)")
    p_ch.set_defaults(func=cmd_channel)

    p_ac = sub.add_parser("appcast", help="Update GitHub & CNB Sparkle 2 appcast XML feeds")
    p_ac.add_argument("--meta", required=True, help="Path to sparkle-meta.json")
    p_ac.add_argument("--channels-dir", required=True, help="Checkout directory of `channels` branch")
    p_ac.add_argument("--github-repo", default="metolab/nyaterminal")
    p_ac.add_argument("--cnb-repo", default="lynmoe/nyaterminal")
    p_ac.add_argument("--max-items", type=int, default=10)
    p_ac.set_defaults(func=cmd_appcast)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
