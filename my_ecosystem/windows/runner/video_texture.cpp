// Remote screens inside the Ecosystem window.
//
// Each session connects to the app's local node proxy (plain TCP on
// 127.0.0.1, token-protected; the node does TLS + pairing), reads the
// host's H.264 stream ([type u8][len u32 BE][payload]), decodes it with the
// Media Foundation H.264 decoder in low-latency mode on the same GPU Flutter
// renders with (DXVA), converts NV12 -> BGRA with the D3D11 video processor
// and hands the result to Flutter as a shared GPU texture. Every frame is
// acknowledged ("ACK n") so the host never queues frames on a slow link.

#include <winsock2.h>
#include <ws2tcpip.h>

#include "video_texture.h"

#include <strmif.h>
#include <codecapi.h>
#include <commctrl.h>
#include <d3d10.h>
#include <mferror.h>
#include <wincodec.h>

#include <algorithm>
#include <cstring>
#include <vector>

using Microsoft::WRL::ComPtr;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

// Defined here so no extra import libraries are needed.
const GUID kCodecApiLowLatency = {0x9c27891a, 0xed7a, 0x40e1, {0x88, 0xe8, 0xb2, 0x27, 0x27, 0xa0, 0x24, 0xee}};
const CLSID kMsH264Decoder = {0x62CE7E72, 0x4C71, 0x4d20, {0xB1, 0x5D, 0x45, 0x28, 0x31, 0xA8, 0x7D, 0x9D}};

constexpr uint8_t kPacketConfig = 0;
constexpr uint8_t kPacketH264 = 4;

int JsonInt(const std::string& json, const char* key) {
  std::string k = std::string("\"") + key + "\"";
  size_t p = json.find(k);
  if (p == std::string::npos) return -1;
  p = json.find(':', p + k.size());
  if (p == std::string::npos) return -1;
  ++p;
  while (p < json.size() && (json[p] == ' ' || json[p] == '\t')) ++p;
  int v = 0;
  bool any = false;
  while (p < json.size() && json[p] >= '0' && json[p] <= '9') {
    v = v * 10 + (json[p] - '0');
    ++p;
    any = true;
  }
  return any ? v : -1;
}

// True if the access unit carries an SPS (decoding can start there).
bool HasSps(const uint8_t* d, size_t n) {
  for (size_t i = 0; i + 3 < n && i < 512; ++i) {
    if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1) {
      if ((d[i + 3] & 0x1f) == 7) return true;
      i += 2;
    }
  }
  return false;
}

const EncodableValue* Arg(const EncodableMap& m, const char* key) {
  auto it = m.find(EncodableValue(key));
  return it == m.end() ? nullptr : &it->second;
}

int64_t ArgInt(const EncodableMap& m, const char* key, int64_t fallback = 0) {
  const EncodableValue* v = Arg(m, key);
  if (!v) return fallback;
  if (auto i = std::get_if<int32_t>(v)) return *i;
  if (auto l = std::get_if<int64_t>(v)) return *l;
  if (auto b = std::get_if<bool>(v)) return *b ? 1 : 0;
  return fallback;
}

std::string ArgString(const EncodableMap& m, const char* key) {
  const EncodableValue* v = Arg(m, key);
  if (!v) return std::string();
  if (auto s = std::get_if<std::string>(v)) return *s;
  return std::string();
}

}  // namespace

// ============================================================== session ==

VideoSession::VideoSession(VideoPlugin* plugin, int64_t id, std::string host, int port,
                           std::string hello, bool bt709)
    : plugin_(plugin), id_(id), host_(std::move(host)), port_(port), hello_(std::move(hello)),
      bt709_(bt709), matrix_709_(bt709) {
  texture_ = std::make_unique<flutter::TextureVariant>(flutter::GpuSurfaceTexture(
      kFlutterDesktopGpuSurfaceTypeDxgiSharedHandle,
      [this](size_t w, size_t h) -> const FlutterDesktopGpuSurfaceDescriptor* { return Obtain(w, h); }));
  texture_id_ = plugin_->textures()->RegisterTexture(texture_.get());
}

VideoSession::~VideoSession() {
  Stop();
  for (auto& b : buffers_) {
    b.view.Reset();
    b.tex.Reset();
  }
}

void VideoSession::Start() {
  running_ = true;
  thread_ = std::thread([this] { Run(); });
}

void VideoSession::Stop() {
  running_ = false;
  {
    std::lock_guard<std::mutex> lock(send_mutex_);
    if (sock_ != INVALID_SOCKET) {
      shutdown(sock_, SD_BOTH);
      closesocket(sock_);
      sock_ = INVALID_SOCKET;
    }
  }
  if (thread_.joinable()) thread_.join();
}

