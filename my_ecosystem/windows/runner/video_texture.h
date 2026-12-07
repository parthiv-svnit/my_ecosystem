#ifndef RUNNER_VIDEO_TEXTURE_H_
#define RUNNER_VIDEO_TEXTURE_H_

#include <winsock2.h>
#include <windows.h>
#include <d3d11.h>
#include <dxgi.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <wrl/client.h>

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <flutter/texture_registrar.h>

#include <atomic>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

class VideoPlugin;

// One remote screen: reads the H.264 stream from the node's local proxy,
// decodes it with Media Foundation (DXVA hardware when available) and shows it
// as a Flutter GPU texture: decoded frames never leave the GPU.
class VideoSession {
 public:
  VideoSession(VideoPlugin* plugin, int64_t id, std::string host, int port,
               std::string hello, bool bt709);
  ~VideoSession();

  int64_t id() const { return id_; }
  int64_t texture_id() const { return texture_id_; }
  void Start();
  void Stop();
  void SendLine(const std::string& line);

 private:
  struct Buffer {
    Microsoft::WRL::ComPtr<ID3D11Texture2D> tex;
    Microsoft::WRL::ComPtr<ID3D11VideoProcessorOutputView> view;
    HANDLE shared = nullptr;
  };

  void Run();
  bool Connect();
  bool ReadExact(uint8_t* buf, size_t n);
  bool ReadLine(std::string* out);
  void Emit(const char* event, flutter::EncodableMap extra = {});
  void Fail(const std::string& message);

  bool InitDecoder(UINT w, UINT h, bool use_d3d);
  void ReleaseDecoder();
  bool SetOutputType();
  void Decode(const uint8_t* data, size_t len);
  bool Drain();
  void OnFrame(IMFSample* sample);
  bool Upload(const uint8_t* data, LONG pitch);
  bool Present(ID3D11Texture2D* nv12, UINT slice);
  bool EnsureProcessor();
  bool EnsureBuffers(UINT w, UINT h);
  const FlutterDesktopGpuSurfaceDescriptor* Obtain(size_t w, size_t h);

  VideoPlugin* plugin_;
  int64_t id_;
  std::string host_;
  int port_;
  std::string hello_;
  bool bt709_;

  SOCKET sock_ = INVALID_SOCKET;
  std::mutex send_mutex_;
  std::thread thread_;
  std::atomic<bool> running_{false};

  std::unique_ptr<flutter::TextureVariant> texture_;
  int64_t texture_id_ = -1;

  // Flutter side of the texture (raster thread) and the writer (session thread).
  std::mutex buf_mutex_;
  Buffer buffers_[3];
  int latest_ = -1;
  int in_use_ = -1;
  UINT tex_w_ = 0, tex_h_ = 0;
  FlutterDesktopGpuSurfaceDescriptor desc_ = {};

  // Media Foundation decoder
  Microsoft::WRL::ComPtr<IMFTransform> mft_;
  bool d3d_mode_ = false;
  bool provides_samples_ = false;
  DWORD out_size_ = 0;
  UINT coded_w_ = 0, coded_h_ = 0;
  UINT video_w_ = 0, video_h_ = 0;  // visible size, from the host's config
  bool matrix_709_ = false;
  LONGLONG pts_ = 0;
  bool need_key_ = true;
  int failures_ = 0;

  // NV12 -> BGRA on the GPU
  Microsoft::WRL::ComPtr<ID3D11VideoDevice> vdev_;
  Microsoft::WRL::ComPtr<ID3D11VideoContext> vctx_;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessorEnumerator> venum_;
  Microsoft::WRL::ComPtr<ID3D11VideoProcessor> vproc_;
  UINT vp_in_w_ = 0, vp_in_h_ = 0, vp_out_w_ = 0, vp_out_h_ = 0;
  std::map<std::pair<ID3D11Texture2D*, UINT>,
           Microsoft::WRL::ComPtr<ID3D11VideoProcessorInputView>>
      in_views_;
  Microsoft::WRL::ComPtr<ID3D11Texture2D> upload_;
  Microsoft::WRL::ComPtr<ID3D11Query> query_;

  // stats
  int64_t frames_ = 0;
  int rendered_ = 0;
  int64_t bytes_ = 0;
  ULONGLONG stat_start_ = 0;
};

// "ecosystem/video": remote screens decoded in hardware into Flutter textures.
class VideoPlugin {
 public:
  static constexpr UINT kEventMessage = WM_APP + 0x51;

  VideoPlugin(flutter::BinaryMessenger* messenger,
              flutter::TextureRegistrar* textures, IDXGIAdapter* adapter,
              HWND window);
  ~VideoPlugin();

  // Platform thread: deliver queued session events to Dart.
  void DispatchEvents();

  // Any thread.
  void PostEvent(flutter::EncodableMap event);
  flutter::TextureRegistrar* textures() { return textures_; }
  ID3D11Device* device() { return device_.Get(); }
  ID3D11DeviceContext* context() { return context_.Get(); }
  IMFDXGIDeviceManager* device_manager() { return manager_.Get(); }
  std::mutex& gpu_mutex() { return gpu_mutex_; }

 private:
  void HandleMethod(const flutter::MethodCall<flutter::EncodableValue>& call,
                    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  bool InitDevice(IDXGIAdapter* adapter);
  void CloseSession(int64_t id);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  flutter::TextureRegistrar* textures_;
  HWND window_;
  Microsoft::WRL::ComPtr<ID3D11Device> device_;
  Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
  Microsoft::WRL::ComPtr<IMFDXGIDeviceManager> manager_;
  UINT manager_token_ = 0;
  std::mutex gpu_mutex_;
  std::mutex events_mutex_;
  std::deque<flutter::EncodableMap> events_;
  std::map<int64_t, std::unique_ptr<VideoSession>> sessions_;
  int64_t next_id_ = 1;
  bool mf_started_ = false;
};

// "ecosystem/cursor": shows the remote PC's real cursor shape over its video
// as a native Windows cursor (moves at the OS rate, no rendering delay).
class CursorPlugin {
 public:
  CursorPlugin(flutter::BinaryMessenger* messenger, HWND view);
  ~CursorPlugin();

 private:
  static LRESULT CALLBACK SubclassProc(HWND hwnd, UINT msg, WPARAM wparam,
                                       LPARAM lparam, UINT_PTR id,
                                       DWORD_PTR data);
  void HandleMethod(const flutter::MethodCall<flutter::EncodableValue>& call,
                    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
  HCURSOR FromPng(const std::vector<uint8_t>& png, int hx, int hy);
  void Apply();

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND view_;
  std::map<int64_t, HCURSOR> cursors_;
  bool active_ = false;
  HCURSOR current_ = nullptr;
};

#endif  // RUNNER_VIDEO_TEXTURE_H_
