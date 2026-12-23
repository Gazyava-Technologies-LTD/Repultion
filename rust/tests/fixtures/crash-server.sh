#!/bin/sh
exec python3 -c '
import socket, sys, time

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.settimeout(10)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 0))
srv.listen(4)
port = srv.getsockname()[1]
sys.stdout.write(f"listening on tcp port at {port} for HTTP\n")
sys.stdout.flush()

conn, _ = srv.accept()
conn.settimeout(10)
buf = b""
while b"\r\n\r\n" not in buf:
    chunk = conn.recv(4096)
    if not chunk:
        break
    buf += chunk
header_bytes, _, body = buf.partition(b"\r\n\r\n")
content_len = 0
for line in header_bytes.decode("latin1").split("\r\n")[1:]:
    if line.lower().startswith("content-length:"):
        content_len = int(line.split(":", 1)[1].strip())
while len(body) < content_len:
    chunk = conn.recv(4096)
    if not chunk:
        break
    body += chunk
conn.sendall(
    b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
)
try:
    conn.shutdown(socket.SHUT_WR)
except OSError:
    pass
conn.close()
srv.close()

time.sleep(0.05)
sys.stderr.write(
    "ERROR: pre-crash diagnostic\n"
    "WARN: transient warning before exit\n"
    "panic: crash reason\n"
    "goroutine 1 [running]:\n"
    "main.main()\n"
)
sys.stderr.flush()
sys.exit(2)
'