void VideoSession::SendLine(const std::string& line) {
  std::lock_guard<std::mutex> lock(send_mutex_);
  if (sock_ == INVALID_SOCKET) return;
  std::string s = line + "\n";
  send(sock_, s.data(), static_cast<int>(s.size()), 0);
}

void VideoSession::Emit(const char* event, EncodableMap extra) {
  extra[EncodableValue("id")] = EncodableValue(id_);
  extra[EncodableValue("event")] = EncodableValue(event);
  plugin_->PostEvent(std::move(extra));
}

void VideoSession::Fail(const std::string& message) {
  if (running_) Emit("error", {{EncodableValue("message"), EncodableValue(message)}});
}

bool VideoSession::Connect() {
  addrinfo hints = {};
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  addrinfo* res = nullptr;
  if (getaddrinfo(host_.c_str(), std::to_string(port_).c_str(), &hints, &res) != 0 || !res) return false;
  SOCKET s = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
  if (s == INVALID_SOCKET) {
    freeaddrinfo(res);
    return false;
  }
  BOOL nodelay = TRUE;
  setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&nodelay), sizeof(nodelay));
  int rcv = 1 << 20;
  setsockopt(s, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char*>(&rcv), sizeof(rcv));
  int ok = connect(s, res->ai_addr, static_cast<int>(res->ai_addrlen));
  freeaddrinfo(res);
  if (ok != 0) {
    closesocket(s);
    return false;
  }
  std::lock_guard<std::mutex> lock(send_mutex_);
  if (!running_) {
    closesocket(s);
    return false;
  }
  sock_ = s;
  return true;
}

bool VideoSession::ReadExact(uint8_t* buf, size_t n) {
  size_t got = 0;
  while (got < n) {
    int r = recv(sock_, reinterpret_cast<char*>(buf + got), static_cast<int>(std::min<size_t>(n - got, 1 << 20)), 0);
    if (r <= 0) return false;
    got += r;
  }
  return true;
}

bool VideoSession::ReadLine(std::string* out) {
  out->clear();
  char c;
  while (out->size() < 65536) {
    int r = recv(sock_, &c, 1, 0);
    if (r <= 0) return false;
    if (c == '\n') {
      if (!out->empty() && out->back() == '\r') out->pop_back();
      return true;
    }
    out->push_back(c);
  }
  return false;
}

void VideoSession::Run() {
  CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  if (!Connect()) {
    Fail("ERR unreachable");
    CoUninitialize();
    return;
  }
  SendLine("HELLO " + hello_);
  std::string line;
  if (!ReadLine(&line)) {
    Fail("Connection closed");
    CoUninitialize();
    return;
  }
  if (line.rfind("OK", 0) != 0) {
    Fail(line);
    CoUninitialize();
    return;
  }
  Emit("hello", {{EncodableValue("info"), EncodableValue(line.size() > 3 ? line.substr(3) : "{}")}});
  int w = JsonInt(line, "width"), h = JsonInt(line, "height");
  if (w > 0 && h > 0) {
    video_w_ = w;
    video_h_ = h;
  }
  SendLine("KEYFRAME");
  stat_start_ = GetTickCount64();
  std::vector<uint8_t> buf(1 << 20);
  while (running_) {
    uint8_t hdr[5];
    if (!ReadExact(hdr, 5)) break;
    uint32_t len = (uint32_t(hdr[1]) << 24) | (uint32_t(hdr[2]) << 16) | (uint32_t(hdr[3]) << 8) | hdr[4];
    if (len > (64u << 20)) break;
    if (buf.size() < len) buf.resize(len + len / 2);
    if (len && !ReadExact(buf.data(), len)) break;
    if (hdr[0] == kPacketConfig) {
      std::string json(reinterpret_cast<char*>(buf.data()), len);
      int cw = JsonInt(json, "width"), ch = JsonInt(json, "height");
      if (cw > 0 && ch > 0 && (UINT(cw) != video_w_ || UINT(ch) != video_h_)) {
        video_w_ = cw;
        video_h_ = ch;
        need_key_ = true;  // new geometry: restart cleanly from the next keyframe
        ReleaseDecoder();
      }
      Emit("config", {{EncodableValue("json"), EncodableValue(json)}});
    } else if (hdr[0] == kPacketH264) {
      bytes_ += len;
      Decode(buf.data(), len);
      ++frames_;
      SendLine("ACK " + std::to_string(frames_));
    }
    ULONGLONG now = GetTickCount64();
    if (now - stat_start_ >= 1000) {
      double secs = (now - stat_start_) / 1000.0;
      Emit("stats", {{EncodableValue("fps"), EncodableValue(rendered_ / secs)},
                     {EncodableValue("kbps"), EncodableValue(bytes_ * 8 / 1000.0 / secs)}});
      rendered_ = 0;
      bytes_ = 0;
      stat_start_ = now;
    }
  }
  if (running_) Emit("closed");
  ReleaseDecoder();
  CoUninitialize();
}

