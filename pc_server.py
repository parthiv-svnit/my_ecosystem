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

# === SETTINGS ===
COMMAND_PORT = 5000
VIDEO_PORT = 5001
SENSITIVITY = 1.5 
# TARGET: 60 FPS Video, 144Hz Cursor
FRAME_TIME = 1 / 60 
CURSOR_RATE = 1 / 144 

# Stream Resolution (720p ensures 60fps on WiFi)
STREAM_WIDTH = 1280
STREAM_HEIGHT = 720
JPEG_QUALITY = 60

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
    Robust Outline: Uses MaxFilter to dilate the alpha channel, creating
    a thick white border behind the original cursor.
    """
    try:
        if img.mode != 'RGBA': img = img.convert('RGBA')
        
        # 1. Extract Alpha
        r, g, b, a = img.split()
        
        # 2. Dilate Alpha (Grow the shape by 1-2 pixels)
        # 3x3 MaxFilter expands the shape by 1 pixel in all directions
        dilated_alpha = a.filter(ImageFilter.MaxFilter(3)) 
        
        # 3. Create White Background for the Outline
        outline = Image.new('RGBA', img.size, (255, 255, 255, 0))
        
        # 4. Apply dilated alpha to white image (making it a white silhouette)
        outline.putalpha(dilated_alpha)
        
        # 5. Paste original cursor ON TOP of white silhouette
        # This ensures the black I-beam stays black, but gets a white glowing border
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
        
        if not icon_info.hbmColor: # Monochrome handling
            real_height = height // 2
            and_mask = img.crop((0, 0, width, real_height))
            xor_mask = img.crop((0, real_height, width, height))
            and_data = and_mask.getdata(); xor_data = xor_mask.getdata()
            new_data = []
            for i in range(len(and_data)):
                if and_data[i][0] > 128: new_data.append((0,0,0,0)) # Transparent
                elif xor_data[i][0] > 128: new_data.append((255, 255, 255, 255)) # White
                else: new_data.append((0, 0, 0, 255)) # Black
            img = Image.new("RGBA", (width, real_height))
            img.putdata(new_data)
        
        # ALWAYS apply outline to ensure visibility
        img = add_high_contrast_outline(img)
            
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
                    tx = int(float(c[0]) * w)
                    ty = int(float(c[1]) * h)
                    pyautogui.moveTo(tx, ty)
                elif action == "CLICK": 
                    pyautogui.click(button=val.lower())
                elif action == "SCROLL": 
                    pyautogui.scroll(int(float(val)))
                elif action == "TYPE": 
                    pyautogui.write(val)
    except: pass
    finally: client_socket.close()

def send_packet(sock, p_type, data):
    try: sock.sendall(struct.pack('>BI', p_type, len(data)) + data)
    except: pass

def handle_video_client(client_socket):
    print(f"[+] Client Connected - High FPS Mode")
    socket_lock = threading.Lock()
    running = threading.Event(); running.set()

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
                    img = Image.frombytes("RGB", sct_img.size, sct_img.bgra, "raw", "BGRX")
                    
                    # Optimized Resize: Downscale to 720p for speed/bandwidth
                    if img.height != STREAM_HEIGHT:
                        ratio = STREAM_HEIGHT / img.height
                        new_width = int(img.width * ratio)
                        # NEAREST is fastest, BILINEAR is smoother. Using NEAREST for 60FPS.
                        img = img.resize((new_width, STREAM_HEIGHT), Image.Resampling.NEAREST)
                    
                    buf = io.BytesIO()
                    img.save(buf, format="JPEG", quality=JPEG_QUALITY, optimize=False)
                    with socket_lock: send_packet(client_socket, 1, buf.getvalue())
                    
                    elapsed = time.time() - start
                    if elapsed < FRAME_TIME: time.sleep(FRAME_TIME - elapsed)
                except: running.clear(); break

    t1 = threading.Thread(target=cursor_loop, daemon=True); t1.start()
    t2 = threading.Thread(target=video_loop, daemon=True); t2.start()
    t2.join(); t1.join(); client_socket.close()

def start_server():
    setup_adb_tunnel()
    print(f"Server Running | 60 FPS Video | 144Hz Cursor")
    
    def serve(port, handler):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            s.bind(('0.0.0.0', port)); s.listen(5)
            while True:
                c, _ = s.accept()
                threading.Thread(target=handler, args=(c,), daemon=True).start()
        except Exception as e: print(f"Port {port} error: {e}")

    threading.Thread(target=serve, args=(COMMAND_PORT, handle_command_client), daemon=True).start()
    threading.Thread(target=serve, args=(VIDEO_PORT, handle_video_client), daemon=True).start()
    try:
        while True: time.sleep(1)
    except: pass

if __name__ == '__main__': start_server()