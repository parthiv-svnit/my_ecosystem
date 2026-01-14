import socket
import pyautogui
import threading
import struct
import time
import io
import subprocess
import os
import shutil
import ctypes
from ctypes import wintypes
from mss import mss
from PIL import Image, ImageOps

# === SETTINGS ===
COMMAND_PORT = 5000
VIDEO_PORT = 5001
SENSITIVITY = 2.0 
FRAME_TIME = 1 / 144 # Target 144Hz

# Performance tweaks
pyautogui.PAUSE = 0
pyautogui.FAILSAFE = False

# Increase process priority
try:
    import psutil
    p = psutil.Process(os.getpid())
    p.nice(psutil.HIGH_PRIORITY_CLASS)
except:
    pass

# === WINDOWS API ===
user32 = ctypes.windll.user32
gdi32 = ctypes.windll.gdi32

class ICONINFO(ctypes.Structure):
    _fields_ = [('fIcon', wintypes.BOOL), ('xHotspot', wintypes.DWORD), ('yHotspot', wintypes.DWORD), ('hbmMask', wintypes.HBITMAP), ('hbmColor', wintypes.HBITMAP)]

class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [('biSize', wintypes.DWORD), ('biWidth', wintypes.LONG), ('biHeight', wintypes.LONG), ('biPlanes', wintypes.WORD), ('biBitCount', wintypes.WORD), ('biCompression', wintypes.DWORD), ('biSizeImage', wintypes.DWORD), ('biXPelsPerMeter', wintypes.LONG), ('biYPelsPerMeter', wintypes.LONG), ('biClrUsed', wintypes.DWORD), ('biClrImportant', wintypes.DWORD)]

class CURSORINFO(ctypes.Structure):
    _fields_ = [("cbSize", wintypes.DWORD), ("flags", wintypes.DWORD), ("hCursor", wintypes.HANDLE), ("ptScreenPos", wintypes.POINT)]

DIB_RGB_COLORS = 0

def add_high_contrast_outline(img):
    """
    Adds a white outline to transparent/black cursors (like I-Beam) 
    to make them visible on dark backgrounds.
    """
    try:
        # Create a mask of the opaque pixels
        if img.mode != 'RGBA':
            img = img.convert('RGBA')
        
        r, g, b, a = img.split()
        
        # Create a dilated version of the alpha channel to create a border effect
        alpha_data = list(a.getdata())
        width, height = img.size
        new_alpha = list(alpha_data)
        
        # Simple neighbor check to "grow" the opacity (Outline)
        for y in range(1, height-1):
            for x in range(1, width-1):
                idx = y * width + x
                if alpha_data[idx] == 0: # If transparent
                    # Check neighbors
                    if (alpha_data[idx - 1] > 0 or alpha_data[idx + 1] > 0 or 
                        alpha_data[idx - width] > 0 or alpha_data[idx + width] > 0):
                        new_alpha[idx] = 200 # Semi-transparent white border
                        
        # Create outline image
        outline = Image.new('RGBA', img.size, (255, 255, 255, 0))
        outline.putalpha(Image.frombytes('L', img.size, bytes(new_alpha)))
        
        # Composite original over outline
        final = Image.alpha_composite(outline, img)
        return final
    except:
        return img