// ============================================================== decoder ==

bool VideoSession::InitDecoder(UINT w, UINT h, bool use_d3d) {
  ReleaseDecoder();
  if (FAILED(CoCreateInstance(kMsH264Decoder, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&mft_)))) {
    Fail("decoder: the Windows H.264 decoder is missing (Windows N: install the Media Feature Pack)");
    return false;
  }
  ComPtr<IMFAttributes> attrs;
  d3d_mode_ = false;
  if (SUCCEEDED(mft_->GetAttributes(&attrs)) && attrs) {
    attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
    UINT32 aware = 0;
    attrs->GetUINT32(MF_SA_D3D11_AWARE, &aware);
    if (use_d3d && aware && plugin_->device_manager()) {
      d3d_mode_ = SUCCEEDED(mft_->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER,
                                                 reinterpret_cast<ULONG_PTR>(plugin_->device_manager())));
    }
  }
  ComPtr<ICodecAPI> api;
  if (SUCCEEDED(mft_.As(&api))) {
    VARIANT v;
    VariantInit(&v);
    v.vt = VT_UI4;
    v.ulVal = TRUE;
    api->SetValue(&kCodecApiLowLatency, &v);  // output each frame as soon as it is decoded
  }
  ComPtr<IMFMediaType> in;
  MFCreateMediaType(&in);
  in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
  MFSetAttributeSize(in.Get(), MF_MT_FRAME_SIZE, w, h);
  MFSetAttributeRatio(in.Get(), MF_MT_FRAME_RATE, 60, 1);
  in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
  if (FAILED(mft_->SetInputType(0, in.Get(), 0)) || !SetOutputType()) {
    mft_.Reset();
    if (use_d3d) return InitDecoder(w, h, false);  // some drivers: software decoding still works
    Fail("decoder: H.264 input not accepted");
    return false;
  }
  mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
  mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
  Emit("decoder", {{EncodableValue("name"),
                    EncodableValue(d3d_mode_ ? "Media Foundation (GPU)" : "Media Foundation (CPU)")},
                   {EncodableValue("low_latency"), EncodableValue(true)}});
  return true;
}

void VideoSession::ReleaseDecoder() {
  if (mft_) {
    mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
    mft_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
    if (d3d_mode_) mft_->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, 0);
  }
  mft_.Reset();
  std::lock_guard<std::mutex> gpu(plugin_->gpu_mutex());
  in_views_.clear();
  upload_.Reset();
}

bool VideoSession::SetOutputType() {
  for (DWORD i = 0;; ++i) {
    ComPtr<IMFMediaType> t;
    if (FAILED(mft_->GetOutputAvailableType(0, i, &t))) return false;
    GUID sub = {};
    t->GetGUID(MF_MT_SUBTYPE, &sub);
    if (sub != MFVideoFormat_NV12) continue;
    if (FAILED(mft_->SetOutputType(0, t.Get(), 0))) continue;
    UINT32 cw = 0, ch = 0;
    MFGetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, &cw, &ch);
    coded_w_ = cw;
    coded_h_ = ch;
    UINT32 matrix = 0;
    if (SUCCEEDED(t->GetUINT32(MF_MT_YUV_MATRIX, &matrix)) && matrix != MFVideoTransferMatrix_Unknown) {
      matrix_709_ = matrix == MFVideoTransferMatrix_BT709;
    } else {
      matrix_709_ = bt709_;
    }
    MFT_OUTPUT_STREAM_INFO info = {};
    mft_->GetOutputStreamInfo(0, &info);
    provides_samples_ = (info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) != 0;
    out_size_ = info.cbSize;
    std::lock_guard<std::mutex> gpu(plugin_->gpu_mutex());
    in_views_.clear();
    return true;
  }
}

