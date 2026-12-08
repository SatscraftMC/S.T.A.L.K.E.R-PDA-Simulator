#!/usr/bin/env python3
"""A real peer on the fips mesh: native datagram API client against a live daemon.

Speaks the same line protocol as fips_mock, but through a real fips node so
the PDA's FIPS carrier can be exercised without the mock.

    python3 fips_peer.py --api /path/to/api.sock --ctl /path/to/control.sock \
        --peer npub1... --local-port 4600 --message "hello"
"""
import argparse
import json
import os
import select
import socket
import struct
import sys
import time


def log(*a):
    print("[fips-peer]", *a, file=sys.stderr, flush=True)


def unix_connect(path, timeout=5.0):
    fd = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    fd.settimeout(timeout)
    fd.connect(path)
    return fd


def recv_line_with_fd(fd, timeout=5.0):
    """One reply: a line, and optionally a descriptor (SCM_RIGHTS).

    Returns (line_bytes, anc_fd_or_None). Uses recvmsg so the descriptor
    is never lost to a plain read.
    """
    buf = b""
    got_fd = None
    end = time.time() + timeout
    while time.time() < end:
        remaining = max(0.0, end - time.time())
        r, _, _ = select.select([fd], [], [], remaining)
        if not r:
            break
        # CMSG_SPACE(sizeof(int)) is 24 on x86_64 Linux; a too-small buffer
        # makes the kernel set MSG_CTRUNC and drop the descriptor entirely.
        cmsg = bytearray(256)
        try:
            data, anc, flags, addr = fd.recvmsg(4096, len(cmsg))
        except OSError as e:
            log("recvmsg failed:", e)
            break
        if not data:
            break
        buf += data
        # pull every descriptor out of the control data
        for level, ctype, cdata in anc:
            if level == socket.SOL_SOCKET and ctype == socket.SCM_RIGHTS:
                n = len(cdata) // struct.calcsize("i")
                fds = struct.unpack(f"{n}i", cdata[: n * struct.calcsize("i")])
                for i, v in enumerate(fds):
                    if got_fd is None:
                        got_fd = v
                    else:
                        os.close(v)
        if flags & socket.MSG_CTRUNC:
            log("control data truncated — descriptor lost")
        if b"\n" in buf:
            line, _ = buf.split(b"\n", 1)
            return line, got_fd
    return buf, got_fd


def wrap_fd(raw):
    """SCM_RIGHTS hands back a bare int; the socket API needs an object."""
    if raw is None:
        return None
    s = socket.socket(fileno=raw)
    # socket(fileno=) takes ownership; prevent double-close surprises later
    return s


def setup_command(api_path, command, params, timeout=5.0):
    """One command on a fresh setup connection. Returns (reply_dict, sock|None)."""
    fd = unix_connect(api_path, timeout)
    try:
        cmd = json.dumps({"command": command, "params": params}) + "\n"
        fd.sendall(cmd.encode())
        line, got_fd = recv_line_with_fd(fd, timeout)
        reply = json.loads(line.decode()) if line else {}
        return reply, wrap_fd(got_fd)
    finally:
        fd.close()  # the connection owns nothing; the descriptor does


def control_query(ctl_path, command, timeout=5.0):
    fd = unix_connect(ctl_path, timeout)
    try:
        fd.sendall((json.dumps({"command": command}) + "\n").encode())
        line, _ = recv_line_with_fd(fd, timeout)
        return json.loads(line.decode()) if line else {}
    finally:
        fd.close()


