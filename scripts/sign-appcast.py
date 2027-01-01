#!/usr/bin/env python3
"""Produce the signed Sparkle ZIP and appcast.xml for a Scena macOS release."""

import argparse
import base64
from email.utils import formatdate
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

ACCOUNT = "scena-updates"
RELEASES = "https://github.com/xiaolai/scena/releases"
NAMESPACE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
REQUIRED = {
    "CFBundleIdentifier": "com.scenaplayer.app",
    "LSMinimumSystemVersion": "26.0",
    "SUFeedURL": f"{RELEASES}/latest/download/appcast.xml",
    "SURequireSignedFeed": True,
    "SUVerifyUpdateBeforeExtraction": True,
    "SUAllowsPackageUpdates": False,
    "SUEnableSystemProfiling": False,
}


def run(*command):
    return subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True).stdout.strip()


def validate_app(app, require_notarized=True):
    if app.name != "Scena.app" or not app.is_dir():
        raise ValueError("expected a signed Scena.app directory")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)
    if require_notarized:
        run("/usr/bin/xcrun", "stapler", "validate", app)
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    for key, expected in REQUIRED.items():
        value = info.get(key)
        if type(value) is not type(expected) or value != expected:
            raise ValueError(f"unexpected or missing {key} in Scena.app")
    version = info.get("CFBundleShortVersionString")
    build = info.get("CFBundleVersion")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("expected a stable major.minor.patch version")
    if not isinstance(build, str) or not re.fullmatch(r"[1-9][0-9]*", build):
        raise ValueError("expected a positive integer CFBundleVersion")
    return info


def write_feed(path, info, url, length, signature, digest, notes=None):
    version = info["CFBundleShortVersionString"]
    rss = ET.Element("rss", {"version": "2.0", "xmlns:sparkle": NAMESPACE})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Scena"
    ET.SubElement(channel, "link").text = RELEASES
    ET.SubElement(channel, "description").text = "Scena updates for macOS"
    ET.SubElement(channel, "sparkle:bundleIdentifier").text = info["CFBundleIdentifier"]
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Scena {version}"
    if notes:
        ET.SubElement(item, "description", {"sparkle:descriptionFormat": "plain-text"}).text = notes
    ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
    ET.SubElement(item, "sparkle:version").text = info["CFBundleVersion"]
    ET.SubElement(item, "sparkle:shortVersionString").text = version
    ET.SubElement(item, "sparkle:minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    ET.SubElement(item, "enclosure", {
        "url": url,
        "type": "application/octet-stream",
        "length": str(length),
        "sparkle:edSignature": signature,
        "sha256": digest,
    })
    ET.indent(rss)
    ET.ElementTree(rss).write(path, encoding="utf-8", xml_declaration=True)


def _sha256_file(path):
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


def _collect_previous_archives(previous_dir, current_archive_name):
    resolved_dir = previous_dir.resolve()
    if not resolved_dir.is_dir():
        raise ValueError(f"--previous-dir is not a directory: {previous_dir}")
    archives = []
    for entry in sorted(resolved_dir.iterdir()):
        if not re.fullmatch(r"Scena-[0-9]+\.[0-9]+\.[0-9]+-macos-arm64\.zip", entry.name):
            continue
        if entry.name == current_archive_name:
            continue
        if entry.is_symlink() or not entry.is_file():
            raise ValueError(f"refusing non-regular archive in --previous-dir: {entry}")
        if entry.resolve().parent != resolved_dir:
            raise ValueError(f"refusing escaping archive path in --previous-dir: {entry}")
        archives.append(entry)
    if not archives:
        raise ValueError(f"no previous Scena-*-macos-arm64.zip archives found in {previous_dir}")
    return archives