void VideoSession::Decode(const uint8_t* data, size_t len) {
  if (need_key_) {
    if (!HasSps(data, len)) {
      if (frames_ % 30 == 0) SendLine("KEYFRAME");
      return;
    }
    need_key_ = false;
  }
  if (!mft_ && !InitDecoder(video_w_ ? video_w_ : 1920, video_h_ ? video_h_ : 1080, true)) {
    need_key_ = true;
    return;
  }
  ComPtr<IMFSample> sample;
  ComPtr<IMFMediaBuffer> mb;
  if (FAILED(MFCreateSample(&sample)) || FAILED(MFCreateMemoryBuffer(static_cast<DWORD>(len), &mb))) return;
  BYTE* p = nullptr;
  mb->Lock(&p, nullptr, nullptr);
  memcpy(p, data, len);
  mb->Unlock();
  mb->SetCurrentLength(static_cast<DWORD>(len));
  sample->AddBuffer(mb.Get());
  sample->SetSampleTime(pts_);
  sample->SetSampleDuration(166666);
  pts_ += 166666;
  HRESULT hr = mft_->ProcessInput(0, sample.Get(), 0);
  if (hr == MF_E_NOTACCEPTING) {
    Drain();
    hr = mft_->ProcessInput(0, sample.Get(), 0);
  }
  if (FAILED(hr)) {
    if (++failures_ > 5) {  // decoder wedged: start over from a keyframe
      failures_ = 0;
      ReleaseDecoder();
      need_key_ = true;
      SendLine("KEYFRAME");
    }
    return;
  }
  failures_ = 0;
  if (!Drain()) {
    ReleaseDecoder();
    need_key_ = true;
    SendLine("KEYFRAME");
  }
}

bool VideoSession::Drain() {
  for (int guard = 0; guard < 16; ++guard) {
    MFT_OUTPUT_DATA_BUFFER out = {};
    out.dwStreamID = 0;
    ComPtr<IMFSample> own;
    if (!provides_samples_) {
      ComPtr<IMFMediaBuffer> b;
      if (FAILED(MFCreateSample(&own)) ||
          FAILED(MFCreateMemoryBuffer(std::max<DWORD>(out_size_, coded_w_ * coded_h_ * 3 / 2), &b))) {
        return false;
      }
      own->AddBuffer(b.Get());
      out.pSample = own.Get();
    }
    DWORD status = 0;
    HRESULT hr = mft_->ProcessOutput(0, 1, &out, &status);
    if (out.pEvents) out.pEvents->Release();
    if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) return true;
    if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
      if (provides_samples_ && out.pSample) out.pSample->Release();
      if (!SetOutputType()) return false;
      continue;
    }
    if (FAILED(hr)) return false;
    ComPtr<IMFSample> got;
    if (provides_samples_) {
      got.Attach(out.pSample);
    } else {
      got = own;
    }
    if (got) OnFrame(got.Get());
  }
  return true;
}

void VideoSession::OnFrame(IMFSample* sample) {
  ComPtr<IMFMediaBuffer> mb;
  if (FAILED(sample->GetBufferByIndex(0, &mb))) return;
  ComPtr<IMFDXGIBuffer> dxgi;
  if (SUCCEEDED(mb.As(&dxgi))) {
    ComPtr<ID3D11Texture2D> tex;
    UINT slice = 0;
    if (SUCCEEDED(dxgi->GetResource(IID_PPV_ARGS(&tex))) && SUCCEEDED(dxgi->GetSubresourceIndex(&slice))) {
      Present(tex.Get(), slice);
    }
    return;
  }
  ComPtr<IMF2DBuffer> b2;
  BYTE* p = nullptr;
  LONG pitch = 0;
  if (SUCCEEDED(mb.As(&b2)) && SUCCEEDED(b2->Lock2D(&p, &pitch))) {
    bool ok = Upload(p, pitch);
    b2->Unlock2D();
    if (ok) Present(upload_.Get(), 0);
    return;
  }
  DWORD len = 0;
  if (SUCCEEDED(mb->Lock(&p, nullptr, &len))) {
    bool ok = Upload(p, static_cast<LONG>(coded_w_));
    mb->Unlock();
    if (ok) Present(upload_.Get(), 0);
  }
}

