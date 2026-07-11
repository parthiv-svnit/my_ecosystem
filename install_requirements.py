import subprocess
import sys
import os

def install_libraries():
    print("--- AUTOMATIC LIBRARY INSTALLER ---")
    
    # Get the path of the Python that is currently running
    python_exe = sys.executable
    print(f"Using Python found at: {python_exe}")
    
    # List of required libraries
    packages = ["pyautogui", "mss", "pillow", "psutil", "opencv-python", "numpy"]
    
    print("\nStarting installation... (This may take a minute)\n")
    
    for package in packages:
        print(f"[+] Installing: {package}...")
        try:
            # We run pip as a module (-m pip) using the specific python executable
            # This works even if 'pip' is not in your System PATH
            subprocess.check_call([python_exe, "-m", "pip", "install", package])
            print(f"    -> Successfully installed {package}")
        except subprocess.CalledProcessError:
            print(f"    -> ERROR: Failed to install {package}")
            print("    -> Attempting to ensure pip is installed/upgraded...")
            try:
                subprocess.check_call([python_exe, "-m", "ensurepip", "--default-pip"])
                subprocess.check_call([python_exe, "-m", "pip", "install", "--upgrade", "pip"])
                subprocess.check_call([python_exe, "-m", "pip", "install", package])
                print(f"    -> Success on retry: {package}")
            except Exception as e:
                print(f"    -> FATAL: Could not install {package}. Error: {e}")

    print("\n================================================")
    print("Installation Complete!")
    print("You can now run: python pc_server.py")
    print("================================================")
    input("Press Enter to exit...")

if __name__ == "__main__":
    install_libraries()