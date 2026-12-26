"""Local LiveContainer releases for the personal 9.51.1 fork. Python 3.10+."""
import argparse
from copy import copy
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
from zipfile import ZipFile, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
PACKAGES = ROOT / "packages"
STABLE = PACKAGES / "stable/v24"
IPA = STABLE / "YTMusicUltimate-9.51.1-Crossfade-v24.ipa"
ZIP = STABLE / "YTMUltimate.zip"
HASHES = {
    IPA: "fdc2dd41008d0ed26d2503896b5e983ae203d6c14b8847485de033662ea1a13f",
    ZIP: "7915fcc7cc9f40a57783ace53ef22d859efb4b5a0f9e34e426afb5404b409d70",
    STABLE / "source.bundle": "761d25e10ef439b574717e296f7e499a10e05b24b4c860cc590b39921437ad5c",
}
APP = "Payload/YouTubeMusic.app/"
DYLIB = "YTMusicUltimate.dylib"
TARGET = APP + "Frameworks/" + DYLIB
BUNDLE = "YTMusicUltimate.bundle/"
SUB = b"CydiaSubstrate.framework/CydiaSubstrate"
REPO = "amdspeaks/YTMusicUltimate"


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    with path.open("rb") as stream:
        h = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            h.update(chunk)
        return h.hexdigest()


def stable():
    for path, expected in HASHES.items():
        require(digest(path) == expected, f"Stable backup mismatch: {path}")
    print("Verified v24 IPA, tweak ZIP and source bundle")


def prepare(binary):
    data = bytearray(binary)
    require(struct.unpack_from("<II", data) == (0xfeedfacf, 0x100000c), "Expected arm64 Mach-O")
    count, size = struct.unpack_from("<II", data, 16)
    pos = 32
    deps = []
    for _ in range(count):
        cmd, length = struct.unpack_from("<II", data, pos)
        end = pos + length
        require(length >= 8 and length % 8 == 0 and end <= len(data), "Invalid load command")
        if cmd == 12:
            start = pos + struct.unpack_from("<I", data, pos + 8)[0]
            require(pos + 24 <= start < end, "Invalid library offset")
            name = bytes(data[start:end]).split(b"\0")[0]
            if name == b"/Library/Frameworks/" + SUB:
                name = b"@rpath/" + SUB
                require(len(name) < end - start, "No space for substrate path")
                data[start:end] = name.ljust(end - start, b"\0")
            deps.append(name)
        pos = end
    require(pos == 32 + size and b"@rpath/" + SUB in deps, "Invalid dependencies")
    return bytes(data), sorted(deps)


def replacements(artifact):
    with ZipFile(artifact) as z:
        names = [p for p in z.namelist() if not p.endswith("/")]
        require(len(names) == len(set(names)), "Duplicate tweak entry")
        out = {}
        for name in names:
            if name == "YTMUltimate/" + DYLIB:
                out[TARGET], deps = prepare(z.read(name))
            else:
                require(name.startswith("YTMUltimate/" + BUNDLE) and "\\" not in name
                        and not set(name.split("/")) & {"", ".", ".."}
                        and not name.lower().endswith(".dylib"), "Unexpected file " + name)
                out[APP + name.split("/", 1)[1]] = z.read(name)
    require(TARGET in out and out.get(APP + BUNDLE + "en.lproj/Localizable.strings")
            and any(k.startswith(APP + BUNDLE + "icons/") and k.endswith(".png") for k in out),
            "Incomplete tweak")
    return out, deps


