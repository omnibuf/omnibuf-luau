#!/usr/bin/env python3
"""Length-prefixed stdin/stdout frame bridge to a persistent Luau VM running conformance/adapter.luau."""

import os
import pty
import shutil
import struct
import subprocess
import sys
import termios

MAX_FRAME_BYTES = 16 * 1024 * 1024


class PtyLineReader:
    def __init__(self, fd: int) -> None:
        self._fd = fd
        self._buf = bytearray()

    def readline(self) -> str:
        while True:
            nl = self._buf.find(b"\n")
            if nl >= 0:
                line = bytes(self._buf[:nl])
                del self._buf[: nl + 1]
                return line.decode("utf-8", errors="replace").rstrip("\r")
            try:
                chunk = os.read(self._fd, 65536)
            except OSError:
                chunk = b""
            if not chunk:
                if self._buf:
                    line = bytes(self._buf)
                    self._buf.clear()
                    return line.decode("utf-8", errors="replace").rstrip("\r")
                return ""
            self._buf.extend(chunk)

    def close(self) -> None:
        try:
            os.close(self._fd)
        except OSError:
            pass


def read_exact(stream, n: int) -> bytes:
    out = bytearray()
    while len(out) < n:
        chunk = stream.read(n - len(out))
        if not chunk:
            return bytes(out)
        out.extend(chunk)
    return bytes(out)


def main() -> int:
    luau_bin = shutil.which("luau")
    if not luau_bin:
        sys.stderr.write("luau binary not found in PATH\n")
        return 1

    script_dir = os.path.dirname(os.path.abspath(__file__))
    adapter_luau = os.path.join(script_dir, "adapter.luau")

    master_fd, slave_fd = pty.openpty()
    attrs = termios.tcgetattr(slave_fd)
    attrs[1] &= ~termios.OPOST
    attrs[3] &= ~termios.ECHO
    termios.tcsetattr(slave_fd, termios.TCSANOW, attrs)

    proc = subprocess.Popen(
        [luau_bin, "-i", adapter_luau],
        stdin=subprocess.PIPE,
        stdout=slave_fd,
        stderr=subprocess.PIPE,
    )
    os.close(slave_fd)
    reader = PtyLineReader(master_fd)

    try:
        ready = reader.readline()
        if ready != "READY":
            err = proc.stderr.read().decode("utf-8", errors="replace") if proc.stderr else ""
            sys.stderr.write(f"Luau adapter failed to initialize (got {ready!r}): {err}\n")
            return 1

        stdin_bin = sys.stdin.buffer
        stdout_bin = sys.stdout.buffer

        while True:
            hdr = read_exact(stdin_bin, 4)
            if not hdr:
                break
            if len(hdr) < 4:
                sys.stderr.write("truncated frame length header\n")
                return 1
            size = struct.unpack("<I", hdr)[0]
            if size > MAX_FRAME_BYTES:
                sys.stderr.write(f"frame size {size} exceeds limit\n")
                return 1
            payload = read_exact(stdin_bin, size) if size > 0 else b""
            if len(payload) != size:
                sys.stderr.write("truncated frame payload\n")
                return 1

            hex_req = payload.hex()
            assert proc.stdin is not None
            proc.stdin.write(f'handleFrameHex("{hex_req}")\n'.encode("ascii"))
            proc.stdin.flush()

            resp_hex = None
            while True:
                line = reader.readline()
                if not line:
                    err = proc.stderr.read().decode("utf-8", errors="replace") if proc.stderr else ""
                    sys.stderr.write(f"Luau adapter terminated unexpectedly: {err}\n")
                    return 1
                if line.startswith("RESP:"):
                    resp_hex = line[5:]
                    break

            resp_bytes = bytes.fromhex(resp_hex)
            stdout_bin.write(struct.pack("<I", len(resp_bytes)))
            if resp_bytes:
                stdout_bin.write(resp_bytes)
            stdout_bin.flush()
    finally:
        if proc.stdin:
            try:
                proc.stdin.close()
            except OSError:
                pass
        reader.close()
        proc.wait()

    return proc.returncode


if __name__ == "__main__":
    raise SystemExit(main())
