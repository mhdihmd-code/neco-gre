#!/usr/bin/env python3
import os
import select
import selectors
import signal
import socket
import sys
import time

STATS_FILE = "/run/neco-ratio.stats"
DEFAULT_STREAMS = 16
SOCK_BUF = 2 * 1024 * 1024
CHUNK_SIZE = 262144
running = True


def on_sig(_sig, _frame):
    global running
    running = False


def write_stats(kv):
    tmp = STATS_FILE + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            for k, v in kv.items():
                f.write(f"{k}={v}\n")
        os.replace(tmp, STATS_FILE)
    except OSError:
        pass


def read_nic_bytes(iface):
    base = f"/sys/class/net/{iface}/statistics"
    with open(f"{base}/rx_bytes", "r", encoding="utf-8") as f:
        rx = int(f.read().strip())
    with open(f"{base}/tx_bytes", "r", encoding="utf-8") as f:
        tx = int(f.read().strip())
    return rx, tx


def run_sink(port, allow_ip):
    sel = selectors.DefaultSelector()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", port))
    srv.listen(128)
    srv.setblocking(False)
    sel.register(srv, selectors.EVENT_READ, data=None)

    total_rx = 0
    last_rx = 0
    last_t = time.monotonic()
    clients = set()

    print(f"[OK] neco-ratio sink listening on TCP :{port} (allow={allow_ip})", flush=True)

    while running:
        events = sel.select(timeout=1.0)
        for key, _ in events:
            if key.data is None:
                try:
                    conn, addr = srv.accept()
                except OSError:
                    continue
                if allow_ip not in ("", "any", "0.0.0.0") and addr[0] != allow_ip:
                    conn.close()
                    continue
                conn.setblocking(False)
                try:
                    conn.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, SOCK_BUF)
                except OSError:
                    pass
                sel.register(conn, selectors.EVENT_READ, data=addr)
                clients.add(conn)
            else:
                conn = key.fileobj
                try:
                    data = conn.recv(CHUNK_SIZE)
                except OSError:
                    data = b""
                if data:
                    total_rx += len(data)
                else:
                    try:
                        sel.unregister(conn)
                    except Exception:
                        pass
                    clients.discard(conn)
                    try:
                        conn.close()
                    except OSError:
                        pass

        now = time.monotonic()
        dt = now - last_t
        if dt >= 1.0:
            mbps = ((total_rx - last_rx) * 8.0) / (dt * 1_000_000.0)
            write_stats({
                "mode": "sink",
                "status": "RECEIVING" if clients else "LISTENING",
                "port": port,
                "allow_ip": allow_ip,
                "clients": len(clients),
                "rx_bytes": total_rx,
                "rx_mbps": f"{mbps:.2f}",
            })
            last_rx = total_rx
            last_t = now

    for c in list(clients):
        try:
            c.close()
        except OSError:
            pass
    try:
        srv.close()
    except OSError:
        pass
    try:
        os.remove(STATS_FILE)
    except OSError:
        pass


def open_sender_sock(target_ip, port):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(4.0)
    try:
        s.setsockopt(socket.IPPROTO_IP, socket.IP_TOS, 0x20)
    except OSError:
        pass
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, SOCK_BUF)
    except OSError:
        pass
    try:
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_CONGESTION, b"bbr")
    except OSError:
        pass
    s.connect((target_ip, port))
    s.setblocking(False)
    return s