bool VideoSession::Upload(const uint8_t* data, LONG pitch) {
  std::lock_guard<std::mutex> gpu(plugin_->gpu_mutex());
  D3D11_TEXTURE2D_DESC have = {};
  if (upload_) upload_->GetDesc(&have);
  if (!upload_ || have.Width != coded_w_ || have.Height != coded_h_) {
    upload_.Reset();
    D3D11_TEXTURE2D_DESC td = {};
    td.Width = coded_w_;
    td.Height = coded_h_;
    td.MipLevels = 1;
    td.ArraySize = 1;
    td.Format = DXGI_FORMAT_NV12;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_DEFAULT;
    td.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(plugin_->device()->CreateTexture2D(&td, nullptr, &upload_))) return false;
    in_views_.clear();
  }
  plugin_->context()->UpdateSubresource(upload_.Get(), 0, nullptr, data, pitch, pitch * coded_h_);
  return true;
}

// ================================================================= GPU ==

bool VideoSession::EnsureProcessor() {
  UINT in_w = coded_w_, in_h = coded_h_;
  if (!in_w || !in_h) return false;
  UINT out_w = video_w_ ? std::min(video_w_, in_w) : in_w;
  UINT out_h = video_h_ ? std::min(video_h_, in_h) : in_h;
  out_w &= ~1u;
  out_h &= ~1u;
  if (vproc_ && in_w == vp_in_w_ && in_h == vp_in_h_ && out_w == vp_out_w_ && out_h == vp_out_h_) return true;
  if (!vdev_) {
    if (FAILED(plugin_->device()->QueryInterface(IID_PPV_ARGS(&vdev_))) ||
        FAILED(plugin_->context()->QueryInterface(IID_PPV_ARGS(&vctx_)))) {
      return false;
    }
  }
  vproc_.Reset();
  venum_.Reset();
  in_views_.clear();
  for (auto& b : buffers_) b.view.Reset();
  D3D11_VIDEO_PROCESSOR_CONTENT_DESC cd = {};
  cd.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
  cd.InputWidth = in_w;
  cd.InputHeight = in_h;
  cd.OutputWidth = out_w;
  cd.OutputHeight = out_h;
  cd.InputFrameRate = {60, 1};
  cd.OutputFrameRate = {60, 1};
  cd.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;
  if (FAILED(vdev_->CreateVideoProcessorEnumerator(&cd, &venum_)) ||
      FAILED(vdev_->CreateVideoProcessor(venum_.Get(), 0, &vproc_))) {
    vproc_.Reset();
    return false;
  }
  D3D11_VIDEO_PROCESSOR_COLOR_SPACE in_cs = {};
  in_cs.YCbCr_Matrix = matrix_709_ ? 1 : 0;
  in_cs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
  vctx_->VideoProcessorSetStreamColorSpace(vproc_.Get(), 0, &in_cs);
  D3D11_VIDEO_PROCESSOR_COLOR_SPACE out_cs = {};
  out_cs.RGB_Range = 0;
  out_cs.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
  vctx_->VideoProcessorSetOutputColorSpace(vproc_.Get(), &out_cs);
  vctx_->VideoProcessorSetStreamFrameFormat(vproc_.Get(), 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
  vctx_->VideoProcessorSetStreamAutoProcessingMode(vproc_.Get(), 0, FALSE);
  if (!query_) {
    D3D11_QUERY_DESC qd = {D3D11_QUERY_EVENT, 0};
    plugin_->device()->CreateQuery(&qd, &query_);
  }
  vp_in_w_ = in_w;
  vp_in_h_ = in_h;
  vp_out_w_ = out_w;
  vp_out_h_ = out_h;
  return true;
}

bool VideoSession::EnsureBuffers(UINT w, UINT h) {
  if (tex_w_ != w || tex_h_ != h) {
    std::lock_guard<std::mutex> lock(buf_mutex_);
    latest_ = -1;
    in_use_ = -1;
    for (auto& b : buffers_) {
      b.view.Reset();
      b.tex.Reset();
      b.shared = nullptr;
    }
    tex_w_ = w;
    tex_h_ = h;
  }
  for (auto& b : buffers_) {
    if (!b.tex) {
      D3D11_TEXTURE2D_DESC td = {};
      td.Width = w;
      td.Height = h;
      td.MipLevels = 1;
      td.ArraySize = 1;
      td.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
      td.SampleDesc.Count = 1;
      td.Usage = D3D11_USAGE_DEFAULT;
      td.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
      td.MiscFlags = D3D11_RESOURCE_MISC_SHARED;
      ComPtr<ID3D11Texture2D> tex;
      if (FAILED(plugin_->device()->CreateTexture2D(&td, nullptr, &tex))) return false;
      ComPtr<IDXGIResource> res;
      HANDLE shared = nullptr;
      if (FAILED(tex.As(&res)) || FAILED(res->GetSharedHandle(&shared))) return false;
      std::lock_guard<std::mutex> lock(buf_mutex_);
      b.tex = tex;
      b.shared = shared;
    }
    if (!b.view) {
      D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC od = {};
      od.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
      if (FAILED(vdev_->CreateVideoProcessorOutputView(b.tex.Get(), venum_.Get(), &od, &b.view))) return false;
    }
  }
  return true;
}

bool VideoSession::Present(ID3D11Texture2D* nv12, UINT slice) {
  std::lock_guard<std::mutex> gpu(plugin_->gpu_mutex());
  if (!EnsureProcessor()) return false;
  if (!EnsureBuffers(vp_out_w_, vp_out_h_)) return false;
  int target = 0;
  {
    std::lock_guard<std::mutex> lock(buf_mutex_);
    while (target == latest_ || target == in_use_) ++target;
  }
  auto key = std::make_pair(nv12, slice);
  auto it = in_views_.find(key);
  if (it == in_views_.end()) {
    if (in_views_.size() > 48) in_views_.clear();
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC id = {};
    id.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    id.Texture2D.ArraySlice = slice;
    ComPtr<ID3D11VideoProcessorInputView> view;
    if (FAILED(vdev_->CreateVideoProcessorInputView(nv12, venum_.Get(), &id, &view))) return false;
    it = in_views_.emplace(key, view).first;
  }
  RECT rect = {0, 0, static_cast<LONG>(vp_out_w_), static_cast<LONG>(vp_out_h_)};
  vctx_->VideoProcessorSetStreamSourceRect(vproc_.Get(), 0, TRUE, &rect);
  vctx_->VideoProcessorSetStreamDestRect(vproc_.Get(), 0, TRUE, &rect);
  vctx_->VideoProcessorSetOutputTargetRect(vproc_.Get(), TRUE, &rect);
  D3D11_VIDEO_PROCESSOR_STREAM stream = {};
  stream.Enable = TRUE;
  stream.pInputSurface = it->second.Get();
  if (FAILED(vctx_->VideoProcessorBlt(vproc_.Get(), buffers_[target].view.Get(), 0, 1, &stream))) return false;
  // Flutter samples this texture from its own device: make sure the GPU finished writing it.
  if (query_) {
    plugin_->context()->End(query_.Get());
    plugin_->context()->Flush();
    for (int spin = 0; spin < 200000 && running_; ++spin) {
      if (plugin_->context()->GetData(query_.Get(), nullptr, 0, 0) != S_FALSE) break;
      std::this_thread::yield();
    }
  } else {
    plugin_->context()->Flush();
  }
  {
    std::lock_guard<std::mutex> lock(buf_mutex_);
    latest_ = target;
  }
  plugin_->textures()->MarkTextureFrameAvailable(texture_id_);
  ++rendered_;
  return true;
}

const FlutterDesktopGpuSurfaceDescriptor* VideoSession::Obtain(size_t, size_t) {
  std::lock_guard<std::mutex> lock(buf_mutex_);
  if (latest_ < 0 || !buffers_[latest_].shared) return nullptr;
  in_use_ = latest_;
  desc_.struct_size = sizeof(FlutterDesktopGpuSurfaceDescriptor);
  desc_.handle = buffers_[latest_].shared;
  desc_.width = desc_.visible_width = tex_w_;
  desc_.height = desc_.visible_height = tex_h_;
  desc_.format = kFlutterDesktopPixelFormatBGRA8888;
  desc_.release_context = this;
  desc_.release_callback = [](void* ctx) {
    auto* self = static_cast<VideoSession*>(ctx);
    std::lock_guard<std::mutex> l(self->buf_mutex_);
    self->in_use_ = -1;
  };
  return &desc_;
}

// =============================================================== plugin ==

VideoPlugin::VideoPlugin(flutter::BinaryMessenger* messenger, flutter::TextureRegistrar* textures,
                         IDXGIAdapter* adapter, HWND window)
    : textures_(textures), window_(window) {
  WSADATA wsa;
  WSAStartup(MAKEWORD(2, 2), &wsa);
  mf_started_ = SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET));
  InitDevice(adapter);
  channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "ecosystem/video", &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) { HandleMethod(call, std::move(result)); });
}

