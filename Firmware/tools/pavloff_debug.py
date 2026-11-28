#!/usr/bin/env python3
"""Pavloff sensor debug tool.

Talks to the firmware's WiFi debug mode (TCP port 3333, see
src/esp1/wifi_debug.inc) or to the USB serial console.

  provision   save WiFi credentials over USB and enable debug mode
              (prompts for the password; it is never echoed or logged)
  status      print device status
  cmd         send one command, e.g.  cmd "set repAccel 0.2"
  record      stream samples to a CSV file, printing events/live summary
  analyze     summarize a recorded CSV (reps, missed-motion candidates)
  set-ota-key (USB) enable WiFi firmware updates with a random key
  ota         upload firmware over WiFi (uses the key from set-ota-key)

Host defaults to pavloff.local; use --host <ip> if mDNS is unavailable.
Use --serial [--port <dev>] on status/cmd/record to go over USB instead of WiFi.
"""
import argparse
import base64
import os
import secrets
import urllib.error
import urllib.request
import csv
import getpass
import glob
import math
import socket
import sys
import time

PORT = 3333


def find_serial_port():
    ports = sorted(glob.glob("/dev/cu.usbmodem*") + glob.glob("/dev/ttyACM*"))
    if not ports:
        sys.exit("No USB serial port found (is the sensor awake? press reset).")
    return ports[0]


class Link:
    """Line-oriented link over TCP or serial."""

    def __init__(self, host=None, serial_port=None, timeout=5.0):
        self.buf = b""
        if serial_port:
            import serial  # pyserial

            if serial_port == "auto":
                serial_port = find_serial_port()
            self.ser = serial.Serial(serial_port, 115200, timeout=0.2)
            self.sock = None
        else:
            self.ser = None
            self.sock = socket.create_connection((host, PORT), timeout=timeout)
            self.sock.settimeout(0.2)

    def send(self, line):
        data = (line.strip() + "\n").encode()
        if self.ser:
            self.ser.write(data)
        else:
            self.sock.sendall(data)

    def _read_chunk(self):
        try:
            if self.ser:
                return self.ser.read(4096)
            chunk = self.sock.recv(65536)
            if chunk == b"":
                raise ConnectionError("device closed the connection")
            return chunk
        except socket.timeout:
            return b""

    def lines(self):
        while True:
            chunk = self._read_chunk()
            if chunk:
                self.buf += chunk
            while b"\n" in self.buf:
                line, self.buf = self.buf.split(b"\n", 1)
                yield line.decode(errors="replace").rstrip("\r")
            if not chunk:
                yield None  # idle tick

    def close(self):
        if self.ser:
            self.ser.close()
        else:
            self.sock.close()


def collect_replies(link, seconds):
    end = time.time() + seconds
    for line in link.lines():
        if time.time() > end:
            break
        if line is None:
            continue
        if line.startswith(("#", "C,", "E,")):
            print(line)


def open_link(args):
    if args.serial:
        return Link(serial_port=args.port)
    return Link(host=args.host)


def cmd_provision(args):
    port = args.port if args.port != "auto" else find_serial_port()
    ssid = args.ssid or input("WiFi SSID: ").strip()
    password = getpass.getpass(f"Password for '{ssid}' (blank for open network): ")
    link = Link(serial_port=port)
    time.sleep(0.5)
    link.send(f"wifi {ssid}|{password}")
    collect_replies(link, 1.5)
    link.send("debug on")
    collect_replies(link, 1.5)
    link.close()
    print("Device is rebooting into WiFi debug mode. In ~20s try:")
    print(f"  python3 {sys.argv[0]} status")


OTA_KEY_FILE = os.path.expanduser("~/.config/pavloff/ota_key")