def run_sender(target_ip, port, ratio, max_mbps, iface, streams=DEFAULT_STREAMS):
    ratio = max(1.2, min(25.0, float(ratio)))
    max_mbps = max(1.0, min(5000.0, float(max_mbps)))
    streams = max(1, min(64, int(streams)))
    max_bps = max_mbps * 125_000.0

    payload = memoryview(os.urandom(CHUNK_SIZE))
    base_rx, base_tx = read_nic_bytes(iface)
    fake_sent = 0
    last_fake = 0
    last_stat_t = time.monotonic()
    last_active_t = last_stat_t
    last_conn_try = last_stat_t - 10.0
    socks = []
    status = "IDLE"
    last_err = ""

    print(
        f"[OK] neco-ratio sender active -> {target_ip}:{port} "
        f"(streams={streams}, ratio={ratio}x, cap={max_mbps}Mbps, iface={iface})",
        flush=True,
    )

    slice_sec = 0.05

    while running:
        t0 = time.monotonic()
        try:
            rx_now, tx_now = read_nic_bytes(iface)
        except OSError as e:
            last_err = str(e)
            time.sleep(1.0)
            continue

        if rx_now < base_rx or tx_now < base_tx:
            base_rx, base_tx = rx_now, tx_now

        s_rx = rx_now - base_rx
        s_tx = tx_now - base_tx
        needed = int(s_rx * ratio) - s_tx

        if needed >= 4096:
            if len(socks) < streams and (t0 - last_conn_try) >= 1.5:
                last_conn_try = t0
                missing = streams - len(socks)
                to_open = min(missing, 8 if len(socks) == 0 else 4)
                for _ in range(to_open):
                    try:
                        socks.append(open_sender_sock(target_ip, port))
                        last_err = ""
                    except OSError as e:
                        last_err = str(e)
                        break

            if socks:
                budget = min(needed, max(16384, int(max_bps * slice_sec)))
                sent_slice = 0
                status = "UPLOADING"
                while sent_slice < budget and running and socks and (time.monotonic() - t0) < slice_sec:
                    try:
                        _, writable, _ = select.select([], socks, [], 0.005)
                    except (OSError, ValueError):
                        break
                    if not writable:
                        break
                    progressed = False
                    for s in writable:
                        chunk_len = min(CHUNK_SIZE, budget - sent_slice)
                        if chunk_len <= 0:
                            break
                        try:
                            n = s.send(payload[:chunk_len])
                            if n <= 0:
                                raise OSError("connection closed by peer")
                            sent_slice += n
                            fake_sent += n
                            progressed = True
                            last_active_t = time.monotonic()
                        except (BlockingIOError, InterruptedError):
                            continue
                        except OSError as e:
                            last_err = str(e)
                            try:
                                s.close()
                            except OSError:
                                pass
                            if s in socks:
                                socks.remove(s)
                        if sent_slice >= budget:
                            break
                    if not progressed:
                        break
            else:
                status = "RECONNECTING"
        else:
            status = "IDLE"
            if socks and (t0 - last_active_t) > 60.0:
                for s in socks:
                    try:
                        s.close()
                    except OSError:
                        pass
                socks.clear()

        now = time.monotonic()
        dt = now - last_stat_t
        if dt >= 1.0:
            fake_mbps = ((fake_sent - last_fake) * 8.0) / (dt * 1_000_000.0)
            s_ratio = (s_tx / s_rx) if s_rx > 0 else 0.0
            t_ratio = (tx_now / rx_now) if rx_now > 0 else 0.0
            write_stats({
                "mode": "sender",
                "status": status,
                "target": f"{target_ip}:{port}",
                "iface": iface,
                "streams": streams,
                "active_streams": len(socks),
                "target_ratio": f"{ratio:.2f}",
                "cap_mbps": f"{max_mbps:.1f}",
                "fake_mbps": f"{fake_mbps:.2f}",
                "fake_bytes": fake_sent,
                "session_rx": s_rx,
                "session_tx": s_tx,
                "session_ratio": f"{s_ratio:.2f}",
                "total_rx": rx_now,
                "total_tx": tx_now,
                "total_ratio": f"{t_ratio:.2f}",
                "last_err": last_err.replace("\n", " "),
            })
            last_fake = fake_sent
            last_stat_t = now

        if status == "UPLOADING":
            rem = slice_sec - (time.monotonic() - t0)
            if rem > 0:
                time.sleep(rem)
        elif status == "RECONNECTING":
            time.sleep(2.0)
        else:
            time.sleep(0.5)

    for s in socks:
        try:
            s.close()
        except OSError:
            pass
    try:
        os.remove(STATS_FILE)
    except OSError:
        pass


def main():
    signal.signal(signal.SIGTERM, on_sig)
    signal.signal(signal.SIGINT, on_sig)
    if len(sys.argv) < 3:
        sys.exit(1)
    mode = sys.argv[1]
    if mode == "sink":
        port = int(sys.argv[2])
        allow_ip = sys.argv[3] if len(sys.argv) >= 4 else "any"
        run_sink(port, allow_ip)
    elif mode == "sender":
        if len(sys.argv) < 7:
            sys.exit(1)
        streams = int(sys.argv[7]) if len(sys.argv) >= 8 else DEFAULT_STREAMS
        run_sender(sys.argv[2], int(sys.argv[3]), float(sys.argv[4]), float(sys.argv[5]), sys.argv[6], streams)
    else:
        sys.exit(1)


if __name__ == "__main__":
    main()