VideoPlugin::~VideoPlugin() {
  channel_->SetMethodCallHandler(nullptr);
  std::vector<int64_t> ids;
  for (auto& s : sessions_) ids.push_back(s.first);
  for (auto id : ids) CloseSession(id);
  if (mf_started_) MFShutdown();
}

bool VideoPlugin::InitDevice(IDXGIAdapter* adapter) {
  D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1,
                                D3D_FEATURE_LEVEL_10_0};
  UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
  D3D_DRIVER_TYPE type = adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE;
  HRESULT hr = E_FAIL;
  for (int attempt = 0; attempt < 4 && FAILED(hr); ++attempt) {
    UINT f = (attempt & 1) ? (flags & ~D3D11_CREATE_DEVICE_VIDEO_SUPPORT) : flags;
    UINT first = attempt < 2 ? 0 : 1;  // retry without 11.1 on old runtimes
    hr = D3D11CreateDevice(adapter, type, nullptr, f, levels + first, ARRAYSIZE(levels) - first, D3D11_SDK_VERSION,
                           &device_, nullptr, &context_);
  }
  if (FAILED(hr)) return false;
  ComPtr<ID3D10Multithread> mt;
  if (SUCCEEDED(device_.As(&mt))) mt->SetMultithreadProtected(TRUE);
  if (SUCCEEDED(MFCreateDXGIDeviceManager(&manager_token_, &manager_))) {
    if (FAILED(manager_->ResetDevice(device_.Get(), manager_token_))) manager_.Reset();
  }
  return true;
}

