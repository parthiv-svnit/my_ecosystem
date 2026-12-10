// Winsock must come before windows.h (video_texture.h takes care of it).
#include "video_texture.h"

#include "flutter_window.h"

#include <flutter/plugin_registrar_windows.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "utils.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() = default;

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "ecosystem/windows",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() == "ready") {
          dart_ready_ = true;
          std::vector<std::string> waiting;
          waiting.swap(pending_files_);
          for (const auto& files : waiting) DeliverFiles(files);
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  auto* registrar = flutter::PluginRegistrarManager::GetInstance()
                        ->GetRegistrar<flutter::PluginRegistrarWindows>(
                            flutter_controller_->engine()->GetRegistrarForPlugin("EcosystemVideo"));
  video_ = std::make_unique<VideoPlugin>(registrar->messenger(), registrar->texture_registrar(),
                                         flutter_controller_->view()->GetGraphicsAdapter(), GetHandle());
  cursor_ = std::make_unique<CursorPlugin>(registrar->messenger(),
                                           flutter_controller_->view()->GetNativeWindow());

  // The Dart side (window_manager) shows the window when it is ready, or keeps
  // it hidden in the tray when started with --minimized.

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::DeliverFiles(const std::string& files) {
  if (!channel_) return;
  if (!dart_ready_) {
    pending_files_.push_back(files);
    return;
  }
  channel_->InvokeMethod("openFiles", std::make_unique<flutter::EncodableValue>(files));
}

void FlutterWindow::OnDestroy() {
  cursor_ = nullptr;
  video_ = nullptr;
  if (channel_) channel_->SetMethodCallHandler(nullptr);
  channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == VideoPlugin::kEventMessage) {
    if (video_) video_->DispatchEvents();
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
    case WM_COPYDATA: {
      auto* cds = reinterpret_cast<COPYDATASTRUCT*>(lparam);
      if (cds && cds->dwData == 0xEC05 && cds->lpData && cds->cbData >= sizeof(wchar_t)) {
        // Never trust the terminator of data from another process.
        const auto* chars = static_cast<const wchar_t*>(cds->lpData);
        std::wstring wide(chars, wcsnlen(chars, cds->cbData / sizeof(wchar_t)));
        DeliverFiles(Utf8FromUtf16(wide.c_str()));
        return TRUE;
      }
      break;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
