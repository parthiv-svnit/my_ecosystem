#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <shellapi.h>

#include <string>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // One Ecosystem per user session: a second launch just brings the running
  // one to the front (it may be hidden in the tray).
  ::CreateMutexW(nullptr, TRUE, L"Local\\EcosystemAppSingleInstance");
  if (::GetLastError() == ERROR_ALREADY_EXISTS) {
    // Explorer starts one process per file for "Send with Ecosystem": all but the
    // first find the app still starting, its window not made yet. Wait for it.
    HWND existing = nullptr;
    for (int i = 0; i < 150 && !existing; ++i) {
      existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"Ecosystem");
      if (!existing) ::Sleep(100);
    }
    if (existing) {
      // Pass on files from Explorer (everything that isn't a --flag).
      std::wstring files;
      int argc = 0;
      LPWSTR* argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
      for (int i = 1; argv && i < argc; ++i) {
        std::wstring a(argv[i]);
        if (a.rfind(L"--", 0) == 0) continue;
        files += a;
        files += L"\n";
      }
      if (argv) ::LocalFree(argv);
      if (!files.empty()) {
        COPYDATASTRUCT cds;
        cds.dwData = 0xEC05;
        cds.cbData = static_cast<DWORD>((files.size() + 1) * sizeof(wchar_t));
        cds.lpData = const_cast<wchar_t*>(files.c_str());
        DWORD_PTR ignored = 0;
        ::SendMessageTimeoutW(existing, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&cds),
                              SMTO_ABORTIFHUNG, 5000, &ignored);
      }
      // Started by the user (Explorer), so this process may hand the foreground over.
      DWORD pid = 0;
      ::GetWindowThreadProcessId(existing, &pid);
      if (pid) ::AllowSetForegroundWindow(pid);
      ::ShowWindow(existing, ::IsIconic(existing) ? SW_RESTORE : SW_SHOW);
      ::SetForegroundWindow(existing);
    }
    return EXIT_SUCCESS;
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1060, 780);
  if (!window.Create(L"Ecosystem", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
