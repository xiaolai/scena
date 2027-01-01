"""Unit tests for the scena-plugin-ytdlp stdio JSON-RPC plugin."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "bin" / "scena-ytdlp"

_LOADER = importlib.machinery.SourceFileLoader("scena_ytdlp", str(SCRIPT_PATH))
_SPEC = importlib.util.spec_from_loader(_LOADER.name, _LOADER)
assert _SPEC is not None
plugin = importlib.util.module_from_spec(_SPEC)
_LOADER.exec_module(plugin)


def _sample_heatmap(intro_spike: bool = True) -> list[dict[str, float]]:
    # 10 buckets spanning 0..100s with peaks around 25s and 75s.
    values = [
        10.0 if intro_spike else 0.2,
        0.2,
        0.9,
        0.3,
        0.2,
        0.4,
        0.2,
        0.8,
        0.2,
        0.1,
    ]
    return [
        {"start_time": i * 10.0, "end_time": (i + 1) * 10.0, "value": v}
        for i, v in enumerate(values)
    ]


def _full_info_payload(intro_spike: bool = True) -> dict:
    return {
        "title": "Big Buck Bunny Short",
        "uploader": "Blender Foundation",
        "upload_date": "20250412",
        "width": 1920,
        "height": 1080,
        "duration": 100.0,
        "thumbnail": "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg",
        "webpage_url": "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
        "chapters": [
            {"start_time": 0.0, "title": "Opening"},
            {"start_time": 35.0, "title": "Main Sequence"},
            {"start_time": 80.0, "title": "Credits"},
        ],
        "heatmap": _sample_heatmap(intro_spike=intro_spike),
    }


class ScenaYTDLPTests(unittest.TestCase):
    def test_media_inspect_full_sections_and_intro_clamp(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            media = Path(tmp) / "demo.mp4"
            media.write_bytes(b"video")
            sidecar = Path(tmp) / "demo.info.json"
            sidecar.write_text(json.dumps(_full_info_payload(intro_spike=True)), encoding="utf-8")

            resp = plugin.handle_request(
                {"jsonrpc": "2.0", "id": 7, "method": "media.inspect", "params": {"path": str(media), "duration": 100.0}}
            )
            self.assertEqual(resp["id"], 7)
            result = resp["result"]
            self.assertEqual(result["overlay"]["kind"], "timelineCurve")
            self.assertGreaterEqual(len(result["overlay"]["points"]), 32)
            self.assertTrue(len(result["overlay"]["markers"]) >= 1)
            # Intro spike at t=0..10 must not yield a marker at x < 0.05.
            self.assertTrue(all(m["normalizedX"] >= 0.05 for m in result["overlay"]["markers"]))

            inspector = result["inspector"]
            self.assertEqual(inspector["title"], "yt-dlp")
            self.assertEqual(inspector["systemImage"], "play.square.stack")
            self.assertIn("clamped", inspector["caption"].lower())

            sections = inspector["sections"]
            self.assertEqual([s["title"] for s in sections], ["Source", "Chapters", "Most Replayed"])
            self.assertEqual([s["kind"] for s in sections], ["metadata", "timelineList", "intensityList"])

            source_rows = {r["label"]: r for r in sections[0]["rows"]}
            self.assertEqual(source_rows["Channel"]["value"], "Blender Foundation")
            self.assertEqual(source_rows["Uploaded"]["value"], "2025-04-12")
            self.assertEqual(source_rows["Resolution"]["value"], "1920×1080")
            self.assertEqual(source_rows["Webpage"]["value"], "youtube.com")
            self.assertEqual(source_rows["Webpage"]["openURL"], "https://www.youtube.com/watch?v=dQw4w9WgXcQ")

            self.assertEqual(len(sections[1]["items"]), 3)
            self.assertEqual(sections[1]["items"][1]["label"], "0:35")
            self.assertEqual(sections[1]["items"][1]["title"], "Main Sequence")
            self.assertEqual(sections[1]["items"][1]["seekTo"], 35.0)

            self.assertTrue(all("seekTo" in item and "intensity" in item for item in sections[2]["items"]))

    def test_media_inspect_exact_stem_only_and_missing_or_corrupt(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            media = root / "clip.mp4"
            media.write_bytes(b"video")

            # Missing sidecar -> {}
            resp = plugin.handle_request(
                {"jsonrpc": "2.0", "id": 1, "method": "media.inspect", "params": {"path": str(media), "duration": 10.0}}
            )
            self.assertEqual(resp["result"], {})

            # Sibling with full name (<name>.info.json) must NOT be read (only <stem>.info.json).
            (root / "clip.mp4.info.json").write_text(json.dumps(_full_info_payload()), encoding="utf-8")
            resp2 = plugin.handle_request(
                {"jsonrpc": "2.0", "id": 2, "method": "media.inspect", "params": {"path": str(media), "duration": 10.0}}
            )
            self.assertEqual(resp2["result"], {})

            # Corrupt exact sidecar -> {}
            (root / "clip.info.json").write_text("{broken json", encoding="utf-8")
            resp3 = plugin.handle_request(
                {"jsonrpc": "2.0", "id": 3, "method": "media.inspect", "params": {"path": str(media), "duration": 10.0}}
            )
            self.assertEqual(resp3["result"], {})

    def test_source_strips_non_http_webpage_url(self) -> None:
        section = plugin.build_source_section(
            {"uploader": "Creator", "webpage_url": "javascript:alert(1)"}
        )
        self.assertIsNotNone(section)
        labels = [r["label"] for r in section["rows"]]
        self.assertEqual(labels, ["Channel"])

    def test_url_resolve_success_with_headers_chapters_and_heatmap(self) -> None:
        fake_info = _full_info_payload(intro_spike=False)
        fake_info["url"] = "https://cdn.example.com/media/stream.mp4?sig=xyz"
        fake_info["http_headers"] = {
            "User-Agent": "MockAgent/1.0",
            "Referer": "https://www.youtube.com/",
            "Cookie": "secret=dropme",
            "X-Bad": "line1\r\nline2",
        }
        completed = subprocess.CompletedProcess(
            args=["yt-dlp"],
            returncode=0,
            stdout=json.dumps(fake_info) + "\n",
            stderr="",
        )
        with mock.patch.object(plugin, "find_ytdlp_binary", return_value="/opt/homebrew/bin/yt-dlp"), \
             mock.patch.object(plugin, "_run_ytdlp", return_value=completed) as run_mock:
            resp = plugin.handle_request(
                {
                    "jsonrpc": "2.0",
                    "id": 9,
                    "method": "url.resolve",
                    "params": {"url": "https://www.youtube.com/watch?v=test123", "maxHeight": 720},
                }
            )
        argv = run_mock.call_args.args[0]
        self.assertIn("best[height<=720]/best", argv)
        self.assertIn("--no-playlist", argv)
        self.assertIn("--playlist-items", argv)
        self.assertEqual(argv[argv.index("--playlist-items") + 1], "1")
        self.assertIn("--", argv)

        res = resp["result"]
        self.assertEqual(res["streamURL"], "https://cdn.example.com/media/stream.mp4?sig=xyz")
        self.assertEqual(res["title"], "Big Buck Bunny Short")
        self.assertEqual(res["duration"], 100.0)
        self.assertEqual(res["thumbnailURL"], "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg")
        self.assertEqual(res["httpHeaders"], {"User-Agent": "MockAgent/1.0", "Referer": "https://www.youtube.com/"})
        self.assertEqual(res["overlay"]["kind"], "timelineCurve")
        self.assertEqual([s["title"] for s in res["inspector"]["sections"]], ["Source", "Chapters", "Most Replayed"])

    def test_url_resolve_formats_fallback_prefers_progressive_mp4(self) -> None:
        fake_info = {
            "title": "Fallback Video",
            "formats": [
                {"url": "https://cdn.example.com/video-only.mp4", "vcodec": "avc1", "acodec": "none", "ext": "mp4", "height": 1080},
                {"url": "https://cdn.example.com/playlist.m3u8", "vcodec": "avc1", "acodec": "mp4a", "protocol": "m3u8_native", "ext": "mp4", "height": 720},
                {"url": "https://cdn.example.com/progressive.mp4", "vcodec": "avc1", "acodec": "mp4a", "ext": "mp4", "height": 720},
            ],
        }
        completed = subprocess.CompletedProcess(args=["yt-dlp"], returncode=0, stdout=json.dumps(fake_info), stderr="")
        with mock.patch.object(plugin, "find_ytdlp_binary", return_value="/opt/homebrew/bin/yt-dlp"), \
             mock.patch.object(plugin, "_run_ytdlp", return_value=completed):
            resp = plugin.handle_request(
                {"jsonrpc": "2.0", "id": 10, "method": "url.resolve", "params": {"url": "https://vimeo.com/123"}}
            )
        self.assertEqual(resp["result"]["streamURL"], "https://cdn.example.com/progressive.mp4")

    def test_url_resolve_timeout_and_proxy_inheritance(self) -> None:
        self.assertEqual(plugin.YTDLP_TIMEOUT_SECONDS, 30)
        self.assertEqual(plugin.YTDLP_SOCKET_TIMEOUT_SECONDS, 15)

        fake_info = {"url": "https://cdn.example.com/video.mp4", "title": "Proxied"}
        completed = subprocess.CompletedProcess(args=["yt-dlp"], returncode=0, stdout=json.dumps(fake_info), stderr="")

        with mock.patch.dict("os.environ", {}, clear=True), \
             mock.patch.object(plugin, "proxy_bypass", return_value=False), \
             mock.patch.object(plugin, "getproxies_macosx_sysconf", return_value={"https": "http://proxy.invalid:7890", "no": "localhost"}), \
             mock.patch.object(plugin, "find_ytdlp_binary", return_value="/opt/homebrew/bin/yt-dlp"), \
             mock.patch.object(plugin, "_run_ytdlp", return_value=completed) as run_mock:
            resp = plugin.handle_request(
                {"jsonrpc": "2.0", "id": 15, "method": "url.resolve", "params": {"url": "https://www.youtube.com/watch?v=abc123"}}
            )
        argv = run_mock.call_args.args[0]
        child_env = run_mock.call_args.kwargs["env"]
        self.assertEqual(resp["result"]["streamURL"], "https://cdn.example.com/video.mp4")
        # Never pass global --proxy override; pass per-scheme env vars so yt-dlp routes per-scheme natively.
        self.assertNotIn("--proxy", argv)
        self.assertEqual(child_env.get("HTTPS_PROXY"), "http://proxy.invalid:7890")
        self.assertNotIn("HTTP_PROXY", child_env)
        self.assertEqual(child_env.get("NO_PROXY"), "localhost")
        self.assertIn("--socket-timeout", argv)
        self.assertEqual(argv[argv.index("--socket-timeout") + 1], "15")
        self.assertIn("--no-warnings", argv)
        self.assertEqual(run_mock.call_args.kwargs.get("timeout"), 30)

        # NO_PROXY alone in env must NOT drop macOS sysconf proxies.
        with mock.patch.dict("os.environ", {"NO_PROXY": "localhost"}, clear=True), \
             mock.patch.object(plugin, "proxy_bypass", return_value=False), \
             mock.patch.object(plugin, "getproxies_macosx_sysconf", return_value={"https": "http://sysconf.invalid:7890", "http": "http://sysconf-http.invalid:7890"}):
            merged_env = plugin.build_ytdlp_env("https://www.youtube.com/watch?v=abc123")
            self.assertEqual(merged_env.get("HTTPS_PROXY"), "http://sysconf.invalid:7890")
            self.assertEqual(merged_env.get("HTTP_PROXY"), "http://sysconf-http.invalid:7890")
            self.assertEqual(merged_env.get("NO_PROXY"), "localhost")

        # Explicit proxy env vars must take precedence per scheme without clobbering.
        with mock.patch.dict("os.environ", {"HTTPS_PROXY": "http://override.invalid:9999"}, clear=True), \
             mock.patch.object(plugin, "proxy_bypass", return_value=False), \
             mock.patch.object(plugin, "getproxies_macosx_sysconf", return_value={"https": "http://proxy.invalid:7890", "http": "http://http.invalid:7890"}), \
             mock.patch.object(plugin, "find_ytdlp_binary", return_value="/opt/homebrew/bin/yt-dlp"), \
             mock.patch.object(plugin, "_run_ytdlp", return_value=completed) as run_mock:
            plugin.handle_request(
                {"jsonrpc": "2.0", "id": 16, "method": "url.resolve", "params": {"url": "https://www.youtube.com/watch?v=abc123"}}
            )
        argv2 = run_mock.call_args.args[0]
        child_env2 = run_mock.call_args.kwargs["env"]
        self.assertNotIn("--proxy", argv2)
        self.assertEqual(child_env2["HTTPS_PROXY"], "http://override.invalid:9999")
        self.assertEqual(child_env2["HTTP_PROXY"], "http://http.invalid:7890")

        # proxy_bypass skips system proxy injection cleanly.
        with mock.patch.dict("os.environ", {}, clear=True), \
             mock.patch.object(plugin, "proxy_bypass", return_value=True), \
             mock.patch.object(plugin, "getproxies_macosx_sysconf", return_value={"https": "http://proxy.invalid:7890"}):
            bypassed_env = plugin.build_ytdlp_env("https://localhost/video.mp4")
            self.assertNotIn("HTTPS_PROXY", bypassed_env)

        # socks proxy maps cleanly to ALL_PROXY when unset.
        with mock.patch.dict("os.environ", {}, clear=True), \
             mock.patch.object(plugin, "proxy_bypass", return_value=False), \
             mock.patch.object(plugin, "getproxies_macosx_sysconf", return_value={"socks": "socks5://proxy.invalid:1080"}):
            socks_env = plugin.build_ytdlp_env("https://example.com/video.mp4")
            self.assertEqual(socks_env["ALL_PROXY"], "socks5://proxy.invalid:1080")

        # _run_ytdlp stays inside host process group (no start_new_session=True) and escalates SIGTERM -> SIGKILL.
        fake_proc = mock.MagicMock()
        fake_proc.poll.return_value = None
        fake_proc.wait.side_effect = [subprocess.TimeoutExpired(cmd="yt-dlp", timeout=0.5), 0]
        plugin._ACTIVE_PROCESS = fake_proc
        try:
            plugin._terminate_active_process(grace_seconds=0.05)
        finally:
            plugin._ACTIVE_PROCESS = None
        fake_proc.terminate.assert_called_once()
        fake_proc.kill.assert_called_once()

        with mock.patch.object(plugin.subprocess, "Popen") as popen_mock:
            popen_inst = mock.MagicMock()
            popen_inst.communicate.return_value = ("{}", "")
            popen_inst.returncode = 0
            popen_mock.return_value = popen_inst
            plugin._run_ytdlp(["yt-dlp"], env={}, timeout=5)
            self.assertFalse(popen_mock.call_args.kwargs.get("start_new_session", False))

        # HTTPS-only proxy must NOT be applied globally to an http:// URL.
        with mock.patch.dict("os.environ", {}, clear=True), \
             mock.patch.object(plugin, "proxy_bypass", return_value=False), \
             mock.patch.object(plugin, "getproxies", return_value={"https": "http://proxy.invalid:7890"}):
            self.assertIsNone(plugin.resolve_system_proxy("http://example.com/video.mp4"))
            self.assertEqual(
                plugin.resolve_system_proxy("https://example.com/video.mp4"),
                "http://proxy.invalid:7890",
            )
        with mock.patch.dict("os.environ", {}, clear=True), \
             mock.patch.object(plugin, "proxy_bypass", return_value=False), \
             mock.patch.object(plugin, "getproxies", return_value={"all": "http://all.invalid:1080"}):
            self.assertEqual(
                plugin.resolve_system_proxy("http://example.com/video.mp4"),
                "http://all.invalid:1080",
            )

    def test_url_resolve_empty_stdout_explains_homepage_or_playlist(self) -> None:
        completed = subprocess.CompletedProcess(args=["yt-dlp"], returncode=0, stdout="", stderr="")
        with mock.patch.object(plugin, "find_ytdlp_binary", return_value="/opt/homebrew/bin/yt-dlp"), \
             mock.patch.object(plugin, "_run_ytdlp", return_value=completed):
            resp = plugin.handle_request(
                {"jsonrpc": "2.0", "id": 17, "method": "url.resolve", "params": {"url": "https://www.youtube.com/"}}
            )
        self.assertIn("error", resp)
        self.assertIn("watch?v=", resp["error"]["message"])
        self.assertIn(".m3u8", resp["error"]["message"])

    def test_url_resolve_missing_ytdlp_returns_os_aware_error(self) -> None:
        cases = [
            ("darwin", "brew install yt-dlp"),
            ("win32", "winget install yt-dlp.yt-dlp"),
            ("linux", "pipx install yt-dlp"),
        ]
        for plat, expected_hint in cases:
            with self.subTest(platform=plat):
                with mock.patch.object(plugin, "find_ytdlp_binary", return_value=None), \
                     mock.patch.object(plugin.sys, "platform", plat):
                    resp = plugin.handle_request(
                        {"jsonrpc": "2.0", "id": 11, "method": "url.resolve", "params": {"url": "https://vimeo.com/123"}}
                    )
                self.assertIn("error", resp)
                self.assertEqual(resp["error"]["code"], -32001)
                self.assertIn(expected_hint, resp["error"]["message"])
                if plat == "linux":
                    self.assertIn("apt/pacman", resp["error"]["message"])

    def test_url_resolve_rejects_non_http_schemes(self) -> None:
        for bad_url in ("file:///etc/passwd", "ftp://example.com/video.mp4", "javascript:alert(1)", "not-a-url"):
            resp = plugin.handle_request(
                {"jsonrpc": "2.0", "id": 12, "method": "url.resolve", "params": {"url": bad_url}}
            )
            self.assertIn("error", resp, f"Expected error for {bad_url}")

    def test_unknown_method_and_cli_roundtrip(self) -> None:
        resp = plugin.handle_request({"jsonrpc": "2.0", "id": 99, "method": "unknown.method"})
        self.assertEqual(resp["error"]["code"], -32601)

        proc = subprocess.run(
            [sys.executable, str(SCRIPT_PATH)],
            input=json.dumps({"jsonrpc": "2.0", "id": 4, "method": "url.resolve", "params": {"url": "file:///tmp/a"}}),
            capture_output=True,
            text=True,
            check=True,
        )
        parsed = json.loads(proc.stdout)
        self.assertEqual(parsed["id"], 4)
        self.assertIn("error", parsed)


if __name__ == "__main__":
    unittest.main()