void VideoPlugin::PostEvent(EncodableMap event) {
  {
    std::lock_guard<std::mutex> lock(events_mutex_);
    events_.push_back(std::move(event));
  }
  PostMessage(window_, kEventMessage, 0, 0);
}

void VideoPlugin::DispatchEvents() {
  std::deque<EncodableMap> q;
  {
    std::lock_guard<std::mutex> lock(events_mutex_);
    q.swap(events_);
  }
  for (auto& e : q) channel_->InvokeMethod("event", std::make_unique<EncodableValue>(std::move(e)));
}

void VideoPlugin::CloseSession(int64_t id) {
  auto it = sessions_.find(id);
  if (it == sessions_.end()) return;
  std::unique_ptr<VideoSession> s = std::move(it->second);
  sessions_.erase(it);
  s->Stop();
  int64_t tid = s->texture_id();
  VideoSession* raw = s.release();
  // The engine may still be sampling the texture: free it once it lets go.
  textures_->UnregisterTexture(tid, [raw]() { delete raw; });
}

void VideoPlugin::HandleMethod(const flutter::MethodCall<EncodableValue>& call,
                               std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  const auto* args = std::get_if<EncodableMap>(call.arguments());
  const std::string& m = call.method_name();
  if (m == "open") {
    if (!args || !device_) {
      result->Error("unavailable", device_ ? "bad arguments" : "no Direct3D 11 device");
      return;
    }
    int64_t id = next_id_++;
    auto s = std::make_unique<VideoSession>(this, id, ArgString(*args, "host"), static_cast<int>(ArgInt(*args, "port")),
                                            ArgString(*args, "hello"), ArgInt(*args, "bt709", 0) != 0);
    int64_t tid = s->texture_id();
    s->Start();
    sessions_[id] = std::move(s);
    result->Success(EncodableValue(EncodableMap{{EncodableValue("id"), EncodableValue(id)},
                                                {EncodableValue("texture"), EncodableValue(tid)}}));
  } else if (m == "close") {
    if (args) CloseSession(ArgInt(*args, "id"));
    result->Success();
  } else if (m == "send") {
    if (args) {
      auto it = sessions_.find(ArgInt(*args, "id"));
      if (it != sessions_.end()) it->second->SendLine(ArgString(*args, "line"));
    }
    result->Success();
  } else if (m == "available") {
    result->Success(EncodableValue(device_ != nullptr));
  } else {
    result->NotImplemented();
  }
}

// =============================================================== cursor ==

CursorPlugin::CursorPlugin(flutter::BinaryMessenger* messenger, HWND view) : view_(view) {
  channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "ecosystem/cursor", &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) { HandleMethod(call, std::move(result)); });
  SetWindowSubclass(view_, SubclassProc, 0xEC0C, reinterpret_cast<DWORD_PTR>(this));
}

CursorPlugin::~CursorPlugin() {
  RemoveWindowSubclass(view_, SubclassProc, 0xEC0C);
  channel_->SetMethodCallHandler(nullptr);
  for (auto& c : cursors_) DestroyCursor(c.second);
}

LRESULT CALLBACK CursorPlugin::SubclassProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam, UINT_PTR,
                                            DWORD_PTR data) {
  auto* self = reinterpret_cast<CursorPlugin*>(data);
  if (msg == WM_SETCURSOR && self->active_ && LOWORD(lparam) == HTCLIENT) {
    SetCursor(self->current_);
    return TRUE;
  }
  return DefSubclassProc(hwnd, msg, wparam, lparam);
}

