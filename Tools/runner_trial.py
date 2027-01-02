#!/usr/bin/env python3
import argparse
import base64
import hashlib
import hmac
import json
import os
import socket
import sys
import time
from pathlib import Path

PNG_MAGIC = b"\x89PNG\r\n\x1a\n"


def decode_key(hex_str: str) -> bytes:
    cleaned = hex_str.strip()
    raw = bytes.fromhex(cleaned)
    if len(raw) != 32:
        raise ValueError("shared key must be 32 bytes (64 hex characters)")
    return raw


def sign_command(key: bytes, nonce: str, seq: int, body: str) -> str:
    msg = f"{nonce}\n{seq}\n{body}".encode("utf-8")
    return hmac.new(key, msg, hashlib.sha256).hexdigest()


def build_envelope(key: bytes, nonce: str, seq: int, command: dict) -> bytes:
    body = json.dumps(command, separators=(",", ":"), sort_keys=True)
    sig = sign_command(key, nonce, seq, body)
    envelope = {"seq": seq, "body": body, "sig": sig}
    return (json.dumps(envelope, separators=(",", ":")) + "\n").encode("utf-8")


def read_json_line(rfile) -> dict:
    raw = rfile.readline(8 * 1024 * 1024)
    if not raw:
        raise EOFError("connection closed before response")
    return json.loads(raw.decode("utf-8"))


def run_trial_session(
    conn: socket.socket,
    key: bytes,
    target_bundle: str,
    tap_label: str | None,
    tap_x: float | None,
    tap_y: float | None,
    screenshot_out: Path | None,
) -> dict:
    rfile = conn.makefile("rb")
    hello_started = time.monotonic()
    hello = read_json_line(rfile)
    hello_ms = int((time.monotonic() - hello_started) * 1000)

    nonce = hello.get("nonce", "")
    if not isinstance(nonce, str) or len(nonce) != 64:
        raise ValueError("invalid runner hello nonce")

    seq = 0
    steps = []

    def invoke(name: str, command: dict) -> dict:
        nonlocal seq
        seq += 1
        wire = build_envelope(key, nonce, seq, command)
        t0 = time.monotonic()
        conn.sendall(wire)
        reply = read_json_line(rfile)
        elapsed_ms = int((time.monotonic() - t0) * 1000)
        entry = {
            "step": name,
            "ok": bool(reply.get("ok")),
            "elapsed_ms": elapsed_ms,
        }
        if reply.get("error"):
            entry["error"] = reply["error"]
        steps.append(entry)
        return reply

    status_reply = invoke("status", {"cmd": "status"})
    open_reply = invoke("open", {"cmd": "open", "bundle_id": target_bundle})
    read_reply = invoke("read", {"cmd": "read", "bundle_id": target_bundle})

    tap_cmd: dict = {"cmd": "tap"}
    if tap_label:
        tap_cmd["label"] = tap_label
    elif tap_x is not None and tap_y is not None:
        tap_cmd["x"] = tap_x
        tap_cmd["y"] = tap_y
    else:
        tap_cmd["x"] = 0.5
        tap_cmd["y"] = 0.5
    tap_reply = invoke("tap", tap_cmd)

    shot_reply = invoke("screenshot", {"cmd": "screenshot"})
    png_bytes = 0
    png_valid = False
    if shot_reply.get("ok") and shot_reply.get("png_base64"):
        raw_png = base64.b64decode(shot_reply["png_base64"])
        png_bytes = len(raw_png)
        png_valid = raw_png.startswith(PNG_MAGIC)
        if screenshot_out is not None and png_valid:
            screenshot_out.parent.mkdir(parents=True, exist_ok=True)
            screenshot_out.write_bytes(raw_png)
    steps[-1]["png_bytes"] = png_bytes
    steps[-1]["ok"] = bool(steps[-1]["ok"] and png_valid)

    return {
        "ok": all(step["ok"] for step in steps),
        "hello_ms": hello_ms,
        "ios_version": hello.get("ios_version", ""),
        "device_model": hello.get("device_model", ""),
        "calculator_check": hello.get("calculator_check"),
        "previous_runs": hello.get("previous_runs", []),
        "status": status_reply.get("status"),
        "element_count": len(read_reply.get("elements") or []),
        "open_ok": bool(open_reply.get("ok")),
        "tap_ok": bool(tap_reply.get("ok")),
        "steps": steps,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Mac-side server for the Mobile Desk UI test runner trial.")
    parser.add_argument("--listen-host", default="0.0.0.0")
    parser.add_argument("--listen-port", type=int, default=49210)
    parser.add_argument("--key-env", default="RUNNER_SHARED_KEY_HEX")
    parser.add_argument("--target-bundle", default="com.apple.calculator")
    parser.add_argument("--tap-label", default=None)
    parser.add_argument("--tap-x", type=float, default=None)
    parser.add_argument("--tap-y", type=float, default=None)
    parser.add_argument("--screenshot-out", type=Path, default=None)
    parser.add_argument("--timeout", type=float, default=120.0)
    parser.add_argument("--sign-vector", nargs=4, metavar=("KEY_HEX", "NONCE", "SEQ", "BODY"))
    args = parser.parse_args()

    if args.sign_vector:
        key_hex, nonce, seq_str, body = args.sign_vector
        key = decode_key(key_hex)
        print(sign_command(key, nonce, int(seq_str), body))
        return 0

    key_hex = os.environ.get(args.key_env, "").strip()
    if not key_hex:
        print(json.dumps({"ok": False, "error": f"missing environment variable {args.key_env}"}), file=sys.stderr)
        return 2
    try:
        key = decode_key(key_hex)
    except ValueError as err:
        print(json.dumps({"ok": False, "error": str(err)}), file=sys.stderr)
        return 2

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as srv:
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind((args.listen_host, args.listen_port))
        srv.listen(1)
        srv.settimeout(args.timeout)
        print(json.dumps({"listening": f"{args.listen_host}:{srv.getsockname()[1]}"}), file=sys.stderr, flush=True)
        try:
            conn, _ = srv.accept()
        except TimeoutError:
            print(json.dumps({"ok": False, "error": "accept_timeout"}))
            return 1
        with conn:
            conn.settimeout(30.0)
            try:
                report = run_trial_session(
                    conn=conn,
                    key=key,
                    target_bundle=args.target_bundle,
                    tap_label=args.tap_label,
                    tap_x=args.tap_x,
                    tap_y=args.tap_y,
                    screenshot_out=args.screenshot_out,
                )
            except Exception as err:
                print(json.dumps({"ok": False, "error": str(err)}))
                return 1
    print(json.dumps(report, indent=2))
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
