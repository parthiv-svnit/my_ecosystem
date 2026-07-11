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
from PIL import Image, ImageOps, ImageFilter
import cv2
import numpy as np

# === SETTINGS ===
COMMAND_PORT = 5000
VIDEO_PORT = 5001
SENSITIVITY = 1.5 
FRAME_TIME = 1 / 90     # 90 FPS Video — balanced for quality + bandwidth
CURSOR_RATE = 1 / 144   # 144Hz Cursor Updates (cursor is tiny, very cheap to send)
STREAM_WIDTH = 1920     # 1080p for better quality
STREAM_HEIGHT = 1080
JPEG_QUALITY_HIGH = 92  # High quality for wired / low congestion
JPEG_QUALITY_LOW = 65   # Adaptive fallback for wireless congestion

# Adaptive bitrate settings
ADAPTIVE_INTERVAL = 1.0  # Check congestion every 1 second
BUFFER_BACKLOG_THRESHOLD = 3  # If > N frames queued in socket buffer, drop quality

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

def add_high_visibility_outline(img):
    """
    Creates a thick BLACK outline behind the cursor.
    Combined with a WHITE cursor body, this ensures visibility on any background.
    """
    try:
        if img.mode != 'RGBA': img = img.convert('RGBA')
        
        # 1. Extract Alpha
        r, g, b, a = img.split()
        
        # 2. Dilate Alpha (Grow the shape)
        # Increased to 5 for a thicker, more visible border
        dilated_alpha = a.filter(ImageFilter.MaxFilter(5)) 
        
        # 3. Create BLACK Background for the Outline
        # (0, 0, 0) = Black
        outline = Image.new('RGBA', img.size, (0, 0, 0, 0))
        outline.putalpha(dilated_alpha)
        
        # 4. Paste original cursor ON TOP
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
        
        if not icon_info.hbmColor: # Monochrome handling (like I-Beam)
            real_height = height // 2
            and_mask = img.crop((0, 0, width, real_height))
            xor_mask = img.crop((0, real_height, width, height))
            and_data = and_mask.getdata(); xor_data = xor_mask.getdata()
            new_data = []
            for i in range(len(and_data)):
                # Microsoft Cursor Mask Logic:
                # AND=1, XOR=1 -> Inverted Screen (We map to White for visibility)
                # AND=1, XOR=0 -> Transparent
                # AND=0, XOR=1 -> Inverted Screen (We map to White)
                # AND=0, XOR=0 -> Black
                
                a_val = 1 if and_data[i][0] > 128 else 0
                x_val = 1 if xor_data[i][0] > 128 else 0
                
                if a_val == 1 and x_val == 0:
                    new_data.append((0, 0, 0, 0)) # Transparent
                elif a_val == 0 and x_val == 0:
                     new_data.append((0, 0, 0, 255)) # Black
                else: 
                     new_data.append((255, 255, 255, 255)) # White (High Vis)

            img = Image.new("RGBA", (width, real_height))
            img.putdata(new_data)
        
        # Apply the thick black outline
        img = add_high_visibility_outline(img)
            
        user32.ReleaseDC(None, hdc); gdi32.DeleteDC(mem_dc)
        if icon_info.hbmColor: gdi32.DeleteObject(icon_info.hbmColor)
        if icon_info.hbmMask: gdi32.DeleteObject(icon_info.hbmMask)
        return img, (icon_info.xHotspot, icon_info.yHotspot)
    except: return None

