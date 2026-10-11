#!/usr/bin/env python3
"""Local deterministic process fixture; makes no network requests."""
import pathlib
import sys
import time

if pathlib.Path(sys.argv[0]).name == "ffprobe":
    media = pathlib.Path(sys.argv[-1])
    if media.read_bytes() == b"badprobe":
        sys.exit(1)
    print(f"duration=1.0\nsize={media.stat().st_size}\ncodec_type=video\ncodec_type=audio")
else:
    kind = sys.argv[-1].rsplit("/", 1)[-1]
    template = sys.argv[sys.argv.index("-o") + 1]
    output = pathlib.Path(template.replace("%(title)s", kind).replace("%(ext)s", "mp4"))
    print(f"__YTDLP_TARGET__:{output}", flush=True)
    scratch = output.parent / "plugin-work"
    scratch.mkdir()
    (scratch / "intermediate.bin").write_bytes(b"temporary processing data")
    if kind in ("slow", "error"):
        output.with_suffix(".mp4.part").write_bytes(b"partial download")
    if kind == "slow":
        time.sleep(30)
    if kind == "error":
        print("ERROR: network download failed", file=sys.stderr, flush=True)
        sys.exit(1)
    output.write_bytes(kind.encode())
    print(f"__YTDLP_FINAL__:{output}", flush=True)