def package(artifact, dest):
    stable()
    updates, deps = replacements(artifact)
    with ZipFile(IPA) as base:
        require(deps == prepare(base.read(TARGET))[1], "Dependencies differ from v24")
        fixed = {i.filename: i for i in base.infolist()
                 if i.filename != TARGET and not i.filename.startswith(APP + BUNDLE)}
        with ZipFile(dest, "x", compression=ZIP_DEFLATED, compresslevel=1) as result:
            for name, info in fixed.items():
                result.writestr(copy(info), base.read(name), compresslevel=1)
            result.writestr(copy(base.getinfo(TARGET)), updates[TARGET])
            for name in sorted(updates.keys() - {TARGET}):
                result.writestr(name, updates[name])
        with ZipFile(dest) as result:
            require(len(result.namelist()) == len(fixed) + len(updates), "Unexpected file count")
            for name in fixed:
                require(result.read(name) == base.read(name), "Changed app file " + name)
            for name, data in updates.items():
                require(result.read(name) == data, "Bad replacement " + name)
            require(result.getinfo(TARGET).external_attr >> 16 & 0o111, "Non-executable tweak")


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def build(folder, sha, run):
    if run:
        args = ["gh", "run", "view", run, "-R", REPO]
        meta = json.loads(output(*args, "--json", "headSha,workflowName,status"))
        require(meta["headSha"] == sha and meta["workflowName"] == "Build LiveContainer tweak",
                "Wrong workflow or commit")
        if meta["status"] != "completed":
            subprocess.run(["gh", "run", "watch", run, "-R", REPO, "--interval", "20",
                            "--exit-status"], check=True, stdout=subprocess.DEVNULL, timeout=1200)
        require(output(*args, "--json", "conclusion", "-q", ".conclusion") == "success", "CI failed")
        subprocess.run(["gh", "run", "download", run, "-R", REPO, "-n",
                        "LiveContainer-YTMUltimate", "-D", str(folder)], check=True)
    else:
        archive = subprocess.check_output(["git", "archive", sha, "Source", "layout", "Makefile",
                                           "tests", "tools/build.sh", "control", "YTMusicUltimate.plist"])
        subprocess.run(["docker", "run", "--rm", "-i", "--network=none",
                        "-v", f"{folder}:/output", "ytmu-local:v1"], input=archive, check=True)


def main():
    os.chdir(ROOT)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["verify", "stable", "build", "replay"])
    parser.add_argument("--run", help="Use a specific successful GitHub Actions run for HEAD")
    parser.add_argument("--send", action="store_true", help="Open the verified file in LocalSend")
    args = parser.parse_args()
    require(not args.run or args.action == "build", "--run requires build")
    if args.action in ("stable", "verify"):
        stable()
        if args.action == "verify":
            with ZipFile(IPA) as base:
                require(all(base.read(k) == v for k, v in replacements(ZIP)[0].items()), "v24 mismatch")
            return
        path = IPA
    else:
        sha = output("git", "rev-parse", "HEAD")
        if args.action == "build":
            subprocess.run([os.sys.executable, "-m", "unittest", "discover", "-s", "tests"], check=True)
            require(not output("git", "status", "--porcelain"), "Commit changes before building HEAD")
        with tempfile.TemporaryDirectory(dir=PACKAGES) as tmp:
            folder = Path(tmp)
            if args.action == "build":
                build(folder, sha, args.run)
            else:
                shutil.copyfile(ZIP, folder / ZIP.name)
            path = folder / ("YTMusicUltimate-9.51.1-" + (sha[:10] if args.action == "build" else "replay") + ".ipa")
            package(folder / ZIP.name, path)
            checksum = digest(path)
            (folder / "SHA256.txt").write_text(checksum + "  " + path.name + "\n")
            dest = PACKAGES / "candidates" / (path.stem + "-" + checksum[:12])
            dest.parent.mkdir(exist_ok=True)
            if not dest.exists():
                shutil.copytree(folder, dest)
            path = dest / path.name
            require(digest(path) == checksum, "Candidate mismatch")
    print(path, digest(path))
    if args.send:
        config = PACKAGES / "localsend.txt"
        exe = os.environ.get("LOCALSEND_EXE") or (config.read_text().strip() if config.exists() else None) or shutil.which("localsend_app.exe")
        require(exe, "Set LOCALSEND_EXE to your LocalSend executable")
        subprocess.Popen([exe, str(path)])


if __name__ == "__main__":
    main()
