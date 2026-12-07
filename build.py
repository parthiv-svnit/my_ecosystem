"""Builds the Ecosystem apps.

    python build.py windows     ->  dist/Ecosystem-Windows/ (+ .zip, + installer if Inno Setup is present)
    python build.py android     ->  dist/Ecosystem-Android.apk (+ per-CPU APKs)
    python build.py all

Windows bundle = Flutter app + the PC engine (Python, frozen with PyInstaller)
+ adb (for Wired mode) copied from your Android SDK when available.
"""

import os
import shutil
import subprocess
import sys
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


def build_engine() -> Path:
    """Freezes engine/ into a windowless one-folder app (stdin/stdout talk to the app)."""
    run([sys.executable, "-m", "pip", "install", "-q", "-r", str(ROOT / "requirements.txt"), "pyinstaller"])
    run([
        sys.executable, "-m", "PyInstaller", "--noconfirm", "--clean", "--onedir", "--noconsole",
        "--name", "ecosystem-engine",
        "--distpath", str(WORK / "dist"), "--workpath", str(WORK / "work"), "--specpath", str(WORK),
        "--collect-all", "sdl2dll", "--collect-all", "windows_capture", "--collect-submodules", "av",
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


def build_windows():
    target = DIST / "Ecosystem-Windows"
    old = DIST / "Ecosystem-Windows.old"
    shutil.rmtree(old, ignore_errors=True)  # left behind by an earlier build
    if old.exists():
        sys.exit(f"\nDelete {old} (left from an earlier build), then run this again.")
    if target.exists():  # find out now, not after the long build
        move_aside(target, old)
        old.rename(target)
    run(["flutter", "build", "windows", "--release"], cwd=APP)
    release = APP / "build" / "windows" / "x64" / "runner" / "Release"
    engine = build_engine()
    if target.exists():
        move_aside(target, old)  # the app may have been started meanwhile
    shutil.copytree(release, target)
    shutil.copytree(engine, target / "engine")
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
    iscc = shutil.which("ISCC") or next((p for p in (
        Path(os.environ.get("ProgramFiles(x86)", "")) / "Inno Setup 6" / "ISCC.exe",
        Path(os.environ.get("ProgramFiles", "")) / "Inno Setup 6" / "ISCC.exe") if p.exists()), None)
    if iscc:
        run([str(iscc), str(ROOT / "installer.iss")])
    else:
        print("(Install Inno Setup 6 to also get a setup .exe: https://jrsoftware.org/isinfo.php)")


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