def get_cursor_bitmap(hCursor):
    try:
        icon_info = ICONINFO()
        if not user32.GetIconInfo(hCursor, ctypes.byref(icon_info)): return None

        hdc = user32.GetDC(None)
        mem_dc = gdi32.CreateCompatibleDC(hdc)
        
        is_monochrome = not icon_info.hbmColor
        h_bitmap = icon_info.hbmColor if icon_info.hbmColor else icon_info.hbmMask

        bmp_header = BITMAPINFOHEADER()
        bmp_header.biSize = ctypes.sizeof(BITMAPINFOHEADER)
        gdi32.GetDIBits(mem_dc, h_bitmap, 0, 0, None, ctypes.byref(bmp_header), DIB_RGB_COLORS)

        width = bmp_header.biWidth
        height = abs(bmp_header.biHeight)
        bmp_header.biHeight = -height
        bmp_header.biPlanes = 1; bmp_header.biBitCount = 32; bmp_header.biCompression = 0
        
        buffer = ctypes.create_string_buffer(width * height * 4)
        gdi32.GetDIBits(mem_dc, h_bitmap, 0, height, buffer, ctypes.byref(bmp_header), DIB_RGB_COLORS)
        
        img = Image.frombytes("RGBA", (width, height), buffer, "raw", "BGRA")
        
        if is_monochrome:
            real_height = height // 2
            and_mask = img.crop((0, 0, width, real_height))
            xor_mask = img.crop((0, real_height, width, height))
            
            and_data = and_mask.getdata()
            xor_data = xor_mask.getdata()
            
            new_data = []
            for i in range(len(and_data)):
                # Logic to convert Monochrome I-Beam to High-Vis
                # Standard I-Beam: AND=0 (Opaque), XOR=0 (Black) -> Result Black
                # Inverted I-Beam: AND=0, XOR=1 (White) -> Result Inverted
                
                # We map "Inverted" or "White" pixels to White (255,255,255,255)
                # We map "Black" pixels to Black (0,0,0,255)
                # Transparent remains Transparent
                
                and_val = and_data[i][0]
                xor_val = xor_data[i]
                
                if and_val > 128: # Transparent
                    new_data.append((0,0,0,0))
                else:
                    if xor_val[0] > 128: # White/Invert -> White
                        new_data.append((255, 255, 255, 255))
                    else: # Black -> Black
                        new_data.append((0, 0, 0, 255))
            
            img = Image.new("RGBA", (width, real_height))
            img.putdata(new_data)
            # Add outline to ensure I-Beam is visible
            img = add_high_contrast_outline(img)
            
        user32.ReleaseDC(None, hdc); gdi32.DeleteDC(mem_dc)
        if icon_info.hbmColor: gdi32.DeleteObject(icon_info.hbmColor)
        if icon_info.hbmMask: gdi32.DeleteObject(icon_info.hbmMask)

        return img, (icon_info.xHotspot, icon_info.yHotspot)
    except:
        return None