def cmd_set_ota_key(args):
    """Generate a random WiFi-update key, store it on the device (USB only) and locally."""
    port = args.port if args.port != "auto" else find_serial_port()
    key = secrets.token_urlsafe(24)
    link = Link(serial_port=port)
    time.sleep(0.5)
    link.send(f"otakey {key}")
    ok = False
    end = time.time() + 2
    for line in link.lines():
        if time.time() > end:
            break
        if line and "update key saved" in line:
            ok = True
            break
    link.close()
    if not ok:
        sys.exit("Device did not confirm the key (is this firmware new enough?)")
    os.makedirs(os.path.dirname(OTA_KEY_FILE), mode=0o700, exist_ok=True)
    fd = os.open(OTA_KEY_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(key)
    print(f"WiFi update key set on device and saved to {OTA_KEY_FILE}")


def cmd_ota(args):
    """Upload firmware over WiFi using the key from set-ota-key."""
    try:
        key = open(OTA_KEY_FILE).read().strip()
    except FileNotFoundError:
        sys.exit(f"No key at {OTA_KEY_FILE}; run 'set-ota-key' over USB first.")
    data = open(args.bin, "rb").read()
    boundary = "----pavloff" + secrets.token_hex(8)
    body = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"firmware\"; "
            f"filename=\"firmware.bin\"\r\nContent-Type: application/octet-stream\r\n\r\n").encode()
    body += data + f"\r\n--{boundary}--\r\n".encode()
    req = urllib.request.Request(f"http://{args.host}/update", data=body, method="POST")
    req.add_header("Content-Type", f"multipart/form-data; boundary={boundary}")
    req.add_header("Authorization", "Basic " + base64.b64encode(f"pavloff:{key}".encode()).decode())
    print(f"Uploading {len(data)} bytes to {args.host} ...")
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            print(r.read().decode().strip())
    except urllib.error.HTTPError as e:
        sys.exit(f"Update failed: HTTP {e.code} {e.read().decode().strip()}")


def cmd_status(args):
    link = open_link(args)
    link.send("status")
    collect_replies(link, 1.5)
    link.close()


def cmd_cmd(args):
    link = open_link(args)
    link.send(" ".join(args.command))
    collect_replies(link, args.wait)
    link.close()


def cmd_record(args):
    link = open_link(args)
    if args.serial:
        link.send("stream on")
    for c in args.set or []:
        link.send(c)
    out = open(args.out, "w", newline="")
    writer = csv.writer(out)
    header = None
    events = open(args.out.rsplit(".", 1)[0] + "_events.txt", "w")
    start = time.time()
    last_print = 0
    n = 0
    peak_lin = 0.0
    reps = None
    state = None
    print(f"Recording to {args.out} (Ctrl-C to stop)")
    try:
        for line in link.lines():
            now = time.time()
            if args.seconds and now - start > args.seconds:
                break
            if line is None:
                continue
            if line.startswith("H,"):
                cols = line.split(",")[1:]
                if header is None:
                    header = cols
                    writer.writerow(header)
            elif line.startswith("D,"):
                if header is None:
                    continue
                vals = line.split(",")[1:]
                if len(vals) != len(header):
                    continue
                writer.writerow(vals)
                n += 1
                row = dict(zip(header, vals))
                peak_lin = max(peak_lin, float(row["linMag"]))
                reps, state = row["repCount"], row["repState"]
            elif line.startswith(("E,", "C,", "#")):
                events.write(line + "\n")
                events.flush()
                if not line.startswith("E,") or ",STATE," not in line or args.verbose:
                    print(line)
            if now - last_print >= 1.0:
                last_print = now
                rate = n / max(now - start, 1e-6)
                print(f"  [{now - start:6.1f}s] samples={n} ({rate:.0f}/s) reps={reps} "
                      f"state={state} peak linMag(1s)={peak_lin:.3f}g", file=sys.stderr)
                peak_lin = 0.0
                out.flush()
    except KeyboardInterrupt:
        pass
    finally:
        if args.serial:
            try:
                link.send("stream off")
            except Exception:
                pass
        link.close()
        out.close()
        events.close()
    print(f"Saved {n} samples to {args.out}")


