#!/usr/bin/env python3
"""Send local video files from Mac to KhuaMobile over Apple usbmuxd USB tunnel."""
import argparse
import os
import plistlib
import socket
import struct
import sys
from pathlib import Path

USBMUXD_SOCKET = "/var/run/usbmuxd"
USBMUX_PROTO_PLIST = 1
USBMUX_MSG_PLIST = 8
DEFAULT_PORT = 23456
REQ_MAGIC = b"KHUAUSB1"
RESP_MAGIC = b"KRES"
CHUNK_SIZE = 65536


def _usbmux_rpc(sock: socket.socket, payload: dict, tag: int = 1) -> dict:
    body = plistlib.dumps(payload, fmt=plistlib.FMT_XML)
    hdr = struct.pack("<IIII", 16 + len(body), USBMUX_PROTO_PLIST, USBMUX_MSG_PLIST, tag)
    sock.sendall(hdr + body)

    resp_hdr = _recv_exact(sock, 16)
    length, _, _, _ = struct.unpack("<IIII", resp_hdr)
    resp_body = _recv_exact(sock, length - 16)
    return plistlib.loads(resp_body)


def _recv_exact(sock: socket.socket, count: int) -> bytes:
    chunks = []
    remaining = count
    while remaining > 0:
        data = sock.recv(remaining)
        if not data:
            raise ConnectionError("Unexpected EOF from socket")
        chunks.append(data)
        remaining -= len(data)
    return b"".join(chunks)


def list_usb_devices() -> list[dict]:
    if not os.path.exists(USBMUXD_SOCKET):
        raise RuntimeError(f"usbmuxd socket not found at {USBMUXD_SOCKET}")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5.0)
        s.connect(USBMUXD_SOCKET)
        resp = _usbmux_rpc(
            s,
            {
                "MessageType": "ListDevices",
                "ClientVersionString": "khua-usb-send",
                "ProgName": "khua_usb_send",
                "kLibUSBMuxVersion": 3,
            },
        )
    devices = resp.get("DeviceList", [])
    usb_only = []
    for entry in devices:
        props = entry.get("Properties", {})
        if props.get("ConnectionType") == "USB":
            usb_only.append(
                {
                    "device_id": entry.get("DeviceID"),
                    "serial": props.get("SerialNumber", ""),
                    "product_id": props.get("ProductID"),
                }
            )
    return usb_only


def open_usb_tunnel(device_id: int, port: int) -> socket.socket:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(15.0)
    sock.connect(USBMUXD_SOCKET)
    resp = _usbmux_rpc(
        sock,
        {
            "MessageType": "Connect",
            "DeviceID": int(device_id),
            "PortNumber": socket.htons(port),
            "ClientVersionString": "khua-usb-send",
            "ProgName": "khua_usb_send",
            "kLibUSBMuxVersion": 3,
        },
        tag=2,
    )
    num = resp.get("Number", -1)
    if num != 0:
        sock.close()
        if num == 3:
            raise ConnectionRefusedError(
                f"iPhone port {port} refused connection. Open Settings -> Mac USB Import in Khua first."
            )
        raise RuntimeError(f"usbmuxd Connect failed with code {num}: {resp}")
    sock.settimeout(None)
    return sock


def open_simulator_socket(port: int) -> socket.socket:
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.connect(("127.0.0.1", port))
    return sock


def send_file(sock: socket.socket, file_path: Path) -> str:
    size = file_path.stat().st_size
    if size <= 0:
        raise ValueError(f"Empty file is not supported: {file_path}")
    name_bytes = file_path.name.encode("utf-8")
    header = REQ_MAGIC + struct.pack(">IQ", len(name_bytes), size) + name_bytes
    sock.sendall(header)

    sent = 0
    with file_path.open("rb") as f:
        while True:
            chunk = f.read(CHUNK_SIZE)
            if not chunk:
                break
            sock.sendall(chunk)
            sent += len(chunk)
            pct = (sent * 100.0) / size
            sys.stdout.write(f"\rSending {file_path.name}: {pct:5.1f}% ({sent // (1024 * 1024)} MiB)")
            sys.stdout.flush()
    sys.stdout.write("\n")

    resp_hdr = _recv_exact(sock, 9)
    magic, status, msg_len = struct.unpack(">4sBI", resp_hdr)
    if magic != RESP_MAGIC:
        raise RuntimeError(f"Invalid response magic: {magic!r}")
    msg = _recv_exact(sock, msg_len).decode("utf-8", errors="replace") if msg_len > 0 else ""
    if status != 0:
        raise RuntimeError(f"iPhone rejected {file_path.name} (status {status}): {msg}")
    return msg


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("files", nargs="*", help="Video files to transfer to KhuaMobile")
    parser.add_argument("--list", action="store_true", help="List USB-connected iOS devices and exit")
    parser.add_argument("--device-id", type=int, help="Explicit usbmuxd DeviceID")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"Target port (default {DEFAULT_PORT})")
    parser.add_argument("--simulator", action="store_true", help="Connect to iOS Simulator on 127.0.0.1")
    args = parser.parse_args()

    if args.list:
        devices = list_usb_devices()
        if not devices:
            print("No USB iOS devices found.")
            return 0
        for d in devices:
            print(f"DeviceID={d['device_id']} Serial={d['serial']} ProductID={d['product_id']}")
        return 0

    if not args.files:
        parser.error("Provide at least one video file, or pass --list")

    paths = [Path(p).expanduser().resolve() for p in args.files]
    for p in paths:
        if not p.is_file():
            print(f"File not found: {p}", file=sys.stderr)
            return 1

    device_id = args.device_id
    if not args.simulator and device_id is None:
        devices = list_usb_devices()
        if not devices:
            print("No USB-connected iPhone/iPad detected via usbmuxd.", file=sys.stderr)
            return 2
        device_id = int(devices[0]["device_id"])
        print(f"Using USB device ID {device_id} ({devices[0]['serial']})")

    for p in paths:
        if args.simulator:
            sock = open_simulator_socket(args.port)
        else:
            assert device_id is not None
            sock = open_usb_tunnel(device_id, args.port)
        with sock:
            saved_name = send_file(sock, p)
            print(f"Imported into Khua vault: {saved_name}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