# === ADB SETUP ===
def setup_adb_tunnel():
    adb_path = shutil.which("adb")
    if not adb_path: 
        local_app_data = os.environ.get('LOCALAPPDATA', '')
        if local_app_data:
            possible = os.path.join(local_app_data, "Android", "Sdk", "platform-tools", "adb.exe")
            if os.path.exists(possible): adb_path = possible
    
    if adb_path:
        # Run adb reverse silently
        try:
            subprocess.run([adb_path, "reverse", f"tcp:{COMMAND_PORT}", f"tcp:{COMMAND_PORT}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run([adb_path, "reverse", f"tcp:{VIDEO_PORT}", f"tcp:{VIDEO_PORT}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            print(f"[+] ADB Tunnel Established via {adb_path}")
        except Exception as e:
            print(f"[!] ADB setup failed: {e}")
    else:
        print("[!] ADB not found. Connect via Wi-Fi IP.")

# === SERVER LOGIC ===
def handle_command_client(client_socket):
    client_socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    try:
        while True:
            data = client_socket.recv(1024).decode('utf-8')
            if not data: break
            for cmd in data.split('\n'):
                if ':' not in cmd: continue
                parts = cmd.split(':')
                action = parts[0]
                if action == "MOVE":
                    c = parts[1].split(',')
                    pyautogui.moveRel(float(c[0])*SENSITIVITY, float(c[1])*SENSITIVITY)
                elif action == "CLICK": pyautogui.click(button=parts[1].lower())
                elif action == "SCROLL": pyautogui.scroll(int(float(parts[1])))
                elif action == "TYPE": pyautogui.write(parts[1])
    except: pass
    finally: client_socket.close()

def send_packet(sock, p_type, data):
    # Packet: [TYPE (1B)] + [LENGTH (4B)] + [DATA]
    # Types: 1=Video, 2=CursorIcon, 3=CursorPos
    header = struct.pack('>BI', p_type, len(data))
    sock.sendall(header + data)

def handle_video_client(client_socket):
    print(f"[+] Video Client Connected (Decoupled Cursor Mode)")
    
    last_cursor_handle = None
    
    with mss() as sct:
        monitor = sct.monitors[1]
        try:
            while True:
                start_time = time.time()
                
                # 1. Get Cursor Info
                info = CURSORINFO(); info.cbSize = ctypes.sizeof(CURSORINFO)
                has_cursor = user32.GetCursorInfo(ctypes.byref(info)) and info.flags != 0
                
                # 2. Handle Cursor Icon Change (Type 2)
                if has_cursor:
                    if info.hCursor != last_cursor_handle:
                        # Cursor Changed! Extract and Send
                        res = get_cursor_bitmap(info.hCursor)
                        if res:
                            img, (hotx, hoty) = res
                            
                            # Convert to PNG for client
                            buf = io.BytesIO()
                            img.save(buf, format="PNG")
                            png_bytes = buf.getvalue()
                            
                            # Send: HotspotX(2B), HotspotY(2B), PNGData
                            meta = struct.pack('>HH', hotx, hoty)
                            send_packet(client_socket, 2, meta + png_bytes)
                            last_cursor_handle = info.hCursor

                    # 3. Handle Cursor Position (Type 3) - ZERO LATENCY UPDATE
                    # Send absolute position relative to captured monitor
                    mx, my = info.ptScreenPos.x, info.ptScreenPos.y
                    rel_x = mx - monitor["left"]
                    rel_y = my - monitor["top"]
                    
                    # Ensure positive coordinates
                    rel_x = max(0, rel_x); rel_y = max(0, rel_y)
                    
                    # Normalize coordinates (0.0 to 1.0) to handle resolution differences on phone
                    norm_x = rel_x / monitor["width"]
                    norm_y = rel_y / monitor["height"]
                    
                    # Send as floats (4 bytes each)
                    pos_data = struct.pack('>ff', norm_x, norm_y)
                    send_packet(client_socket, 3, pos_data)

                # 4. Handle Video (Type 1)
                sct_img = sct.grab(monitor)
                img = Image.frombytes("RGB", sct_img.size, sct_img.bgra, "raw", "BGRX")
                
                # Resize for bandwidth
                if img.size[0] != 1920:
                    img = img.resize((1920, int(img.height * (1920/img.width))), Image.Resampling.NEAREST)

                buf = io.BytesIO()
                img.save(buf, format="JPEG", quality=70) # Lower quality slightly for speed
                send_packet(client_socket, 1, buf.getvalue())

                # Cap FPS
                elapsed = time.time() - start_time
                if elapsed < FRAME_TIME: time.sleep(FRAME_TIME - elapsed)
                    
        except Exception as e:
            print(f"[-] Video Error: {e}")
        finally:
            client_socket.close()

def start_server():
    setup_adb_tunnel()
    print(f"========================================")
    print(f" REMOTE DESKTOP SERVER RUNNING")
    print(f" Cmd Port: {COMMAND_PORT} | Video Port: {VIDEO_PORT}")
    print(f" Mode: Zero Latency Cursor")
    print(f"========================================")

    # Standard Command Server Loop
    def run_cmd():
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(('0.0.0.0', COMMAND_PORT))
            s.listen(5)
            while True:
                c, _ = s.accept()
                threading.Thread(target=handle_command_client, args=(c,), daemon=True).start()
        except OSError as e:
            print(f"[!] CMD Port Error: {e}. Is the server already running?")

    # Standard Video Server Loop
    def run_vid():
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(('0.0.0.0', VIDEO_PORT))
            s.listen(5)
            while True:
                c, _ = s.accept()
                threading.Thread(target=handle_video_client, args=(c,), daemon=True).start()
        except OSError as e:
            print(f"[!] VID Port Error: {e}. Is the server already running?")

    # Start threads using standard functions, not lambdas
    t1 = threading.Thread(target=run_cmd, daemon=True)
    t2 = threading.Thread(target=run_vid, daemon=True)
    
    t1.start()
    t2.start()
    
    # Keep main thread alive
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        print("Server stopping...")

if __name__ == '__main__':
    start_server()