void CursorPlugin::Apply() {
  POINT p;
  if (!GetCursorPos(&p) || WindowFromPoint(p) != view_) return;
  SetCursor(active_ ? current_ : LoadCursor(nullptr, IDC_ARROW));
}

HCURSOR CursorPlugin::FromPng(const std::vector<uint8_t>& png, int hx, int hy) {
  ComPtr<IWICImagingFactory> factory;
  ComPtr<IWICStream> stream;
  ComPtr<IWICBitmapDecoder> decoder;
  ComPtr<IWICBitmapFrameDecode> frame;
  ComPtr<IWICFormatConverter> conv;
  if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory))) ||
      FAILED(factory->CreateStream(&stream)) ||
      FAILED(stream->InitializeFromMemory(const_cast<BYTE*>(png.data()), static_cast<DWORD>(png.size()))) ||
      FAILED(factory->CreateDecoderFromStream(stream.Get(), nullptr, WICDecodeMetadataCacheOnLoad, &decoder)) ||
      FAILED(decoder->GetFrame(0, &frame)) || FAILED(factory->CreateFormatConverter(&conv)) ||
      FAILED(conv->Initialize(frame.Get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, nullptr, 0,
                              WICBitmapPaletteTypeCustom))) {
    return nullptr;
  }
  UINT w = 0, h = 0;
  conv->GetSize(&w, &h);
  if (!w || !h || w > 256 || h > 256) return nullptr;
  BITMAPV5HEADER bi = {};
  bi.bV5Size = sizeof(bi);
  bi.bV5Width = w;
  bi.bV5Height = -static_cast<LONG>(h);
  bi.bV5Planes = 1;
  bi.bV5BitCount = 32;
  bi.bV5Compression = BI_BITFIELDS;
  bi.bV5RedMask = 0x00FF0000;
  bi.bV5GreenMask = 0x0000FF00;
  bi.bV5BlueMask = 0x000000FF;
  bi.bV5AlphaMask = 0xFF000000;
  void* bits = nullptr;
  HDC dc = GetDC(nullptr);
  HBITMAP color = CreateDIBSection(dc, reinterpret_cast<BITMAPINFO*>(&bi), DIB_RGB_COLORS, &bits, nullptr, 0);
  ReleaseDC(nullptr, dc);
  if (!color) return nullptr;
  conv->CopyPixels(nullptr, w * 4, w * 4 * h, static_cast<BYTE*>(bits));
  std::vector<uint8_t> zeros(((w + 15) / 16) * 2 * h, 0);
  HBITMAP mask = CreateBitmap(w, h, 1, 1, zeros.data());
  ICONINFO ii = {};
  ii.fIcon = FALSE;
  ii.xHotspot = std::min<UINT>(hx, w - 1);
  ii.yHotspot = std::min<UINT>(hy, h - 1);
  ii.hbmMask = mask;
  ii.hbmColor = color;
  HCURSOR c = reinterpret_cast<HCURSOR>(CreateIconIndirect(&ii));
  DeleteObject(color);
  DeleteObject(mask);
  return c;
}

void CursorPlugin::HandleMethod(const flutter::MethodCall<EncodableValue>& call,
                                std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  const auto* args = std::get_if<EncodableMap>(call.arguments());
  const std::string& m = call.method_name();
  if (m == "set" && args) {
    const EncodableValue* png = Arg(*args, "png");
    const auto* bytes = png ? std::get_if<std::vector<uint8_t>>(png) : nullptr;
    int64_t id = ArgInt(*args, "id");
    if (bytes) {
      HCURSOR c = FromPng(*bytes, static_cast<int>(ArgInt(*args, "hx")), static_cast<int>(ArgInt(*args, "hy")));
      if (c) {
        auto it = cursors_.find(id);
        if (it != cursors_.end()) DestroyCursor(it->second);
        cursors_[id] = c;
      }
    }
    result->Success();
  } else if (m == "use" && args) {
    int64_t id = ArgInt(*args, "id", -2);
    active_ = true;
    if (id == -1) {
      current_ = nullptr;  // the remote cursor is hidden
    } else {
      auto it = cursors_.find(id);
      current_ = it != cursors_.end() ? it->second : LoadCursor(nullptr, IDC_ARROW);
    }
    Apply();
    result->Success();
  } else if (m == "reset") {
    active_ = false;
    Apply();
    result->Success();
  } else {
    result->NotImplemented();
  }
}
