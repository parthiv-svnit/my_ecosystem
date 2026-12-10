"""Builds the Ecosystem apps.

    python build.py windows     ->  dist/Ecosystem-Windows/ (+ .zip, + installer if Inno Setup is present)
    python build.py android     ->  dist/Ecosystem-Android.apk (+ per-CPU APKs)
    python build.py all

Windows bundle = Flutter app + the PC engine (Python, frozen with PyInstaller)
+ adb (for Wired mode) copied from your Android SDK when available
+ "Ecosystem Camera" (a phone as this PC's webcam: third_party/softcam, built
with Visual Studio's C++ build tools when they're installed).
"""

import hashlib
import http.client
import os
import re
import shutil
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent
APP = ROOT / "my_ecosystem"
DIST = ROOT / "dist"
WORK = ROOT / "build" / "engine"


def run(cmd, cwd=ROOT, env=None):
    print(f"\n$ {' '.join(map(str, cmd))}", flush=True)
    subprocess.run(cmd, cwd=cwd, check=True, shell=(os.name == "nt" and cmd[0] == "flutter"), env=env)


def find_adb_dir() -> Path | None:
    for base in (os.environ.get("ANDROID_HOME"), os.environ.get("ANDROID_SDK_ROOT"),
                 os.path.join(os.environ.get("LOCALAPPDATA", ""), "Android", "Sdk")):
        if base and (Path(base) / "platform-tools" / "adb.exe").exists():
            return Path(base) / "platform-tools"
    adb = shutil.which("adb")
    return Path(adb).parent if adb else None


def find_msbuild() -> Path | None:
    """Visual Studio's MSBuild (any edition, Build Tools included), or one on PATH."""
    vswhere = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"),
                   "Microsoft Visual Studio", "Installer", "vswhere.exe")
    if vswhere.exists():
        found = subprocess.run([str(vswhere), "-latest", "-products", "*", "-requires", "Microsoft.Component.MSBuild",
                                "-find", r"MSBuild\**\Bin\MSBuild.exe"], capture_output=True, text=True).stdout.split("\n")
        if found and found[0].strip():
            return Path(found[0].strip())
    found = shutil.which("MSBuild")
    return Path(found) if found else None


def build_softcam() -> Path | None:
    """The virtual camera DLL (third_party/softcam), or None without C++ build tools."""
    msbuild = find_msbuild()
    if not msbuild:
        print("MSBuild not found: this build has no 'Ecosystem Camera' (a phone as webcam). Install "
              "Visual Studio Build Tools with 'Desktop development with C++' to include it.")
        return None
    out = ROOT / "build" / "softcam"
    run([str(msbuild), str(ROOT / "third_party" / "softcam" / "src" / "softcam" / "softcam.vcxproj"),
         "/nologo", "/m", "/v:minimal", "/p:Configuration=Release", "/p:Platform=x64", f"/p:SolutionDir={out}\\"])
    dll = out / "x64" / "Release" / "softcam.dll"
    return dll if dll.exists() else None


def build_engine() -> Path:
    """Freezes engine/ into a windowless one-folder app (stdin/stdout talk to the app)."""
    run([sys.executable, "-m", "pip", "install", "-q", "-r", str(ROOT / "requirements.txt"), "pyinstaller"])
    run([
        sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--onedir", "--noconsole",
        "--name", "ecosystem-engine",
        "--distpath", str(WORK / "dist"), "--workpath", str(WORK / "work"), "--specpath", str(WORK),
        "--collect-all", "sdl2dll", "--collect-all", "windows_capture", "--collect-submodules", "av",
        # sound: soundcard reads its C declarations from a header file next to it at import
        "--collect-all", "soundcard", "--hidden-import", "_cffi_backend",
        "--hidden-import", "sdl2.sdlttf",
        "--exclude-module", "cv2", "--exclude-module", "tkinter", "--exclude-module", "matplotlib",
        "--exclude-module", "IPython", "--exclude-module", "pytest",
        str(ROOT / "engine_main.py"),
    ])
    return WORK / "dist" / "ecosystem-engine"


def move_aside(folder: Path, to: Path):
    """Windows won't delete files a running program uses: deleting the app folder while
    Ecosystem runs from it gets halfway and leaves a broken app. Renaming the folder is
    all or nothing, so a running app stops the build here with nothing changed."""
    try:
        folder.rename(to)
    except OSError:
        sys.exit(f"\n{folder} is in use: Ecosystem is still running from it (closing its window only "
                 "hides it in the tray). Right-click its tray icon > Quit Ecosystem (or end Ecosystem "
                 "and ecosystem-engine in Task Manager), then run this again.")


