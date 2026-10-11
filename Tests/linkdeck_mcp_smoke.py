"""Run against a built app: python3 Tests/linkdeck_mcp_smoke.py /path/to/App.app."""
import json
import os
import pathlib
import selectors
import shutil
import subprocess
import sys
import tempfile
import time


def check(app):
    manifest = json.loads((app / "Contents/Resources/linkdeck.json").read_text("utf-8"))
    assert manifest["schemaVersion"] == 1 and manifest["transport"] == "mcp_stdio"
    import plistlib
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    executable = app / "Contents/MacOS" / info["CFBundleExecutable"]
    with tempfile.TemporaryDirectory(prefix="toolkit-mcp-") as temporary:
        root = pathlib.Path(temporary)
        downloads = root / "configured-downloads"
        downloads.mkdir()
        existing = downloads / "ok.mp4"
        existing.write_bytes(b"existing video")
        unrelated = downloads / "unrelated.part"
        unrelated.write_bytes(b"keep this file")
        fixture = pathlib.Path(__file__).with_name("linkdeck_fake_tool.py")
        for name in ("yt-dlp", "ffmpeg", "ffprobe"):
            target = root / name
            shutil.copyfile(fixture, target)
            target.chmod(0o755)
        process = subprocess.Popen([str(executable), *manifest["arguments"],
            "-settings.ytdlp.path", str(root / "yt-dlp"),
            "-settings.ffmpeg.path", str(root / "ffmpeg"),
            "-settings.output.directory", str(downloads)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            env={**os.environ, "LLVM_PROFILE_FILE": str(root / "mcp-%p.profraw")})
        selector = selectors.DefaultSelector()
        selector.register(process.stdout, selectors.EVENT_READ)
        sequence = 0
        longest = 0

        def request(method, params=None, notification=False):
            nonlocal sequence, longest
            sequence += 1
            message = {"jsonrpc": "2.0", "method": method}
            if not notification:
                message["id"] = sequence
            if params is not None:
                message["params"] = params
            started = time.monotonic()
            process.stdin.write((json.dumps(message) + "\n").encode())
            process.stdin.flush()
            if notification:
                return
            assert selector.select(9), f"No response to {method} within 9 seconds"
            result = json.loads(process.stdout.readline())
            longest = max(longest, time.monotonic() - started)
            assert result["id"] == sequence and result["jsonrpc"] == "2.0", result
            return result

        def call(name, arguments):
            response = request("tools/call", {"name": name, "arguments": arguments})["result"]
            return response, json.loads(response["content"][0]["text"])

        def wait(job, phases):
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                _, status = call("get_download_status", {"job_id": job})
                if status["phase"] in phases:
                    return status
                time.sleep(0.05)
            raise AssertionError(status)

        try:
            assert "error" in request("tools/list")
            initialized = request("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                "clientInfo": {"name": "smoke", "version": "1"}})["result"]
            assert initialized["protocolVersion"] == "2025-06-18"
            request("notifications/initialized", notification=True)
            definitions = request("tools/list")["result"]
            assert [tool["name"] for tool in definitions["tools"]] == manifest["tools"]
            assert "nextCursor" not in definitions
            assert all(tool["description"] and tool["inputSchema"] and tool["annotations"] for tool in definitions["tools"])
            start_schema = definitions["tools"][0]["inputSchema"]
            assert start_schema["required"] == ["url"]
            assert "output_directory" not in start_schema["properties"]
            assert "error" in request("tools/list", {"cursor": "invalid"})
            assert request("ping")["result"] == {}
            assert call("start_download", {"url": "file:///etc/passwd"})[0]["isError"]
            assert call("start_download", {"url": "https://example.com/ok", "output_directory": str(root)})[0]["isError"]
            assert call("get_download_status", {"job_id": "missing"})[0]["isError"]
            for kind, expected in (("ok", "completed"), ("badprobe", "failed"), ("error", "failed")):
                response, job = call("start_download", {"url": f"https://example.com/{kind}"})
                assert not response["isError"]
                status = wait(job["job_id"], {"completed", "failed"})
                assert status["phase"] == expected, status
                if expected == "completed":
                    result_path = pathlib.Path(status["output_path"])
                    assert result_path.parent == downloads and result_path.read_bytes() == b"ok"
                    assert result_path.name == "ok (1).mp4"
                    assert status["error"] is None
                    assert not list(downloads.glob(".linkdeck-*")), "Successful job left a temporary folder"
                    assert existing.read_bytes() == b"existing video"
                    assert unrelated.read_bytes() == b"keep this file"
                else:
                    assert not list(downloads.glob(".linkdeck-*")), "Failed job left temporary files"
                    assert not (downloads / f"{kind}.mp4").exists()
            retained = set()
            _, unattended = call("start_download", {"url": "https://example.com/nopoll"})
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                if (downloads / "nopoll.mp4").exists() and set(downloads.glob(".linkdeck-*")) == retained:
                    break
                time.sleep(0.05)
            else:
                raise AssertionError("Cleanup must run without status polling")
            _, unattended_status = call("get_download_status", {"job_id": unattended["job_id"]})
            assert unattended_status["phase"] == "completed"
            _, job = call("start_download", {"url": "https://example.com/slow"})
            wait(job["job_id"], {"preparing", "downloading"})
            deadline = time.monotonic() + 8
            while not list(downloads.glob(".linkdeck-*/plugin-work/intermediate.bin")):
                assert time.monotonic() < deadline, "Fixture did not start"
                time.sleep(0.05)
            assert call("start_download", {"url": "https://example.com/ok"})[0]["isError"]
            call("cancel_download", {"job_id": job["job_id"]})
            wait(job["job_id"], {"canceled"})
            assert not list(downloads.glob(".linkdeck-*")), "Canceled job left temporary files"
            assert existing.read_bytes() == b"existing video"
            assert unrelated.read_bytes() == b"keep this file"
            process.stdin.write(b"{not json}\n")
            process.stdin.flush()
            assert selector.select(9)
            assert json.loads(process.stdout.readline())["error"]["code"] == -32700
            call("start_download", {"url": "https://example.com/slow"})
            deadline = time.monotonic() + 8
            while not list(downloads.glob(".linkdeck-*/plugin-work/intermediate.bin")):
                assert time.monotonic() < deadline, "Disconnect fixture did not start"
                time.sleep(0.05)
            process.stdin.close()
            assert process.wait(timeout=5) == 0
            assert not list(downloads.glob(".linkdeck-*")), "Disconnect left temporary files"
            print(f"PASS: success/failure/cancel/disconnect cleanup, configured folder, existing-file preservation, MCP; slowest request {longest:.3f}s")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            selector.close()


if __name__ == "__main__":
    check(pathlib.Path(sys.argv[1]).resolve())
