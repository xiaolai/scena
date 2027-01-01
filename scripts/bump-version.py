#!/usr/bin/env python3
"""Check or bump Scena's release version/build across all platform manifests."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys

SEMVER_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
BUILD_RE = re.compile(r"^[1-9][0-9]*$")
REPO_ROOT = Path(__file__).resolve().parent.parent


def _extract_single(pattern: re.Pattern[str], text: str, label: str) -> str:
    matches = list(pattern.finditer(text))
    if len(matches) != 1:
        raise ValueError(f"{label}: expected 1 match, found {len(matches)}")
    return matches[0].group(1)


def _extract_all(pattern: re.Pattern[str], text: str, label: str, min_count: int = 1) -> list[str]:
    matches = [m.group(1) for m in pattern.finditer(text)]
    if len(matches) < min_count:
        raise ValueError(f"{label}: expected at least {min_count} match(es), found {len(matches)}")
    return matches


def _replace_exact(pattern: re.Pattern[str], repl_fn, text: str, label: str, expected: int | None = None, min_count: int = 1) -> str:
    count = 0

    def _sub(match: re.Match[str]) -> str:
        nonlocal count
        count += 1
        return repl_fn(match)

    updated = pattern.sub(_sub, text)
    if expected is not None and count != expected:
        raise ValueError(f"{label}: expected {expected} replacement(s), made {count}")
    if expected is None and count < min_count:
        raise ValueError(f"{label}: expected at least {min_count} replacement(s), made {count}")
    return updated


CARGO_PKG_RE = re.compile(r'(?ms)(^\[package\]\s*.*?^version\s*=\s*")([0-9]+\.[0-9]+\.[0-9]+)(")')
SWIFT_NUM_RE = re.compile(r'(?ms)(enum\s+ScenaVersion\s*\{[^}]*\bnumber\s*=\s*")([0-9]+\.[0-9]+\.[0-9]+)(")')
SWIFT_BUILD_RE = re.compile(r'(?ms)(enum\s+ScenaVersion\s*\{[^}]*\bbuild\s*=\s*")([1-9][0-9]*)(")')
GO_VER_RE = re.compile(r'(?m)(AppVersion\s*=\s*")([0-9]+\.[0-9]+\.[0-9]+)(-linux")')
APPX_VER_RE = re.compile(r'(?s)(<Identity\b[^>]*\bVersion=")([0-9]+\.[0-9]+\.[0-9]+)(\.0")')
CSPROJ_VER_RE = re.compile(r'(<Version>)([0-9]+\.[0-9]+\.[0-9]+)(</Version>)')
CSPROJ_ASM_RE = re.compile(r'(<AssemblyVersion>)([0-9]+\.[0-9]+\.[0-9]+)(\.0</AssemblyVersion>)')
CSPROJ_FILE_RE = re.compile(r'(<FileVersion>)([0-9]+\.[0-9]+\.[0-9]+)(\.0</FileVersion>)')
CLIRUNNER_CS_RE = re.compile(r'(Assembly\.GetName\(\)\.Version\?\.ToString\(\)\s*\?\?\s*")([0-9]+\.[0-9]+\.[0-9]+)(")')
UPDATE_CHECK_CS_RE = re.compile(r'(return\s+v\s+is\s+null\s*\?\s*")([0-9]+\.[0-9]+\.[0-9]+)("\s*:)')
README_VER_RE = re.compile(r'(version\s+`)([0-9]+\.[0-9]+\.[0-9]+)\s+\(([1-9][0-9]*)\)(`)')
README_LINUX_TAR_RE = re.compile(r'(scena-)([0-9]+\.[0-9]+\.[0-9]+)(-linux-x86_64\.tar\.gz(?:\.sig)?)')
README_WIN_ZIP_RE = re.compile(r'(Scena-)([0-9]+\.[0-9]+\.[0-9]+)(-windows-(?:arm64|x64)\.zip)')


def _read(root: Path, rel: str) -> str:
    path = root / rel
    if not path.is_file():
        raise FileNotFoundError(f"missing versioned file: {rel}")
    return path.read_text(encoding="utf-8")


def _write(root: Path, rel: str, content: str) -> None:
    (root / rel).write_text(content, encoding="utf-8")


def collect_versions(root: Path) -> tuple[dict[str, str], dict[str, str]]:
    """Returns (version_slots, build_slots) mapping slot label -> observed value."""
    versions: dict[str, str] = {}
    builds: dict[str, str] = {}

    cargo = _read(root, "core/Cargo.toml")
    versions["core/Cargo.toml [package].version"] = _extract_single(
        re.compile(r'(?ms)^\[package\]\s*.*?^version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"'),
        cargo,
        "core/Cargo.toml",
    )

    swift = _read(root, "apps/apple/Sources/ScenaApp/CLIRunner.swift")
    versions["apps/apple/Sources/ScenaApp/CLIRunner.swift ScenaVersion.number"] = _extract_single(
        re.compile(r'(?ms)enum\s+ScenaVersion\s*\{[^}]*\bnumber\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"'),
        swift,
        "CLIRunner.swift number",
    )
    builds["apps/apple/Sources/ScenaApp/CLIRunner.swift ScenaVersion.build"] = _extract_single(
        re.compile(r'(?ms)enum\s+ScenaVersion\s*\{[^}]*\bbuild\s*=\s*"([1-9][0-9]*)"'),
        swift,
        "CLIRunner.swift build",
    )

    go_cli = _read(root, "apps/linux/internal/ui/cli.go")
    versions["apps/linux/internal/ui/cli.go AppVersion"] = _extract_single(
        re.compile(r'(?m)AppVersion\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)-linux"'),
        go_cli,
        "cli.go AppVersion",
    )

    appx = _read(root, "apps/windows/Package.appxmanifest")
    versions["apps/windows/Package.appxmanifest Identity.Version"] = _extract_single(
        re.compile(r'(?s)<Identity\b[^>]*\bVersion="([0-9]+\.[0-9]+\.[0-9]+)\.0"'),
        appx,
        "Package.appxmanifest Identity.Version",
    )

    csproj = _read(root, "apps/windows/Scena.Windows.csproj")
    versions["apps/windows/Scena.Windows.csproj Version"] = _extract_single(
        re.compile(r'<Version>([0-9]+\.[0-9]+\.[0-9]+)</Version>'),
        csproj,
        "Scena.Windows.csproj Version",
    )
    versions["apps/windows/Scena.Windows.csproj AssemblyVersion"] = _extract_single(
        re.compile(r'<AssemblyVersion>([0-9]+\.[0-9]+\.[0-9]+)\.0</AssemblyVersion>'),
        csproj,
        "Scena.Windows.csproj AssemblyVersion",
    )
    versions["apps/windows/Scena.Windows.csproj FileVersion"] = _extract_single(
        re.compile(r'<FileVersion>([0-9]+\.[0-9]+\.[0-9]+)\.0</FileVersion>'),
        csproj,
        "Scena.Windows.csproj FileVersion",
    )

    cli_cs = _read(root, "apps/windows/Services/CliRunner.cs")
    cs_matches = _extract_all(
        re.compile(r'Assembly\.GetName\(\)\.Version\?\.ToString\(\)\s*\?\?\s*"([0-9]+\.[0-9]+\.[0-9]+)"'),
        cli_cs,
        "CliRunner.cs fallback literals",
        min_count=2,
    )
    for idx, val in enumerate(cs_matches, start=1):
        versions[f"apps/windows/Services/CliRunner.cs fallback #{idx}"] = val

    updater_cs = _read(root, "apps/windows/Services/UpdateCheckerService.cs")
    versions["apps/windows/Services/UpdateCheckerService.cs fallback"] = _extract_single(
        re.compile(r'return\s+v\s+is\s+null\s*\?\s*"([0-9]+\.[0-9]+\.[0-9]+)"\s*:'),
        updater_cs,
        "UpdateCheckerService.cs fallback",
    )

    readme = _read(root, "README.md")
    rm_match = list(re.finditer(r'version\s+`([0-9]+\.[0-9]+\.[0-9]+)\s+\(([1-9][0-9]*)\)`', readme))
    if len(rm_match) != 1:
        raise ValueError(f"README.md version line: expected 1 match, found {len(rm_match)}")
    versions["README.md version line"] = rm_match[0].group(1)
    builds["README.md build line"] = rm_match[0].group(2)

    for idx, val in enumerate(
        _extract_all(
            re.compile(r'scena-([0-9]+\.[0-9]+\.[0-9]+)-linux-x86_64\.tar\.gz(?:\.sig)?'),
            readme,
            "README.md Linux asset names",
            min_count=1,
        ),
        start=1,
    ):
        versions[f"README.md linux asset #{idx}"] = val

    for idx, val in enumerate(
        _extract_all(
            re.compile(r'Scena-([0-9]+\.[0-9]+\.[0-9]+)-windows-(?:arm64|x64)\.zip'),
            readme,
            "README.md Windows asset names",
            min_count=2,
        ),
        start=1,
    ):
        versions[f"README.md windows asset #{idx}"] = val

    return versions, builds


def check_versions(root: Path) -> tuple[bool, str, str, list[str]]:
    versions, builds = collect_versions(root)
    distinct_versions = sorted(set(versions.values()))
    distinct_builds = sorted(set(builds.values()))
    errors: list[str] = []
    if len(distinct_versions) != 1:
        errors.append(f"Version drift detected: {', '.join(distinct_versions)}")
        for label, val in versions.items():
            errors.append(f"  {label} = {val}")
    if len(distinct_builds) != 1:
        errors.append(f"Build drift detected: {', '.join(distinct_builds)}")
        for label, val in builds.items():
            errors.append(f"  {label} = {val}")
    if errors:
        return False, distinct_versions[0], distinct_builds[0], errors
    return True, distinct_versions[0], distinct_builds[0], []


def bump_versions(root: Path, version: str, build: str) -> list[str]:
    if not SEMVER_RE.fullmatch(version):
        raise ValueError(f"Invalid --version '{version}' (expected X.Y.Z)")
    if not BUILD_RE.fullmatch(build):
        raise ValueError(f"Invalid --build '{build}' (expected positive integer)")

    updates: list[tuple[str, str]] = []

    cargo = _read(root, "core/Cargo.toml")
    cargo_new = _replace_exact(CARGO_PKG_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", cargo, "core/Cargo.toml", expected=1)
    updates.append(("core/Cargo.toml", cargo_new))

    swift = _read(root, "apps/apple/Sources/ScenaApp/CLIRunner.swift")
    swift_new = _replace_exact(SWIFT_NUM_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", swift, "CLIRunner.swift number", expected=1)
    swift_new = _replace_exact(SWIFT_BUILD_RE, lambda m: f"{m.group(1)}{build}{m.group(3)}", swift_new, "CLIRunner.swift build", expected=1)
    updates.append(("apps/apple/Sources/ScenaApp/CLIRunner.swift", swift_new))

    go_cli = _read(root, "apps/linux/internal/ui/cli.go")
    go_new = _replace_exact(GO_VER_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", go_cli, "cli.go AppVersion", expected=1)
    updates.append(("apps/linux/internal/ui/cli.go", go_new))

    appx = _read(root, "apps/windows/Package.appxmanifest")
    appx_new = _replace_exact(APPX_VER_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", appx, "Package.appxmanifest", expected=1)
    updates.append(("apps/windows/Package.appxmanifest", appx_new))

    csproj = _read(root, "apps/windows/Scena.Windows.csproj")
    csproj_new = _replace_exact(CSPROJ_VER_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", csproj, "csproj Version", expected=1)
    csproj_new = _replace_exact(CSPROJ_ASM_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", csproj_new, "csproj AssemblyVersion", expected=1)
    csproj_new = _replace_exact(CSPROJ_FILE_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", csproj_new, "csproj FileVersion", expected=1)
    updates.append(("apps/windows/Scena.Windows.csproj", csproj_new))

    cli_cs = _read(root, "apps/windows/Services/CliRunner.cs")
    cli_cs_new = _replace_exact(CLIRUNNER_CS_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", cli_cs, "CliRunner.cs fallbacks", expected=2)
    updates.append(("apps/windows/Services/CliRunner.cs", cli_cs_new))

    updater_cs = _read(root, "apps/windows/Services/UpdateCheckerService.cs")
    updater_cs_new = _replace_exact(UPDATE_CHECK_CS_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", updater_cs, "UpdateCheckerService.cs fallback", expected=1)
    updates.append(("apps/windows/Services/UpdateCheckerService.cs", updater_cs_new))

    readme = _read(root, "README.md")
    readme_new = _replace_exact(README_VER_RE, lambda m: f"{m.group(1)}{version} ({build}){m.group(4)}", readme, "README.md version line", expected=1)
    readme_new = _replace_exact(README_LINUX_TAR_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", readme_new, "README.md linux assets", min_count=1)
    readme_new = _replace_exact(README_WIN_ZIP_RE, lambda m: f"{m.group(1)}{version}{m.group(3)}", readme_new, "README.md windows assets", min_count=2)
    updates.append(("README.md", readme_new))

    # Write only after all replacements validate cleanly.
    changed: list[str] = []
    for rel, content in updates:
        _write(root, rel, content)
        changed.append(rel)
    return changed


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=REPO_ROOT, help="repository root directory")
    parser.add_argument("--check", action="store_true", help="verify all versioned files match one version and build")
    parser.add_argument("--version", help="new semantic version (X.Y.Z)")
    parser.add_argument("--build", help="new positive integer build number (N)")
    args = parser.parse_args(argv)

    root = args.root.resolve()
    if args.check:
        if args.version or args.build:
            parser.error("--check cannot be combined with --version/--build")
        try:
            ok, ver, bld, errors = check_versions(root)
        except (OSError, ValueError) as exc:
            print(f"ERROR: {exc}", file=sys.stderr)
            return 1
        if not ok:
            print("ERROR: Version/build mismatch across repository:", file=sys.stderr)
            for line in errors:
                print(line, file=sys.stderr)
            return 1
        print(f"OK: All versioned files match {ver} ({bld})")
        return 0

    if not args.version or not args.build:
        parser.error("supply --check, or both --version X.Y.Z and --build N")

    try:
        changed = bump_versions(root, args.version, args.build)
        ok, ver, bld, errors = check_versions(root)
    except (OSError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    if not ok:
        print("ERROR: Post-bump consistency check failed:", file=sys.stderr)
        for line in errors:
            print(line, file=sys.stderr)
        return 1
    print(f"OK: Bumped {len(changed)} files to {ver} ({bld}):")
    for rel in changed:
        print(f"  {rel}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
