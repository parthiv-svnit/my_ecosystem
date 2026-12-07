"""Development setup: installs the PC engine's Python packages with the Python
that runs this script (works even when `pip` is not on PATH).

End users don't need this - the Windows build (python build.py windows)
bundles the engine. Developers run the app with `flutter run -d windows`
inside my_ecosystem/; it starts `pythonw -m engine` from this folder.
"""

import os
import subprocess
import sys
from pathlib import Path


def main():
    print("--- Ecosystem PC engine: installing dependencies ---")
    print("Python:", sys.executable)
    try:
        subprocess.check_call([sys.executable, "-m", "pip", "--version"], stdout=subprocess.DEVNULL)
    except subprocess.CalledProcessError:
        subprocess.check_call([sys.executable, "-m", "ensurepip", "--default-pip"])
    req = Path(__file__).with_name("requirements.txt")
    code = subprocess.call([sys.executable, "-m", "pip", "install", "--upgrade", "-r", str(req)])
    print()
    print("Done." if code == 0 else "Some packages failed to install (see above).")
    if os.environ.get("PROMPT") is None and sys.stdin.isatty():
        input("Press Enter to exit...")


if __name__ == "__main__":
    main()