def cmd_analyze(args):
    rows = list(csv.DictReader(open(args.csv)))
    if not rows:
        sys.exit("no samples")
    f = lambda r, k: float(r[k])
    t0 = f(rows[0], "t_ms")
    dur = (f(rows[-1], "t_ms") - t0) / 1000
    dts = [f(r, "dt_ms") for r in rows]
    print(f"{len(rows)} samples over {dur:.1f}s  (mean dt {sum(dts)/len(dts):.1f} ms, max {max(dts):.0f} ms)")
    reps_end = int(rows[-1]["repCount"])
    print(f"rep counter: {rows[0]['repCount']} -> {reps_end}")
    stat = sum(r["stationary"] == "1" for r in rows) / len(rows)
    mov = sum(r["moving"] == "1" for r in rows) / len(rows)
    print(f"stationary {stat*100:.0f}% of samples, isMoving {mov*100:.0f}%")

    # Find motion bursts from raw gyro / accel deviation (independent of detector)
    active = [f(r, "rawMagDev") > 0.05 or f(r, "gyroMag") > 0.3 for r in rows]
    bursts = []
    i = 0
    while i < len(rows):
        if active[i]:
            j = i
            last = i
            while j < len(rows) and (active[j] or f(rows[j], "t_ms") - f(rows[last], "t_ms") < 400):
                if active[j]:
                    last = j
                j += 1
            bursts.append((i, last))
            i = j
        else:
            i += 1
    print(f"\n{len(bursts)} motion bursts (raw activity, gaps <400ms merged):")
    print("   start    len   peakLin  peakVel  peakGyro  %still  %moving  reps+")
    for a, b in bursts:
        seg = rows[a:b + 1]
        ln = (f(seg[-1], "t_ms") - f(seg[0], "t_ms")) / 1000
        if ln < 0.3:
            continue
        pl = max(f(r, "linMag") for r in seg)
        pv = max(math.sqrt(f(r, "velX")**2 + f(r, "velY")**2 + f(r, "velZ")**2) for r in seg)
        pg = max(f(r, "gyroMag") for r in seg)
        st = sum(r["stationary"] == "1" for r in seg) / len(seg) * 100
        mv = sum(r["moving"] == "1" for r in seg) / len(seg) * 100
        dr = int(seg[-1]["repCount"]) - int(rows[max(a - 1, 0)]["repCount"])
        print(f"  {(f(seg[0],'t_ms')-t0)/1000:6.1f}s {ln:5.1f}s  {pl:7.3f}g {pv:6.3f}m/s {pg:7.2f}r/s"
              f"  {st:5.0f}%  {mv:6.0f}%   {dr:+d}")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--host", default="pavloff.local")
    p.add_argument("--serial", action="store_true", help="use USB serial instead of WiFi")
    p.add_argument("--port", default="auto", help="serial port (default: first /dev/cu.usbmodem*)")
    sub = p.add_subparsers(dest="action", required=True)

    s = sub.add_parser("provision")
    s.add_argument("--ssid")
    s.set_defaults(func=cmd_provision)

    s = sub.add_parser("status")
    s.set_defaults(func=cmd_status)

    s = sub.add_parser("set-ota-key", help="(USB) enable WiFi firmware updates with a random key")
    s.set_defaults(func=cmd_set_ota_key)

    s = sub.add_parser("ota", help="upload firmware over WiFi")
    s.add_argument("--bin", default=".pio/build/esp1/firmware.bin")
    s.set_defaults(func=cmd_ota)

    s = sub.add_parser("cmd")
    s.add_argument("command", nargs="+")
    s.add_argument("--wait", type=float, default=1.5)
    s.set_defaults(func=cmd_cmd)

    s = sub.add_parser("record")
    s.add_argument("-o", "--out", default=time.strftime("pavloff_%Y%m%d_%H%M%S.csv"))
    s.add_argument("-s", "--seconds", type=float)
    s.add_argument("--set", action="append", help='command to send first, e.g. --set "set repAccel 0.2"')
    s.add_argument("-v", "--verbose", action="store_true", help="also print STATE events")
    s.set_defaults(func=cmd_record)

    s = sub.add_parser("analyze")
    s.add_argument("csv")
    s.set_defaults(func=cmd_analyze)

    args = p.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
