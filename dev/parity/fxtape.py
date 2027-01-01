#!/usr/bin/env python3
"""Encode, decode and slice FX record tapes (FXTP\\x01).

The layout is the one `src/core/workspace/record_tape.zig` writes and
`src/core/cli/cli_replay.zig` reads:

  header: 5 bytes magic "FXTP\\x01"
          u16 LE cols, u16 LE rows
          i64 LE epoch_ms
          u8 version_len, version_len bytes of version text
  frame:  i32 LE delta_ms
          u8 kind (1 stdout, 2 stdin, 3 resize, 4 sigint, 5 marker)
          u32 LE payload_len
          payload_len bytes

A resize payload is u16 LE cols followed by u16 LE rows. `fx replay` draws the
stdout payloads on a virtual terminal, applies resize payloads, and ignores
stdin, sigint, marker and unknown kinds.

This tool lets another program (such as XFX's output) be written as a tape and
replayed through the same terminal engine FX uses: `fx replay <tape> --cells`.

Commands:
  info TAPE                 header and frame summary
  decode TAPE               one JSON object per frame
  slice TAPE N -o OUT       header plus the first N frames
  encode OUT --cols C --rows R [--version V] [--frames JSONL]
                            frames from JSON lines: delta_ms, kind, payload_utf8
                            or payload_hex (kind default 1, delta_ms default 0)
  stdout TAPE               concatenate every stdout payload to stdout
"""
from __future__ import annotations

import argparse
import json
import struct
import sys
from typing import Any, Iterator

MAGIC = b"FXTP\x01"
KINDS = {1: "stdout", 2: "stdin", 3: "resize", 4: "sigint", 5: "marker"}


def read_header(data: bytes) -> tuple[dict[str, Any], int]:
    if len(data) < 18 or data[:5] != MAGIC:
        raise ValueError("not an FX tape (bad magic or truncated header)")
    cols, rows, epoch_ms, version_len = struct.unpack_from("<HHqB", data, 5)
    end = 18 + version_len
    if end > len(data):
        raise ValueError("truncated tape version")
    return {
        "cols": cols,
        "rows": rows,
        "epoch_ms": epoch_ms,
        "version": data[18:end].decode("utf-8", "replace"),
    }, end


def iter_frames(data: bytes, start: int = 0, ignore_truncated: bool = False) -> Iterator[dict[str, Any]]:
    pos = start
    while pos < len(data):
        if pos + 9 > len(data):
            if ignore_truncated:
                return
            raise ValueError(f"truncated frame header at {pos}")
        delta_ms, kind, length = struct.unpack_from("<iBI", data, pos)
        payload_start = pos + 9
        payload_end = payload_start + length
        if payload_end > len(data):
            if ignore_truncated:
                return
            raise ValueError(f"truncated frame payload at {pos}")
        yield {"delta_ms": delta_ms, "kind": kind, "payload": data[payload_start:payload_end]}
        pos = payload_end


def build_header(cols: int, rows: int, epoch_ms: int, version: str) -> bytes:
    raw = version.encode("utf-8")
    if len(raw) > 255:
        raise ValueError("version text is longer than 255 bytes")
    return MAGIC + struct.pack("<HHqB", cols, rows, epoch_ms, len(raw)) + raw


def build_frame(delta_ms: int, kind: int, payload: bytes) -> bytes:
    return struct.pack("<iBI", delta_ms, kind, len(payload)) + payload


def cmd_info(args: argparse.Namespace) -> None:
    data = open(args.tape, "rb").read()
    header, start = read_header(data)
    frames = list(iter_frames(data, start, ignore_truncated=args.ignore_truncated))
    counts = {}
    elapsed = 0
    for frame in frames:
        name = KINDS.get(frame["kind"], f"kind{frame['kind']}")
        counts[name] = counts.get(name, 0) + 1
        elapsed += frame["delta_ms"]
    out = {
        "cols": header["cols"],
        "rows": header["rows"],
        "epoch_ms": header["epoch_ms"],
        "version": header["version"],
        "bytes": len(data),
        "frames": len(frames),
        "counts": counts,
        "elapsed_ms": elapsed,
    }
    print(json.dumps(out, indent=2))


