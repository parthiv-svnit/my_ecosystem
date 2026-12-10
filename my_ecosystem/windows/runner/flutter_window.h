#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>
#include <vector>

#include "win32_window.h"

class VideoPlugin;
class CursorPlugin;

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();
  FlutterWindow(const FlutterWindow&) = delete;
  FlutterWindow& operator=(const FlutterWindow&) = delete;

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // "ecosystem/windows": files handed over by a second instance (Explorer's
  // "Send to" and "Send with Ecosystem"). Kept until the Dart side says it
  // listens ("ready"): a file sent while the app was still starting is not lost.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  bool dart_ready_ = false;
  std::vector<std::string> pending_files_;
  void DeliverFiles(const std::string& files);

  // Remote screens as GPU textures + the remote PC's cursor shape.
  std::unique_ptr<VideoPlugin> video_;
  std::unique_ptr<CursorPlugin> cursor_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