def fetch_nuget():
    """The video player (file previews) builds with nuget.exe, which its CMake downloads into the
    build folder on the first build. A failed download (a network blip) leaves an empty file
    there, and every build after stops at "Integrity check for ...nuget.exe failed": CMake
    never downloads it again. So get it here: retried, checked against the plugin's own
    SHA-256, and replacing a bad copy."""
    plugin = APP / "windows" / "flutter" / "ephemeral" / ".plugin_symlinks" / "video_player_win"
    try:
        cmake = (plugin / "windows" / "CMakeLists.txt").read_text(encoding="utf-8")
    except OSError:
        return  # plugins not set up yet (flutter pub get): its CMake fetches it this time
    url = re.search(r"set\(NUGET_URL\s+(\S+)\)", cmake)
    want = re.search(r"set\(NUGET_SHA256\s+([0-9a-fA-F]{64})\)", cmake)
    if not (url and want) or shutil.which("nuget"):
        return  # it gets nuget some other way now, or uses the one on PATH
    want = want.group(1).lower()
    exe = APP / "build" / "windows" / "x64" / "nuget.exe"
    if exe.exists():
        if hashlib.sha256(exe.read_bytes()).hexdigest() == want:
            return
        exe.unlink()
    why = ""
    for attempt in range(3):
        if attempt:
            time.sleep(3 * attempt)
        try:
            with urllib.request.urlopen(url.group(1), timeout=60) as r:
                data = r.read()
        except (OSError, http.client.HTTPException) as e:
            why = str(e) or type(e).__name__
            continue
        if hashlib.sha256(data).hexdigest() != want:
            why = "it came through damaged"
            continue
        exe.parent.mkdir(parents=True, exist_ok=True)
        part = exe.with_suffix(".part")
        part.write_bytes(data)
        part.replace(exe)
        print(f"fetched {exe.name} for the video player")
        return
    sys.exit(f"\nCouldn't download nuget.exe, which the video player needs to build ({why}). "
             "Check this PC's internet connection, then run this again.")


def build_windows():
    target = DIST / "Ecosystem-Windows"
    old = DIST / "Ecosystem-Windows.old"
    shutil.rmtree(old, ignore_errors=True)  # left behind by an earlier build
    if old.exists():
        sys.exit(f"\nDelete {old} (left from an earlier build), then run this again.")
    if target.exists():  # find out now, not after the long build
        move_aside(target, old)
        old.rename(target)
    fetch_nuget()
    run(["flutter", "build", "windows", "--release"], cwd=APP)
    release = APP / "build" / "windows" / "x64" / "runner" / "Release"
    engine = build_engine()
    camera = build_softcam()
    if target.exists():
        move_aside(target, old)  # the app may have been started meanwhile
    shutil.copytree(release, target)
    shutil.copytree(engine, target / "engine")
    if camera:  # next to the engine, which registers and feeds it (engine/webcam.py)
        shutil.copy2(camera, target / "engine" / "softcam.dll")
        shutil.copy2(ROOT / "third_party" / "softcam" / "LICENSE", target / "engine" / "softcam-LICENSE.txt")
    adb_dir = find_adb_dir()
    if adb_dir:
        (target / "adb").mkdir(exist_ok=True)
        for f in ("adb.exe", "AdbWinApi.dll", "AdbWinUsbApi.dll"):
            if (adb_dir / f).exists():
                shutil.copy2(adb_dir / f, target / "adb" / f)
        print(f"bundled adb from {adb_dir}")
    else:
        print("adb not found: Wired (USB) mode will need Android platform-tools on the PC")
    shutil.rmtree(old, ignore_errors=True)
    zip_base = DIST / "Ecosystem-Windows-x64"
    shutil.make_archive(str(zip_base), "zip", target)
    print(f"\nWindows app: {target / 'Ecosystem.exe'}\nPortable zip: {zip_base}.zip")
    iscc = find_iscc()
    if iscc:
        run([str(iscc), f"/DAppVersion={app_version()}", str(ROOT / "installer.iss")])
        print(f"Installer: {DIST / 'Ecosystem-Setup.exe'}")
    else:
        print("(Install Inno Setup 6 to also get a setup .exe: https://jrsoftware.org/isinfo.php)")


def find_iscc() -> Path | None:
    """Inno Setup's compiler: on PATH, or where its installer puts it (for all users, or
    for the current user only, which is what a winget/per-user install does)."""
    found = shutil.which("ISCC")
    if found:
        return Path(found)
    for base in (os.environ.get("ProgramFiles(x86)"), os.environ.get("ProgramFiles"),
                 os.path.join(os.environ.get("LOCALAPPDATA", ""), "Programs")):
        if base and (Path(base) / "Inno Setup 6" / "ISCC.exe").exists():
            return Path(base) / "Inno Setup 6" / "ISCC.exe"
    return None


def app_version() -> str:
    """The app's version from pubspec.yaml (1.2.3+4 -> 1.2.3)."""
    for line in (APP / "pubspec.yaml").read_text(encoding="utf-8").splitlines():
        if line.startswith("version:"):
            return line.split(":", 1)[1].strip().split("+")[0]
    return "1.0.0"


def build_android():
    """One APK per CPU type: each carries only its own native libraries, so the
    phone APK is about a third of a universal one (same features)."""
    run(["flutter", "build", "apk", "--release", "--split-per-abi"], cwd=APP)
    out = APP / "build" / "app" / "outputs" / "flutter-apk"
    DIST.mkdir(exist_ok=True)
    names = {"arm64-v8a": "Ecosystem-Android.apk",          # practically every phone since ~2017
             "armeabi-v7a": "Ecosystem-Android-32bit.apk",   # very old phones
             "x86_64": "Ecosystem-Android-x86_64.apk"}       # emulators / Chromebooks
    for abi, name in names.items():
        src = out / f"app-{abi}-release.apk"
        if src.exists():
            shutil.copy2(src, DIST / name)
            print(f"{name:32s} {src.stat().st_size / 1e6:6.1f} MB")
    print(f"\nInstall {DIST / 'Ecosystem-Android.apk'} on your phone.")


if __name__ == "__main__":
    what = sys.argv[1] if len(sys.argv) > 1 else "all"
    DIST.mkdir(exist_ok=True)
    if what in ("windows", "all"):
        build_windows()
    if what in ("android", "all"):
        build_android()