def cmd_decode(args: argparse.Namespace) -> None:
    data = open(args.tape, "rb").read()
    header, start = read_header(data)
    print(json.dumps({"header": header}))
    for index, frame in enumerate(iter_frames(data, start, ignore_truncated=args.ignore_truncated), 1):
        payload = frame["payload"]
        record = {
            "index": index,
            "delta_ms": frame["delta_ms"],
            "kind": frame["kind"],
            "kind_name": KINDS.get(frame["kind"], "unknown"),
            "len": len(payload),
        }
        if frame["kind"] == 3 and len(payload) >= 4:
            record["cols"], record["rows"] = struct.unpack_from("<HH", payload, 0)
        elif frame["kind"] in (1, 5):
            record["payload_utf8"] = payload.decode("utf-8", "backslashreplace")
        else:
            record["payload_hex"] = payload.hex()
        print(json.dumps(record))


def cmd_slice(args: argparse.Namespace) -> None:
    data = open(args.tape, "rb").read()
    header, start = read_header(data)
    out = bytearray(data[:start])
    for index, frame in enumerate(iter_frames(data, start, ignore_truncated=True)):
        if index >= args.frames:
            break
        out += build_frame(frame["delta_ms"], frame["kind"], frame["payload"])
    with open(args.output, "wb") as handle:
        handle.write(out)


def cmd_encode(args: argparse.Namespace) -> None:
    frames = []
    if args.frames:
        with open(args.frames, "r", encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                record = json.loads(line)
                if "payload_utf8" in record:
                    payload = record["payload_utf8"].encode("utf-8")
                elif "payload_hex" in record:
                    payload = bytes.fromhex(record["payload_hex"])
                else:
                    payload = b""
                frames.append(
                    build_frame(int(record.get("delta_ms", 0)), int(record.get("kind", 1)), payload)
                )
    out = build_header(args.cols, args.rows, args.epoch_ms, args.version)
    for frame in frames:
        out += frame
    with open(args.output, "wb") as handle:
        handle.write(out)


def cmd_stdout(args: argparse.Namespace) -> None:
    data = open(args.tape, "rb").read()
    header, start = read_header(data)
    for frame in iter_frames(data, start, ignore_truncated=True):
        if frame["kind"] == 1:
            sys.stdout.buffer.write(frame["payload"])


def main() -> None:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Examples:\n"
            "  fxtape.py info tape.fxtape\n"
            "  fxtape.py decode tape.fxtape\n"
            "  fxtape.py slice tape.fxtape 12 -o cut.fxtape\n"
            "  fxtape.py encode out.fxtape --cols 80 --rows 24 --frames frames.jsonl\n"
            "  fxtape.py stdout tape.fxtape\n"
        ),
    )
    sub = parser.add_subparsers(dest="command", required=True)
    info = sub.add_parser("info")
    info.add_argument("tape")
    info.add_argument("--ignore-truncated", action="store_true")
    info.set_defaults(func=cmd_info)
    decode = sub.add_parser("decode")
    decode.add_argument("tape")
    decode.add_argument("--ignore-truncated", action="store_true")
    decode.set_defaults(func=cmd_decode)
    sl = sub.add_parser("slice")
    sl.add_argument("tape")
    sl.add_argument("frames", type=int)
    sl.add_argument("-o", "--output", required=True)
    sl.set_defaults(func=cmd_slice)
    enc = sub.add_parser("encode")
    enc.add_argument("output")
    enc.add_argument("--cols", type=int, required=True)
    enc.add_argument("--rows", type=int, required=True)
    enc.add_argument("--epoch-ms", type=int, default=0)
    enc.add_argument("--version", default="0.0.21")
    enc.add_argument("--frames", default="")
    enc.set_defaults(func=cmd_encode)
    so = sub.add_parser("stdout")
    so.add_argument("tape")
    so.set_defaults(func=cmd_stdout)
    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
