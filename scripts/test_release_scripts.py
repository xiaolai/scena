#!/usr/bin/env python3
"""Unit tests for Scena release, bundling, and plugin-check scripts."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = Path(__file__).resolve().parent
INSTALL_CEF = SCRIPTS_DIR / "install-linux-cef.sh"
BUILD_APP = SCRIPTS_DIR / "build-app.sh"
PACKAGE_LINUX = SCRIPTS_DIR / "package-linux-release.sh"


def _load_module(name: str, filename: str):
    path = SCRIPTS_DIR / filename
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


bundle_libmpv = _load_module("bundle_libmpv", "bundle-libmpv.py")
bump_version = _load_module("bump_version", "bump-version.py")
sign_appcast = _load_module("sign_appcast", "sign-appcast.py")
cover_check = _load_module("weekly_plugin_cover_check", "weekly-plugin-cover-check.py")


class InstallLinuxCEFTests(unittest.TestCase):
    def test_print_manifest_valid_json(self) -> None:
        proc = subprocess.run(
            ["bash", str(INSTALL_CEF), "--print-manifest"],
            check=True,
            capture_output=True,
            text=True,
        )
        doc = json.loads(proc.stdout)
        self.assertEqual(doc["platform"], "linux64")
        self.assertEqual(doc["arch"], "x86_64")
        self.assertEqual(doc["distribution"], "minimal")
        self.assertTrue(doc["url"].startswith("https://cef-builds.spotifycdn.com/"))
        self.assertRegex(doc["sha256"], r"^[0-9a-f]{64}$")
        self.assertEqual(doc["widevine_policy"], "optional-local-symlink-only-never-bundled")
        self.assertIn("libcef.so", doc["runtime_files"])

    def test_print_manifest_arch_x86_64_and_arm64(self) -> None:
        cases = [
            ("x86_64", "x86_64", "linux64", "_linux64_minimal.tar.xz"),
            ("amd64", "x86_64", "linux64", "_linux64_minimal.tar.xz"),
            ("arm64", "arm64", "linuxarm64", "_linuxarm64_minimal.tar.xz"),
            ("aarch64", "arm64", "linuxarm64", "_linuxarm64_minimal.tar.xz"),
        ]
        for flag_val, exp_arch, exp_platform, exp_suffix in cases:
            with self.subTest(arch=flag_val):
                proc = subprocess.run(
                    ["bash", str(INSTALL_CEF), "--print-manifest", "--arch", flag_val],
                    check=True,
                    capture_output=True,
                    text=True,
                )
                doc = json.loads(proc.stdout)
                self.assertEqual(doc["arch"], exp_arch)
                self.assertEqual(doc["platform"], exp_platform)
                self.assertTrue(doc["archive"].endswith(exp_suffix))
                self.assertTrue(doc["url"].endswith(exp_suffix))
                self.assertRegex(doc["sha256"], r"^[0-9a-f]{64}$")
                self.assertRegex(doc["sha1"], r"^[0-9a-f]{40}$")
                self.assertGreater(doc["size_bytes"], 0)

    def test_print_manifest_custom_version_arm64_has_no_pinned_hash(self) -> None:
        proc = subprocess.run(
            [
                "bash",
                str(INSTALL_CEF),
                "--print-manifest",
                "--arch",
                "arm64",
                "--version",
                "150.0.99+chromium-150.0.0.0",
            ],
            check=True,
            capture_output=True,
            text=True,
        )
        doc = json.loads(proc.stdout)
        self.assertEqual(doc["platform"], "linuxarm64")
        self.assertEqual(doc["arch"], "arm64")
        self.assertEqual(doc["archive"], "cef_binary_150.0.99+chromium-150.0.0.0_linuxarm64_minimal.tar.xz")
        self.assertIsNone(doc["sha256"])
        self.assertIsNone(doc["sha1"])
        self.assertIsNone(doc["size_bytes"])

    def test_dry_run_arm64(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "cef-arm64"
            proc = subprocess.run(
                ["bash", str(INSTALL_CEF), "--dry-run", "--arch", "arm64", "--dest", str(dest), "--no-widevine"],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertIn("DRY RUN: CEF Linux arm64 installer", proc.stdout)
            self.assertIn("platform:     linuxarm64", proc.stdout)
            self.assertIn("linuxarm64_minimal.tar.xz", proc.stdout)

    def test_rejects_unsupported_arch(self) -> None:
        for bad_arch in ("riscv64", "i686", "armv7l", "ppc64le", "unknown"):
            with self.subTest(arch=bad_arch):
                proc = subprocess.run(
                    ["bash", str(INSTALL_CEF), "--arch", bad_arch, "--print-manifest"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(proc.returncode, 2)
                self.assertIn("Unsupported --arch", proc.stderr)

    def test_auto_detects_linux_uname_arch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp)
            fake_uname = bin_dir / "uname"
            env_base = os.environ.copy()
            env_base["PATH"] = f"{bin_dir}:{env_base.get('PATH', '')}"

            for machine, exp_platform, exp_arch in (
                ("x86_64", "linux64", "x86_64"),
                ("aarch64", "linuxarm64", "arm64"),
                ("arm64", "linuxarm64", "arm64"),
            ):
                with self.subTest(machine=machine):
                    fake_uname.write_text(
                        f'#!/bin/sh\nif [ "$1" = "-s" ]; then echo Linux; else echo {machine}; fi\n',
                        encoding="utf-8",
                    )
                    fake_uname.chmod(0o755)
                    proc = subprocess.run(
                        ["bash", str(INSTALL_CEF), "--print-manifest"],
                        check=True,
                        capture_output=True,
                        text=True,
                        env=env_base,
                    )
                    doc = json.loads(proc.stdout)
                    self.assertEqual(doc["platform"], exp_platform)
                    self.assertEqual(doc["arch"], exp_arch)

            fake_uname.write_text(
                '#!/bin/sh\nif [ "$1" = "-s" ]; then echo Linux; else echo riscv64; fi\n',
                encoding="utf-8",
            )
            fake_uname.chmod(0o755)
            bad = subprocess.run(
                ["bash", str(INSTALL_CEF), "--print-manifest"],
                capture_output=True,
                text=True,
                env=env_base,
            )
            self.assertEqual(bad.returncode, 2)
            self.assertIn("Unsupported Linux architecture", bad.stderr)

    def test_dry_run_honors_dest_and_no_widevine(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "custom-cef"
            proc = subprocess.run(
                ["bash", str(INSTALL_CEF), "--dry-run", "--dest", str(dest), "--no-widevine"],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertIn("DRY RUN:", proc.stdout)
            self.assertIn(str(dest), proc.stdout)
            self.assertIn("disabled (--no-widevine)", proc.stdout)
            self.assertFalse(dest.exists())

    def test_local_archive_sha256_extract_and_verify_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive_src = root / "cef_binary_custom_linux64_minimal"
            (archive_src / "Release").mkdir(parents=True)
            (archive_src / "Resources" / "locales").mkdir(parents=True)
            (archive_src / "Release" / "libcef.so").write_bytes(b"fake-libcef")
            (archive_src / "Release" / "v8_context_snapshot.bin").write_bytes(b"fake-v8")
            (archive_src / "Release" / "libvk_swiftshader.so").write_bytes(b"fake-sw")
            (archive_src / "Resources" / "icudtl.dat").write_bytes(b"fake-icu")
            (archive_src / "Resources" / "resources.pak").write_bytes(b"fake-pak")
            (archive_src / "Resources" / "locales" / "en-US.pak").write_bytes(b"fake-en")

            tarball = root / "fake-cef.tar.xz"
            with tarfile.open(tarball, "w:xz") as tf:
                tf.add(archive_src, arcname=archive_src.name)
            digest = hashlib.sha256(tarball.read_bytes()).hexdigest()

            dest = root / "installed-cef"
            bad = subprocess.run(
                [
                    "bash",
                    str(INSTALL_CEF),
                    "--archive",
                    str(tarball),
                    "--sha256",
                    "0" * 64,
                    "--dest",
                    str(dest),
                    "--no-widevine",
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("SHA-256 mismatch", bad.stderr)
            self.assertFalse(dest.exists())

            subprocess.run(
                [
                    "bash",
                    str(INSTALL_CEF),
                    "--archive",
                    str(tarball),
                    "--sha256",
                    digest,
                    "--dest",
                    str(dest),
                    "--no-widevine",
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertTrue((dest / "libcef.so").is_file())
            self.assertTrue((dest / "icudtl.dat").is_file())
            self.assertTrue((dest / "resources.pak").is_file())
            self.assertTrue((dest / "locales" / "en-US.pak").is_file())
            self.assertTrue((dest / "cef-manifest.json").is_file())

            verify = subprocess.run(
                ["bash", str(INSTALL_CEF), "--verify-only", "--dest", str(dest)],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertIn("OK: Verified CEF runtime", verify.stdout)

    def test_verify_only_fails_on_incomplete_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            proc = subprocess.run(
                ["bash", str(INSTALL_CEF), "--verify-only", "--dest", tmp],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("incomplete", proc.stderr)

    def test_rejects_version_traversal_and_control_chars(self) -> None:
        bad_versions = [
            "../1.0.0",
            "1.0.0/evil",
            "1.0.0\\evil",
            "1.0.0..1",
            "1.0 0",
            "1.0\t0",
            "1.0\n0",
            "1.0\x070",
        ]
        for bad in bad_versions:
            with self.subTest(version=bad):
                proc = subprocess.run(
                    ["bash", str(INSTALL_CEF), "--version", bad, "--dry-run"],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(proc.returncode, 2)
                self.assertIn("Invalid --version", proc.stderr)

    def _build_tarball_with_symlink(self, root: Path, escape_in_locales: bool) -> tuple[Path, str]:
        secret = root / "outside-secret.txt"
        secret.write_bytes(b"do-not-copy")
        archive_src = root / "cef_binary_custom_linux64_minimal"
        (archive_src / "Release").mkdir(parents=True)
        (archive_src / "Resources" / "locales").mkdir(parents=True)
        (archive_src / "Release" / "libcef.so").write_bytes(b"fake-libcef")
        (archive_src / "Release" / "v8_context_snapshot.bin").write_bytes(b"fake-v8")
        (archive_src / "Resources" / "icudtl.dat").write_bytes(b"fake-icu")
        (archive_src / "Resources" / "resources.pak").write_bytes(b"fake-pak")
        (archive_src / "Resources" / "locales" / "en-US.pak").write_bytes(b"fake-en")

        tarball = root / "evil-cef.tar.xz"
        with tarfile.open(tarball, "w:xz") as tf:
            tf.add(archive_src, arcname=archive_src.name)
            ti = tarfile.TarInfo(
                name=(
                    f"{archive_src.name}/Resources/locales/evil.pak"
                    if escape_in_locales
                    else f"{archive_src.name}/Release/libvk_swiftshader.so"
                )
            )
            ti.type = tarfile.SYMTYPE
            ti.linkname = "../../../../outside-secret.txt" if escape_in_locales else "../../../outside-secret.txt"
            tf.addfile(ti)
        digest = hashlib.sha256(tarball.read_bytes()).hexdigest()
        return tarball, digest

    def test_rejects_symlink_escape_in_release_and_locales(self) -> None:
        for escape_in_locales in (False, True):
            with self.subTest(escape_in_locales=escape_in_locales):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    tarball, digest = self._build_tarball_with_symlink(root, escape_in_locales=escape_in_locales)
                    dest_parent = root / "install-root"
                    dest = dest_parent / "cef"
                    proc = subprocess.run(
                        [
                            "bash",
                            str(INSTALL_CEF),
                            "--archive",
                            str(tarball),
                            "--sha256",
                            digest,
                            "--dest",
                            str(dest),
                            "--no-widevine",
                        ],
                        capture_output=True,
                        text=True,
                    )
                    self.assertNotEqual(proc.returncode, 0)
                    self.assertIn("symlink escape", proc.stderr)
                    self.assertFalse(dest.exists())
                    leftovers = list(dest_parent.glob(".scena-cef-stage-*"))
                    self.assertEqual(leftovers, [])


class BumpVersionTests(unittest.TestCase):
    VERSIONED_FILES = [
        "core/Cargo.toml",
        "apps/apple/Sources/ScenaApp/CLIRunner.swift",
        "apps/linux/internal/ui/cli.go",
        "apps/windows/Package.appxmanifest",
        "apps/windows/Scena.Windows.csproj",
        "apps/windows/Services/CliRunner.cs",
        "apps/windows/Services/UpdateCheckerService.cs",
        "README.md",
    ]

    def _copy_versioned_tree(self, dest: Path) -> None:
        for rel in self.VERSIONED_FILES:
            target = dest / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO_ROOT / rel, target)

    def test_repo_check_passes(self) -> None:
        self.assertEqual(bump_version.main(["--check"]), 0)

    def test_bump_updates_all_files_and_detects_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._copy_versioned_tree(root)
            fixture = root / "apps/windows/Scena.Windows.Tests/Fixture.cs"
            fixture.parent.mkdir(parents=True, exist_ok=True)
            fixture.write_text('const string Old = "0.2.1";\n', encoding="utf-8")

            self.assertEqual(bump_version.main(["--root", str(root), "--version", "0.3.0", "--build", "12"]), 0)
            self.assertEqual(bump_version.main(["--root", str(root), "--check"]), 0)
            self.assertIn('version = "0.3.0"', (root / "core/Cargo.toml").read_text(encoding="utf-8"))
            self.assertIn('build = "12"', (root / "apps/apple/Sources/ScenaApp/CLIRunner.swift").read_text(encoding="utf-8"))
            self.assertIn('AppVersion    = "0.3.0-linux"', (root / "apps/linux/internal/ui/cli.go").read_text(encoding="utf-8"))
            self.assertIn('Version="0.3.0.0"', (root / "apps/windows/Package.appxmanifest").read_text(encoding="utf-8"))
            self.assertIn("<Version>0.3.0</Version>", (root / "apps/windows/Scena.Windows.csproj").read_text(encoding="utf-8"))
            self.assertIn("scena-0.3.0-linux-x86_64.tar.gz", (root / "README.md").read_text(encoding="utf-8"))
            self.assertIn("Scena-0.3.0-windows-arm64.zip", (root / "README.md").read_text(encoding="utf-8"))
            self.assertIn('version `0.3.0 (12)`', (root / "README.md").read_text(encoding="utf-8"))
            # Test fixtures must never be touched.
            self.assertEqual(fixture.read_text(encoding="utf-8"), 'const string Old = "0.2.1";\n')

            # Introduce drift in CliRunner.cs fallback literal and assert --check fails.
            cli_cs = root / "apps/windows/Services/CliRunner.cs"
            cli_cs.write_text(cli_cs.read_text(encoding="utf-8").replace('?? "0.3.0"', '?? "0.2.9"', 1), encoding="utf-8")
            ok, _, _, errors = bump_version.check_versions(root)
            self.assertFalse(ok)
            self.assertTrue(any("Version drift" in e for e in errors))


class BuildAppReleaseFlagTests(unittest.TestCase):
    def test_release_mode_rejects_no_sign_and_no_notarize(self) -> None:
        for flags in (["--release", "--no-sign"], ["--release", "--no-notarize"], ["--no-notarize", "--release"]):
            with self.subTest(flags=flags):
                proc = subprocess.run(
                    ["bash", str(BUILD_APP), *flags],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(proc.returncode, 2)
                self.assertIn("--release cannot be combined", proc.stderr)


class PackageLinuxReleaseTests(unittest.TestCase):
    def _make_mock_build(self, build_dir: Path, include_forbidden: str | None = None) -> None:
        (build_dir / "plugins" / "streaming" / "channels").mkdir(parents=True)
        (build_dir / "plugins" / "streaming" / "channels" / "demo.json").write_text("{}", encoding="utf-8")
        (build_dir / "scena-gtk").write_bytes(b"#!/bin/sh\necho ok\n")
        (build_dir / "scena-gtk").chmod(0o755)
        (build_dir / "scena-linux").symlink_to("scena-gtk")
        (build_dir / "libscena_core.so").write_bytes(b"fake-core")
        (build_dir / "scena-install-cef").write_bytes(b"#!/bin/sh\necho cef\n")
        (build_dir / "scena-install-cef").chmod(0o755)
        if include_forbidden:
            (build_dir / include_forbidden).write_bytes(b"forbidden")

    def test_requires_signing_key_unless_ephemeral_flag(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            build_dir = root / "build"
            self._make_mock_build(build_dir)
            env = {k: v for k, v in os.environ.items() if k != "SCENA_LINUX_SIGN_KEY"}
            proc = subprocess.run(
                ["bash", str(PACKAGE_LINUX), "--skip-build", "--build-dir", str(build_dir), "--out-dir", str(root / "out"), "--version", "0.2.1", "--arch", "x86_64"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 2)
            self.assertIn("SCENA_LINUX_SIGN_KEY", proc.stderr)

    def test_ephemeral_selfsign_packages_and_verifies_tarball(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            build_dir = root / "build"
            out_dir = root / "out"
            self._make_mock_build(build_dir)
            proc = subprocess.run(
                [
                    "bash",
                    str(PACKAGE_LINUX),
                    "--skip-build",
                    "--build-dir",
                    str(build_dir),
                    "--out-dir",
                    str(out_dir),
                    "--version",
                    "0.2.1",
                    "--arch",
                    "x86_64",
                    "--ephemeral-selfsign",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("Clean tarball audit passed", proc.stdout)
            tarball = out_dir / "scena-0.2.1-linux-x86_64.tar.gz"
            sig = out_dir / "scena-0.2.1-linux-x86_64.tar.gz.sig"
            pub = out_dir / "scena-0.2.1-linux-selfsigned.pub"
            sums = out_dir / "SHA256SUMS.txt"
            for p in (tarball, sig, pub, sums):
                self.assertTrue(p.is_file(), f"missing {p.name}")
            subprocess.run(
                ["openssl", "dgst", "-sha256", "-verify", str(pub), "-signature", str(sig), str(tarball)],
                check=True,
                capture_output=True,
            )

    def test_refuses_leaked_cef_or_widevine_in_tarball(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            build_dir = root / "build"
            out_dir = root / "out"
            self._make_mock_build(build_dir, include_forbidden="libwidevinecdm.so")
            (build_dir / "scena-cef-helper").write_bytes(b"helper")
            # Top-level libwidevinecdm.so is excluded by the allowlist stage.
            proc = subprocess.run(
                [
                    "bash",
                    str(PACKAGE_LINUX),
                    "--skip-build",
                    "--build-dir",
                    str(build_dir),
                    "--out-dir",
                    str(out_dir),
                    "--version",
                    "0.2.1",
                    "--arch",
                    "x86_64",
                    "--ephemeral-selfsign",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            with tarfile.open(out_dir / "scena-0.2.1-linux-x86_64.tar.gz", "r:gz") as tf:
                names = tf.getnames()
            self.assertFalse(any("widevine" in n.lower() or "libcef" in n.lower() for n in names))
            self.assertIn("Clean tarball audit passed", proc.stdout)

            # A forbidden artifact leaked inside plugins/streaming/channels/ must fail closed.
            bad_out = root / "bad-out"
            (build_dir / "plugins" / "streaming" / "channels" / "libcef.so").write_bytes(b"leaked")
            bad = subprocess.run(
                [
                    "bash",
                    str(PACKAGE_LINUX),
                    "--skip-build",
                    "--build-dir",
                    str(build_dir),
                    "--out-dir",
                    str(bad_out),
                    "--version",
                    "0.2.1",
                    "--arch",
                    "x86_64",
                    "--ephemeral-selfsign",
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("forbidden CEF/Widevine artifact", bad.stderr)
            self.assertFalse((bad_out / "scena-0.2.1-linux-x86_64.tar.gz").exists())


class SignAppcastTests(unittest.TestCase):
    def test_validate_app_defaults_require_notarized_true(self) -> None:
        import inspect

        sig = inspect.signature(sign_appcast.validate_app)
        self.assertIs(sig.parameters["require_notarized"].default, True)
        pkg_sig = inspect.signature(sign_appcast.package)
        self.assertIs(pkg_sig.parameters["require_notarized"].default, True)

    def test_validate_app_invokes_stapler_by_default(self) -> None:
        import plistlib

        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "Scena.app"
            (app / "Contents").mkdir(parents=True)
            info = {
                **sign_appcast.REQUIRED,
                "CFBundleShortVersionString": "1.2.3",
                "CFBundleVersion": "42",
            }
            with (app / "Contents" / "Info.plist").open("wb") as fh:
                plistlib.dump(info, fh)

            calls: list[tuple[object, ...]] = []

            def fake_run(*cmd):
                calls.append(cmd)
                return ""

            with mock.patch.object(sign_appcast, "run", side_effect=fake_run):
                sign_appcast.validate_app(app)
            self.assertEqual(calls[0][0], "/usr/bin/codesign")
            self.assertEqual(calls[1], ("/usr/bin/xcrun", "stapler", "validate", app))

            calls.clear()
            with mock.patch.object(sign_appcast, "run", side_effect=fake_run):
                sign_appcast.validate_app(app, require_notarized=False)
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0][0], "/usr/bin/codesign")

    def test_package_with_previous_dir_invokes_generate_appcast_and_collects_deltas(self) -> None:
        import base64
        import plistlib

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "Scena.app"
            (app / "Contents").mkdir(parents=True)
            pub_key = base64.b64encode(b"k" * 32).decode("ascii")
            info = {
                **sign_appcast.REQUIRED,
                "CFBundleShortVersionString": "0.3.0",
                "CFBundleVersion": "12",
                "SUPublicEDKey": pub_key,
            }
            with (app / "Contents" / "Info.plist").open("wb") as fh:
                plistlib.dump(info, fh)
            prev_dir = root / "prev"
            prev_dir.mkdir()
            (prev_dir / "Scena-0.2.1-macos-arm64.zip").write_bytes(b"old-zip")
            out_dir = root / "out"
            recorded: list[tuple[object, ...]] = []

            def fake_run(*cmd):
                recorded.append(cmd)
                exe = str(cmd[0])
                if exe.endswith("sparkle-tools.sh"):
                    return str(root / "sparkle")
                if exe.endswith("generate_keys"):
                    return pub_key
                if exe.endswith("ditto"):
                    Path(cmd[-1]).write_bytes(b"new-zip-bytes")
                    return ""
                if exe.endswith("generate_appcast"):
                    feed_out = Path(cmd[cmd.index("-o") + 1])
                    feed_stage = Path(cmd[-1])
                    (feed_stage / "Scena12-8.delta").write_bytes(b"delta-bytes")
                    feed_out.write_text("<rss/>", encoding="utf-8")
                    return ""
                return ""

            with mock.patch.object(sign_appcast, "run", side_effect=fake_run):
                result = sign_appcast.package(app, out_dir, notes="Release notes", require_notarized=False, previous_dir=prev_dir)

            self.assertEqual(result["deltas"], ["Scena12-8.delta"])
            self.assertTrue((out_dir / "Scena-0.3.0-macos-arm64.zip").is_file())
            self.assertTrue((out_dir / "Scena12-8.delta").is_file())
            self.assertTrue((out_dir / "appcast.xml").is_file())
            gen_calls = [c for c in recorded if str(c[0]).endswith("generate_appcast")]
            self.assertEqual(len(gen_calls), 1)
            self.assertIn("--maximum-versions", gen_calls[0])
            self.assertIn("--embed-release-notes", gen_calls[0])
            self.assertIn("--versions", gen_calls[0])
            self.assertTrue(any(str(c[0]).endswith("sign_update") and "--verify" in c for c in recorded))

    def test_collect_previous_archives_rejects_empty_or_missing_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp)
            with self.assertRaises(ValueError):
                sign_appcast._collect_previous_archives(empty, "Scena-0.3.0-macos-arm64.zip")
            with self.assertRaises(ValueError):
                sign_appcast._collect_previous_archives(empty / "missing", "Scena-0.3.0-macos-arm64.zip")


class BundleLibmpvTests(unittest.TestCase):
    def test_parse_otool_libraries_skips_self_id_only(self) -> None:
        sample = (
            "/opt/homebrew/opt/mpv/lib/libmpv.2.dylib:\n"
            "\t/opt/homebrew/opt/mpv/lib/libmpv.2.dylib (compatibility version 2.0.0, current version 2.0.0)\n"
            "\t/opt/homebrew/opt/libass/lib/libass.9.dylib (compatibility version 14.0.0, current version 14.2.0)\n"
            "\t/System/Library/Frameworks/Metal.framework/Versions/A/Metal (compatibility version 1.0.0, current version 1.0.0)\n"
        )
        deps = bundle_libmpv.parse_otool_libraries(sample, self_id="/opt/homebrew/opt/mpv/lib/libmpv.2.dylib")
        self.assertEqual(
            deps,
            [
                "/opt/homebrew/opt/libass/lib/libass.9.dylib",
                "/System/Library/Frameworks/Metal.framework/Versions/A/Metal",
            ],
        )

    def test_resolve_rpath_with_loader_path_and_symlink(self) -> None:
        known = {"/opt/homebrew/Cellar/brotli/1.2.1/lib/libbrotlicommon.1.dylib"}
        resolved = bundle_libmpv.resolve_dylib_reference(
            "@rpath/libbrotlicommon.1.dylib",
            loader_path="/opt/homebrew/Cellar/brotli/1.2.1/lib/libbrotlidec.1.2.1.dylib",
            rpaths=["@loader_path/../lib"],
            exists_fn=lambda p: p in known,
            realpath_fn=lambda p: p.replace(".1.dylib", ".1.2.1.dylib"),
        )
        self.assertEqual(resolved, "/opt/homebrew/Cellar/brotli/1.2.1/lib/libbrotlicommon.1.2.1.dylib")

    def test_assign_bundle_names_disambiguates_collisions(self) -> None:
        root = "/opt/homebrew/Cellar/mpv/0.42.0/lib/libmpv.2.dylib"
        dep_a = "/opt/homebrew/Cellar/pkgA/1.0/lib/libdup.1.dylib"
        dep_b = "/opt/homebrew/Cellar/pkgB/2.0/lib/libdup.1.dylib"
        names = bundle_libmpv.assign_bundle_names([root, dep_a, dep_b], root)
        self.assertEqual(names[root], "libmpv.2.dylib")
        self.assertNotEqual(names[dep_a], names[dep_b])
        self.assertTrue(names[dep_a].startswith("libdup.1-"))
        self.assertTrue(names[dep_b].startswith("libdup.1-"))

    def test_discover_graph_walks_transitive_and_skips_system(self) -> None:
        root = "/opt/homebrew/Cellar/mpv/0.42/lib/libmpv.2.dylib"
        dep_a = "/opt/homebrew/Cellar/a/1/lib/liba.1.dylib"
        dep_b = "/opt/homebrew/Cellar/b/1/lib/libb.1.dylib"
        fake_graph = {
            root: (root, [dep_a, "/usr/lib/libSystem.B.dylib"], []),
            dep_a: (dep_a, ["@rpath/libb.1.dylib"], ["@loader_path/../../../b/1/lib"]),
            dep_b: (dep_b, ["/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation"], []),
        }
        r_real, nodes = bundle_libmpv.discover_dependency_graph(
            "/opt/homebrew/lib/libmpv.2.dylib",
            inspect_fn=lambda p: fake_graph[p],
            exists_fn=lambda p: p in fake_graph or p == "/opt/homebrew/lib/libmpv.2.dylib",
            realpath_fn=lambda p: root if p == "/opt/homebrew/lib/libmpv.2.dylib" else p,
        )
        self.assertEqual(r_real, root)
        self.assertEqual(set(nodes.keys()), {root, dep_a, dep_b})

    def test_verify_no_external_refs_catches_homebrew_and_usr_local(self) -> None:
        fake = {
            "/tmp/libmpv.2.dylib": ("@rpath/libmpv.2.dylib", ["/opt/homebrew/lib/libfoo.dylib"], []),
            "/tmp/libfoo.dylib": ("/usr/local/lib/libfoo.dylib", [], ["/opt/homebrew/lib"]),
        }
        violations = bundle_libmpv.verify_no_external_refs(
            [Path("/tmp/libmpv.2.dylib"), Path("/tmp/libfoo.dylib")],
            inspect_fn=lambda p: fake[p],
        )
        self.assertEqual(len(violations), 3)

    def test_rewrite_target_layout(self) -> None:
        self.assertEqual(
            bundle_libmpv.rewrite_target_for_dep(owner_is_root=True, target_is_root=False, target_name="libass.9.dylib"),
            "@loader_path/libmpv/libass.9.dylib",
        )
        self.assertEqual(
            bundle_libmpv.rewrite_target_for_dep(owner_is_root=False, target_is_root=False, target_name="libass.9.dylib"),
            "@loader_path/libass.9.dylib",
        )
        self.assertEqual(
            bundle_libmpv.rewrite_target_for_dep(owner_is_root=False, target_is_root=True, target_name="libmpv.2.dylib"),
            "@loader_path/../libmpv.2.dylib",
        )


class CoverCheckTests(unittest.TestCase):
    def test_discovers_all_29_channel_manifests(self) -> None:
        manifests = cover_check.discover_channel_manifests()
        self.assertEqual(len(manifests), 29)
        slugs = [slug for slug, _ in manifests]
        self.assertIn("youtube", slugs)
        self.assertIn("kindle", slugs)
        self.assertIn("weread", slugs)

    def test_classify_http_responses(self) -> None:
        cls, _ = cover_check.classify_http_response(
            200,
            {},
            b"<html><title>Home</title></html>",
            initial_url="https://example.com/",
            final_url="https://example.com/",
        )
        self.assertEqual(cls, "ok")

        cls, _ = cover_check.classify_http_response(
            200,
            {},
            b"<html>Sign in</html>",
            initial_url="https://www.hulu.com/",
            final_url="https://registerdisney.go.com/login",
            auth_hosts=["registerdisney.go.com"],
        )
        self.assertEqual(cls, "auth-gated")

        cls, _ = cover_check.classify_http_response(
            451,
            {},
            b"Not available in your country",
            initial_url="https://example.com/",
            final_url="https://example.com/",
        )
        self.assertEqual(cls, "geo-blocked")

        cls, _ = cover_check.classify_http_response(
            403,
            {"cf-mitigated": "challenge"},
            b"Just a moment...",
            initial_url="https://example.com/",
            final_url="https://example.com/",
        )
        self.assertEqual(cls, "bot-challenged")

        cls, _ = cover_check.classify_http_response(
            500,
            {},
            b"Internal Server Error",
            initial_url="https://example.com/",
            final_url="https://example.com/",
        )
        self.assertEqual(cls, "error")


class PackagingManifestsTests(unittest.TestCase):
    PACKAGING_DIR = REPO_ROOT / "packaging"

    @staticmethod
    def _load_yaml(path: Path) -> dict:
        try:
            import yaml  # type: ignore
        except ModuleNotFoundError:
            ruby_script = (
                "require 'yaml'; require 'json'; require 'date'; "
                "data = YAML.safe_load(File.read(ARGV[0]), [Date], [], true); "
                "def norm(x); case x; when Date; x.strftime('%Y-%m-%d'); "
                "when Hash; x.transform_values { |v| norm(v) }; "
                "when Array; x.map { |v| norm(v) }; else; x; end; end; "
                "puts JSON.generate(norm(data))"
            )
            proc = subprocess.run(
                ["ruby", "-e", ruby_script, str(path)],
                check=True,
                capture_output=True,
                text=True,
            )
            return json.loads(proc.stdout)
        with path.open("r", encoding="utf-8") as fh:
            return yaml.safe_load(fh)

    def _cargo_version(self) -> str:
        import re

        text = (REPO_ROOT / "core/Cargo.toml").read_text(encoding="utf-8")
        m = re.search(r'(?ms)^\[package\]\s*.*?^version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"', text)
        self.assertIsNotNone(m)
        return m.group(1)  # type: ignore[union-attr]

    def test_linux_yaml_manifests_valid_and_assets_exist(self) -> None:
        version = self._cargo_version()
        nfpm_path = self.PACKAGING_DIR / "linux/nfpm.yaml"
        flatpak_path = self.PACKAGING_DIR / "linux/com.scenaplayer.app.yml"
        appimage_path = self.PACKAGING_DIR / "linux/AppImageBuilder.yml"

        nfpm = self._load_yaml(nfpm_path)
        self.assertEqual(nfpm["name"], "scena")
        self.assertEqual(nfpm["platform"], "linux")
        self.assertEqual(nfpm["version"], version)
        self.assertIn("deb", nfpm["overrides"])
        self.assertIn("rpm", nfpm["overrides"])
        for entry in nfpm["contents"]:
            if entry.get("type") == "symlink":
                continue
            src = entry["src"]
            if src.startswith("apps/linux/build/"):
                continue
            self.assertTrue((REPO_ROOT / src).exists(), f"nfpm missing repo asset: {src}")

        flatpak = self._load_yaml(flatpak_path)
        self.assertEqual(flatpak["id"], "com.scenaplayer.app")
        self.assertEqual(flatpak["command"], "scena-linux")
        scena_mod = flatpak["modules"][0]
        archive_src = scena_mod["sources"][0]
        self.assertEqual(archive_src["type"], "archive")
        self.assertIn(f"v{version}/scena-{version}-linux-x86_64.tar.gz", archive_src["url"])
        self.assertRegex(archive_src["sha256"], r"^[0-9a-f]{64}$")
        for src_entry in scena_mod["sources"][1:]:
            resolved = (flatpak_path.parent / src_entry["path"]).resolve()
            self.assertTrue(resolved.exists(), f"flatpak missing asset: {src_entry['path']}")

        appimage = self._load_yaml(appimage_path)
        self.assertEqual(appimage["version"], 1)
        self.assertEqual(appimage["AppDir"]["app_info"]["id"], "com.scenaplayer.app")
        self.assertEqual(appimage["AppDir"]["app_info"]["version"], version)
        self.assertEqual(appimage["AppImage"]["arch"], "x86_64")

    def test_pkgbuild_syntax_and_checksums(self) -> None:
        import re

        version = self._cargo_version()
        pkgbuild = self.PACKAGING_DIR / "linux/PKGBUILD"
        subprocess.run(["bash", "-n", str(pkgbuild)], check=True, capture_output=True, text=True)
        text = pkgbuild.read_text(encoding="utf-8")
        self.assertIn("pkgname=scena-bin", text)
        self.assertIn(f"pkgver={version}", text)
        self.assertIn("package()", text)
        sums = re.findall(r"'([0-9a-f]{64})'", text)
        self.assertGreaterEqual(len(sums), 5)
        flatpak = self._load_yaml(self.PACKAGING_DIR / "linux/com.scenaplayer.app.yml")
        self.assertIn(flatpak["modules"][0]["sources"][0]["sha256"], sums)

    def test_windows_winget_and_scoop_manifests_match(self) -> None:
        version = self._cargo_version()
        wg_dir = self.PACKAGING_DIR / "windows/winget"
        wg_ver = self._load_yaml(wg_dir / "xiaolai.Scena.yaml")
        wg_inst = self._load_yaml(wg_dir / "xiaolai.Scena.installer.yaml")
        wg_loc = self._load_yaml(wg_dir / "xiaolai.Scena.locale.en-US.yaml")
        scoop = json.loads((self.PACKAGING_DIR / "windows/scoop/scena.json").read_text(encoding="utf-8"))

        for doc, mtype in (
            (wg_ver, "version"),
            (wg_inst, "installer"),
            (wg_loc, "defaultLocale"),
        ):
            self.assertEqual(doc["PackageIdentifier"], "xiaolai.Scena")
            self.assertEqual(doc["PackageVersion"], version)
            self.assertEqual(doc["ManifestType"], mtype)
            self.assertEqual(doc["ManifestVersion"], "1.9.0")

        self.assertEqual(scoop["version"], version)
        self.assertEqual(scoop["license"], "MIT")
        by_arch = {item["Architecture"]: item for item in wg_inst["Installers"]}
        self.assertEqual(set(by_arch.keys()), {"x64", "arm64"})
        for wg_arch, scoop_arch in (("x64", "64bit"), ("arm64", "arm64")):
            wg_url = by_arch[wg_arch]["InstallerUrl"]
            wg_sha = by_arch[wg_arch]["InstallerSha256"]
            self.assertRegex(wg_sha, r"^[0-9A-F]{64}$")
            self.assertEqual(scoop["architecture"][scoop_arch]["url"], wg_url)
            self.assertEqual(scoop["architecture"][scoop_arch]["hash"], wg_sha.lower())

        self.assertEqual(wg_inst["NestedInstallerFiles"][0]["RelativeFilePath"], "Scena.Windows.exe")
        self.assertEqual(scoop["bin"][0][0], "Scena.Windows.exe")
        self.assertTrue((self.PACKAGING_DIR / "README.md").is_file())


if __name__ == "__main__":
    unittest.main(verbosity=2)