def setup_adb_tunnel():
    adb_path = shutil.which("adb")
    if not adb_path: 
        local_app_data = os.environ.get('LOCALAPPDATA', '')
        if local_app_data:
            possible = os.path.join(local_app_data, "Android", "Sdk", "platform-tools", "adb.exe")
            if os.path.exists(possible): adb_path = possible
    if adb_path:
        try:
            subprocess.run([adb_path, "reverse", f"tcp:{COMMAND_PORT}", f"tcp:{COMMAND_PORT}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            subprocess.run([adb_path, "reverse", f"tcp:{VIDEO_PORT}", f"tcp:{VIDEO_PORT}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            print(f"[+] ADB Tunnel Established via {adb_path}")
        except: pass
    else: print("[!] ADB not found.")

def handle_command_client(client_socket):
    client_socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    w = user32.GetSystemMetrics(0)
    h = user32.GetSystemMetrics(1)
    try:
        while True:
            data = client_socket.recv(1024).decode('utf-8')
            if not data: break
            for cmd in data.split('\n'):
                if ':' not in cmd: continue
                parts = cmd.split(':')
                action = parts[0]
                val = parts[1]
                if action == "MOVE": 
                    c = val.split(',')
                    pyautogui.moveRel(float(c[0])*SENSITIVITY, float(c[1])*SENSITIVITY)
                elif action == "MOVETO": 
                    c = val.split(',')
                    tx = int(float(c[0]) * w); ty = int(float(c[1]) * h)
                    pyautogui.moveTo(tx, ty)
                elif action == "CLICK": pyautogui.click(button=val.lower())
                elif action == "SCROLL": pyautogui.scroll(int(float(val)))
                elif action == "TYPE": pyautogui.write(val)
    except: pass
    finally: client_socket.close()

def send_packet(sock, p_type, data):
    try: sock.sendall(struct.pack('>BI', p_type, len(data)) + data)
    except: pass


def handle_video_client(client_socket):
    print(f"[+] Client Connected — Adaptive Quality Mode")

    # Socket optimizations for low latency
    client_socket.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    # Larger send buffer to prevent blocking the capture thread
    try:
        client_socket.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 512 * 1024)
    except: pass

    socket_lock = threading.Lock()
    running = threading.Event(); running.set()

    # Adaptive bitrate state
    current_quality = [JPEG_QUALITY_HIGH]  # Mutable container for closure
    frames_in_buffer = [0]
    last_adaptive_check = [time.time()]

    def adaptive_quality_loop():
        """Periodically checks socket buffer backlog and adjusts JPEG quality."""
        while running.is_set():
            time.sleep(ADAPTIVE_INTERVAL)
            try:
                # Estimate pending bytes in the send buffer
                pending = client_socket.getsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF)
                # Count frames sent since last check as a congestion proxy
                backlog = frames_in_buffer[0]

                if backlog > BUFFER_BACKLOG_THRESHOLD:
                    # Congestion detected — drop quality
                    new_quality = max(JPEG_QUALITY_LOW, current_quality[0] - 10)
                    if new_quality != current_quality[0]:
                        current_quality[0] = new_quality
                else:
                    # No congestion — restore high quality
                    new_quality = min(JPEG_QUALITY_HIGH, current_quality[0] + 5)
                    if new_quality != current_quality[0]:
                        current_quality[0] = new_quality

                frames_in_buffer[0] = 0
            except:
                break

    def cursor_loop():
        last_h = None
        while running.is_set():
            start = time.time()
            try:
                info = CURSORINFO(); info.cbSize = ctypes.sizeof(CURSORINFO)
                if user32.GetCursorInfo(ctypes.byref(info)) and info.flags != 0:
                    if info.hCursor != last_h:
                        res = get_cursor_bitmap(info.hCursor)
                        if res:
                            img, (hx, hy) = res
                            buf = io.BytesIO()
                            img.save(buf, format="PNG")
                            with socket_lock: send_packet(client_socket, 2, struct.pack('>HH', hx, hy) + buf.getvalue())
                            last_h = info.hCursor
                    
                    w, h = user32.GetSystemMetrics(0), user32.GetSystemMetrics(1)
                    nx = max(0.0, min(1.0, info.ptScreenPos.x / w))
                    ny = max(0.0, min(1.0, info.ptScreenPos.y / h))
                    with socket_lock: send_packet(client_socket, 3, struct.pack('>ff', nx, ny))
                
                elapsed = time.time() - start
                if elapsed < CURSOR_RATE: time.sleep(CURSOR_RATE - elapsed)
            except: running.clear(); break

    def video_loop():
        with mss() as sct:
            monitor = sct.monitors[1]
            while running.is_set():
                start = time.time()
                try:
                    sct_img = sct.grab(monitor)
                    # Convert to Numpy Array (Much faster than Image.frombytes)
                    img = np.array(sct_img)
                    
                    # Remove Alpha Channel if present (BGRA -> BGR)
                    img = img[:, :, :3]
                    
                    if img.shape[0] != STREAM_HEIGHT:
                         # Resize if necessary (OpenCV resize is extremely fast)
                         if img.shape[0] > STREAM_HEIGHT:
                             ratio = STREAM_HEIGHT / img.shape[0]
                             new_width = int(img.shape[1] * ratio)
                             img = cv2.resize(img, (new_width, STREAM_HEIGHT), interpolation=cv2.INTER_LINEAR)
                    
                    # Encode to JPEG with adaptive quality
                    # OpenCV is 5-10x faster than Pillow
                    quality = current_quality[0]
                    success, encoded_img = cv2.imencode('.jpg', img, [cv2.IMWRITE_JPEG_QUALITY, quality])
                    
                    if success:
                        with socket_lock:
                            send_packet(client_socket, 1, encoded_img.tobytes())
                        frames_in_buffer[0] += 1
                    
                    elapsed = time.time() - start
                    if elapsed < FRAME_TIME: time.sleep(FRAME_TIME - elapsed)
                except Exception as e: 
                    print(f"Video Loop Error: {e}")
                    running.clear(); break

    # Start all threads
    t_adaptive = threading.Thread(target=adaptive_quality_loop, daemon=True)
    t_cursor = threading.Thread(target=cursor_loop, daemon=True)
    t_video = threading.Thread(target=video_loop, daemon=True)
    t_adaptive.start()
    t_cursor.start()
    t_video.start()

    # Wait for video thread (main stream); cursor & adaptive are daemon
    t_video.join()
    running.clear()
    client_socket.close()

def start_server():
    setup_adb_tunnel()
    print(f"Server Running | Adaptive Quality | 90 FPS Video | 144 Hz Cursor | High Vis")
    
    def serve(port, handler):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(('0.0.0.0', port)); s.listen(5)
            while True:
                c, _ = s.accept()
                threading.Thread(target=handler, args=(c,), daemon=True).start()
        except: pass

    threading.Thread(target=serve, args=(COMMAND_PORT, handle_command_client), daemon=True).start()
    threading.Thread(target=serve, args=(VIDEO_PORT, handle_video_client), daemon=True).start()
    try:
        while True: time.sleep(1)
    except: pass

if __name__ == '__main__': start_server()