def event_line(content, name, room="SECTOR"):
    """The unsigned NIP-01 shape the app accepts (pubkey '', no sig)."""
    import hashlib
    ts = int(time.time())
    tags = [["room", room], ["t", room], ["name", name]]
    ser = json.dumps([0, "", ts, 1, tags, content],
                     separators=(",", ":"), ensure_ascii=False)
    eid = hashlib.sha256(ser.encode("utf-8")).hexdigest()
    ev = {"id": eid, "pubkey": "", "created_at": ts, "kind": 1,
          "tags": tags, "content": content}
    return json.dumps(ev).encode()


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--api", required=True, help="daemon native API socket")
    ap.add_argument("--ctl", required=True, help="daemon control socket")
    ap.add_argument("--peer", required=True, help="remote npub (the PDA's node)")
    ap.add_argument("--local-port", type=int, default=4600)
    ap.add_argument("--remote-port", type=int, default=4600)
    ap.add_argument("--message", default="anyone got the drop coords")
    ap.add_argument("--sender", default="ROOK")
    ap.add_argument("--duration", type=float, default=15.0,
                    help="seconds to stay up")
    ap.add_argument("--send-after", type=float, default=2.0,
                    help="seconds before connecting out to the peer")
    args = ap.parse_args()

    # Hold our listen port. The PDA's fips.c refresh_peers() dials every
    # peer it sees on the control socket at port 4600 — that outbound
    # connect is the flow we exchange on. (The app's listener never takes
    # arrival descriptors: it uses plain recv, so a peer dialling *it*
    # would have its flow dropped. We only listen.)
    reply, lfd = setup_command(args.api, "listen",
                               {"local_port": args.local_port})
    if lfd is None or reply.get("status") != "ok":
        log("listen failed:", reply)
        return 1
    log(f"listening on port {args.local_port}")

    lfd.setblocking(False)

    flows = []          # socket objects the app opened to us
    sent = False
    deadline = time.time() + args.duration

    while time.time() < deadline:
        # accept the app's outbound connect
        r, _, _ = select.select([lfd], [], [], 0.2)
        if r:
            try:
                data, anc, _, _ = lfd.recvmsg(2048, 256)
            except BlockingIOError:
                data = b""
                anc = []
            except OSError as e:
                log("listener read:", e)
                data = b""
                anc = []
            arrived_fd = None
            for level, ctype, cdata in anc:
                if level == socket.SOL_SOCKET and ctype == socket.SCM_RIGHTS:
                    n = len(cdata) // struct.calcsize("i")
                    fds = struct.unpack(f"{n}i", cdata[: n * struct.calcsize("i")])
                    if fds:
                        arrived_fd = fds[0]
                        for extra in fds[1:]:
                            os.close(extra)
            if data:
                try:
                    arr = json.loads(data.decode())
                    log("arrival:", {k: arr.get(k) for k in
                                     ("peer", "remote_port", "max_payload")})
                except (json.JSONDecodeError, UnicodeDecodeError):
                    log("arrival raw:", data[:200])
            if arrived_fd is not None:
                fsock = wrap_fd(arrived_fd)
                fsock.setblocking(False)
                flows.append(fsock)
                # the app just dialed us: talk on that flow
                if not sent:
                    payload = event_line(args.message, args.sender)
                    try:
                        fsock.setblocking(True)
                        fsock.send(payload)
                        log(f"sent on inbound flow: {args.message}")
                        sent = True
                    except OSError as e:
                        log("send on arrival failed:", e)
                    finally:
                        fsock.setblocking(False)

        # read whatever the app wrote on our flows
        for fsock in list(flows):
            r, _, _ = select.select([fsock], [], [], 0)
            if not r:
                continue
            try:
                data = fsock.recv(4096)
            except OSError as e:
                log("flow read:", e)
                data = b""
            if data:
                try:
                    m = json.loads(data)
                    shown = m.get("content") or ""
                except (json.JSONDecodeError, UnicodeDecodeError):
                    shown = repr(data[:200])
                log("from app:", shown)
                # one exchange is enough: keep the flow a moment for a
                # second line, then drop it (v1 has no half-close)
                if args.duration and time.time() > deadline - 0.5:
                    fsock.close()
                    flows.remove(fsock)
            elif data == b"":
                try:
                    fsock.close()
                except OSError:
                    pass
                if fsock in flows:
                    flows.remove(fsock)

        if sent and not flows:
            # we sent and the app's reply (if any) has been read or timed out
            pass

    for fsock in flows:
        try:
            fsock.close()
        except OSError:
            pass
    try:
        lfd.close()
    except OSError:
        pass
    log("done, sent=", sent)
    return 0 if sent else 2


if __name__ == "__main__":
    sys.exit(main())