def package(app, output, notes=None, require_notarized=True, previous_dir=None):
    if output == app or app in output.parents:
        raise ValueError("--output must be outside Scena.app")
    info = validate_app(app, require_notarized=require_notarized)
    version = info["CFBundleShortVersionString"]
    tools = Path(run(Path(__file__).resolve().with_name("sparkle-tools.sh"))) / "bin"
    key = run(tools / "generate_keys", "-p", "--account", ACCOUNT)
    if key != info.get("SUPublicEDKey") or len(base64.b64decode(key, validate=True)) != 32:
        raise ValueError("the Sparkle account does not match SUPublicEDKey in Scena.app")
    signer = (tools / "sign_update", "--account", ACCOUNT)
    tag = f"v{version}"
    output.mkdir(parents=True, exist_ok=True)
    # Keep an existing feed and archive intact until both new signatures verify.
    with tempfile.TemporaryDirectory(prefix=".scena-appcast-", dir=output) as stage:
        archive = Path(stage) / f"Scena-{version}-macos-arm64.zip"
        feed = Path(stage) / "appcast.xml"
        url = f"{RELEASES}/download/{tag}/{archive.name}"
        run("/usr/bin/ditto", "-c", "-k", "--keepParent", app, archive)
        length = archive.stat().st_size
        if not length:
            raise ValueError("empty ZIP")
        digest = _sha256_file(archive)
        delta_paths = []
        if previous_dir is not None:
            previous_archives = _collect_previous_archives(previous_dir, archive.name)
            feed_stage = Path(stage) / "feed"
            feed_stage.mkdir()
            for prev in previous_archives:
                shutil.copy2(prev, feed_stage / prev.name)
            staged_archive = feed_stage / archive.name
            shutil.copy2(archive, staged_archive)
            if notes:
                (feed_stage / f"{archive.stem}.txt").write_text(notes + "\n", encoding="utf-8")
            run(
                tools / "generate_appcast",
                "--account", ACCOUNT,
                "--download-url-prefix", f"{RELEASES}/download/{tag}/",
                "--link", RELEASES,
                "--versions", info["CFBundleVersion"],
                "--maximum-versions", "1",
                "--embed-release-notes",
                "-o", feed,
                feed_stage,
            )
            if not feed.is_file():
                raise ValueError("generate_appcast did not emit appcast.xml")
            run(*signer, "--verify", feed)
            for candidate in sorted(feed_stage.glob("*.delta")):
                if candidate.is_symlink() or not candidate.is_file():
                    continue
                delta_paths.append(candidate)
            delta_names = [p.name for p in delta_paths]
            for delta in delta_paths:
                delta.replace(output / delta.name)
            archive.replace(output / archive.name)
            feed.replace(output / feed.name)
            return {
                "tag": tag,
                "archive": archive.name,
                "appcast": feed.name,
                "length": length,
                "sha256": digest,
                "url": url,
                "deltas": delta_names,
            }

        signature = run(*signer, "-p", archive)
        if len(base64.b64decode(signature, validate=True)) != 64:
            raise ValueError("unexpected archive signature from sign_update")
        run(*signer, "--verify", archive, signature)
        write_feed(feed, info, url, length, signature, digest, notes)
        run(*signer, "-p", feed)
        run(*signer, "--verify", feed)
        archive.replace(output / archive.name)
        feed.replace(output / feed.name)
        return {
            "tag": tag,
            "archive": archive.name,
            "appcast": feed.name,
            "length": length,
            "sha256": digest,
            "url": url,
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="path to the signed Scena.app")
    parser.add_argument("--output", required=True, type=Path, help="directory for the ZIP and appcast.xml")
    parser.add_argument("--notes-file", type=Path, help="plain text for in-app release notes")
    parser.add_argument(
        "--previous-dir",
        type=Path,
        help="directory of previous Scena-*-macos-arm64.zip archives for Sparkle generate_appcast delta generation",
    )
    notarize_group = parser.add_mutually_exclusive_group()
    notarize_group.add_argument(
        "--require-notarized",
        dest="require_notarized",
        action="store_true",
        default=True,
        help="require a stapled notarization ticket via xcrun stapler validate (default)",
    )
    notarize_group.add_argument(
        "--allow-unnotarized",
        dest="require_notarized",
        action="store_false",
        help="allow packaging an unnotarized Scena.app for local dry-runs",
    )
    args = parser.parse_args()
    try:
        notes = args.notes_file.read_text(encoding="utf-8").strip() if args.notes_file else None
        result = package(
            args.app.resolve(),
            args.output.resolve(),
            notes,
            require_notarized=args.require_notarized,
            previous_dir=args.previous_dir.resolve() if args.previous_dir else None,
        )
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError) as error:
        parser.exit(1, f"sign-appcast: {error}\n")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
