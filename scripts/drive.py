#!/usr/bin/env python3
"""Private Google Drive transfer for CI. Secrets via env only, never printed.
Usage:
  drive.py download FILE_ID OUT [EXPECTED_SHA256] [EXPECTED_SIZE]
  drive.py upload LOCAL_FILE DRIVE_NAME
Env: GOOGLE_CLIENT_ID, GOOGLE_CLIENT_SECRET, GOOGLE_REFRESH_TOKEN
"""
import hashlib, json, os, pathlib, sys, urllib.parse, urllib.request

def token():
    data = urllib.parse.urlencode({
        "client_id": os.environ["GOOGLE_CLIENT_ID"],
        "client_secret": os.environ["GOOGLE_CLIENT_SECRET"],
        "refresh_token": os.environ["GOOGLE_REFRESH_TOKEN"],
        "grant_type": "refresh_token",
    }).encode()
    req = urllib.request.Request("https://oauth2.googleapis.com/token", data=data)
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)["access_token"]

def download(file_id, out, sha="", size=""):
    out = pathlib.Path(out); out.parent.mkdir(parents=True, exist_ok=True)
    url = f"https://www.googleapis.com/drive/v3/files/{urllib.parse.quote(file_id)}?alt=media&supportsAllDrives=true"
    req = urllib.request.Request(url, headers={"Authorization": f"Bearer {token()}"})
    h = hashlib.sha256(); total = 0
    with urllib.request.urlopen(req, timeout=120) as r, open(out, "wb") as f:
        while True:
            chunk = r.read(8 * 1024 * 1024)
            if not chunk: break
            f.write(chunk); h.update(chunk); total += len(chunk)
            if total % (512 * 1024 * 1024) < len(chunk):
                print(f"downloaded {total/1e9:.2f} GB", flush=True)
    print(f"downloaded {out.name}: {total} bytes sha256={h.hexdigest()}")
    if size and total != int(size): sys.exit(f"size mismatch: {total} != {size}")
    if sha and h.hexdigest() != sha.lower(): sys.exit("sha256 mismatch")

def upload(local, name):
    local = pathlib.Path(local); size = local.stat().st_size
    meta = json.dumps({"name": name}).encode()
    req = urllib.request.Request(
        "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&supportsAllDrives=true",
        data=meta, method="POST",
        headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json",
                 "X-Upload-Content-Type": "application/octet-stream",
                 "X-Upload-Content-Length": str(size)})
    with urllib.request.urlopen(req, timeout=60) as r:
        session = r.headers["Location"]
    sent = 0
    with open(local, "rb") as f:
        while sent < size:
            chunk = f.read(16 * 1024 * 1024)
            end = sent + len(chunk) - 1
            req = urllib.request.Request(session, data=chunk, method="PUT",
                headers={"Content-Length": str(len(chunk)),
                         "Content-Range": f"bytes {sent}-{end}/{size}"})
            try:
                with urllib.request.urlopen(req, timeout=300) as r:
                    body = r.read()
                    if r.status in (200, 201):
                        print(f"uploaded {name}: {size} bytes id={json.loads(body)['id']}")
            except urllib.error.HTTPError as e:
                if e.code != 308: raise
            sent += len(chunk)
            print(f"uploaded {sent/1e6:.0f}/{size/1e6:.0f} MB", flush=True)

if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "download": download(sys.argv[2], sys.argv[3], *(sys.argv[4:6] + ["", ""])[:2])
    elif cmd == "upload": upload(sys.argv[2], sys.argv[3])
    else: sys.exit("download|upload")
