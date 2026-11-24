#!/usr/bin/env python3
"""Signs the iPhone app in to Steam for Cloud saves, with a QR code that the Steam Mobile app approves.

No password is typed here. The refresh token Steam issues is written to a file readable only by you,
copied into the app's Documents folder on the phone (HADES_DEVICE and HADES_BUNDLE_ID from local.env),
and deleted from the Mac. On its next start the app moves it into its Keychain and deletes the file.

  tools/steam_sign_in.py            sign in and copy the sign-in to the phone
  tools/steam_sign_in.py --keep     also keep build/steam-session.json on the Mac (for tools/cloud_core_check.sh)
"""
import base64, json, os, subprocess, sys, tempfile, time, urllib.parse, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
API = "https://api.steampowered.com/IAuthenticationService"


def varint(n):
    out = bytearray()
    while True:
        b, n = n & 0x7F, n >> 7
        out.append(b | (0x80 if n else 0))
        if not n:
            return bytes(out)


def field(num, value):
    if isinstance(value, int):
        return varint(num << 3) + varint(value)
    value = value.encode() if isinstance(value, str) else value
    return varint(num << 3 | 2) + varint(len(value)) + value


def parse(data):
    out, i = {}, 0
    def read():
        nonlocal i
        v = shift = 0
        while True:
            b = data[i]; i += 1
            v |= (b & 0x7F) << shift; shift += 7
            if not b & 0x80:
                return v
    while i < len(data):
        key = read()
        num, wire = key >> 3, key & 7
        if wire == 0:
            v = read()
        elif wire == 2:
            n = read(); v = data[i:i + n]; i += n
        elif wire == 5:
            v = data[i:i + 4]; i += 4
        elif wire == 1:
            v = data[i:i + 8]; i += 8
        else:
            raise ValueError(f"wire type {wire}")
        out.setdefault(num, []).append(v)
    return out


def call(method, body):
    data = urllib.parse.urlencode({"input_protobuf_encoded": base64.b64encode(body).decode()}).encode()
    req = urllib.request.Request(f"{API}/{method}/v1", data=data, headers={"User-Agent": "hades2-ios"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        if resp.headers.get("x-eresult") not in (None, "1"):
            raise SystemExit(f"{method}: EResult {resp.headers.get('x-eresult')}")
        return parse(resp.read())


def show_qr(url):
    png = os.path.join(ROOT, "build", "steam-sign-in-qr.png")
    os.makedirs(os.path.dirname(png), exist_ok=True)
    swift = f'''import CoreImage; import AppKit
let f = CIFilter(name: "CIQRCodeGenerator")!
f.setValue("{url}".data(using: .utf8), forKey: "inputMessage")
let rep = NSBitmapImageRep(ciImage: f.outputImage!.transformed(by: CGAffineTransform(scaleX: 12, y: 12)))
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "{png}"))'''
    subprocess.run(["swift", "-"], input=swift.encode(), check=True, capture_output=True)
    subprocess.run(["open", png])
    print(f"Scan the QR code with the Steam Mobile app (Steam Guard > scan) and approve. ({png})", flush=True)


def sign_in():
    name = "Hades II on iPhone"
    begin = call("BeginAuthSessionViaQR", field(1, name) + field(2, 1) + field(3, field(1, name) + field(2, 1)))
    client_id, request_id, url = begin[1][0], begin[3][0], begin[2][0].decode()
    show_qr(url)
    deadline = time.time() + 300
    while time.time() < deadline:
        time.sleep(5)
        poll = call("PollAuthSessionStatus", field(1, client_id) + field(2, request_id))
        if 2 in poll and poll[2][0].decode() != url:  # Steam replaced the QR code
            client_id, url = poll[1][0], poll[2][0].decode()
            show_qr(url)
        if 3 in poll:
            return {"account": poll[6][0].decode(), "refresh": poll[3][0].decode()}
    raise SystemExit("No approval within 5 minutes.")


def local_env():
    env = {}
    for line in open(os.path.join(ROOT, "local.env")):
        line = line.split("#")[0].strip()
        if "=" in line:
            k, v = line.split("=", 1)
            env[k] = v.strip().strip('"')
    return env


def main():
    session = sign_in()
    print(f"Signed in as {session['account']}.")
    env = local_env()
    with tempfile.TemporaryDirectory() as tmp:
        os.makedirs(os.path.join(tmp, "Documents"))
        path = os.path.join(tmp, "Documents", "steam-session.json")
        fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(session, f)
        subprocess.run(["xcrun", "devicectl", "device", "copy", "to", "--device", env["HADES_DEVICE"], "--domain-type", "appDataContainer",
                        "--domain-identifier", env["HADES_BUNDLE_ID"], "--source", path, "--destination", "Documents/steam-session.json"],
                       check=True, capture_output=True)
        print("Copied to the app. It takes the sign-in on its next start.")
        if "--keep" in sys.argv:
            keep = os.path.join(ROOT, "build", "steam-session.json")
            fd = os.open(keep, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w") as f:
                json.dump(session, f)
            print(f"Kept on this Mac in {keep}.")


if __name__ == "__main__":
    main()
