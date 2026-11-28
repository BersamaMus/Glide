#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>
#include <string>

#include "flutter/generated_plugin_registrant.h"
#include "window_placement.h"
#include "utils.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  // Before the Flutter view is sized to it.
  show_maximized_ = RestoreWindowPlacement(GetHandle());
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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // How a second copy of Glide finds this window, and tells the app what it
  // was started with.
  ::SetPropW(GetHandle(), kWindowMark, reinterpret_cast<HANDLE>(1));
  open_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "glide/open",
          &flutter::StandardMethodCodec::GetInstance());
  // The app says "ready" once it's listening: what came before is sent then.
  open_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "ready") {
          result->NotImplemented();
          return;
        }
        app_ready_ = true;
        std::vector<std::string> waiting;
        waiting.swap(waiting_paths_);
        for (auto& path : waiting) Open(std::move(path));
        result->Success();
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (show_maximized_) {
      ShowWindow(GetHandle(), SW_SHOWMAXIMIZED);
    } else {
      this->Show();
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  ::RemovePropW(GetHandle(), kWindowMark);
  if (open_channel_) open_channel_->SetMethodCallHandler(nullptr);
  open_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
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
    case WM_CLOSE:
      // Saved now: by WM_DESTROY the window's placement is gone.
      SaveWindowPlacement(hwnd);
      break;
    case WM_COPYDATA: {
      // From a second copy of Glide (main.cpp): this window comes to the
      // front, showing the folder or picture it was started with, if any.
      const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
      if (!data || data->dwData != kOpenDataId) break;
      if (::IsIconic(hwnd)) ::ShowWindow(hwnd, SW_RESTORE);
      ::SetForegroundWindow(hwnd);
      if (open_channel_ && data->lpData && data->cbData >= sizeof(wchar_t)) {
        std::wstring path(static_cast<const wchar_t*>(data->lpData),
                          data->cbData / sizeof(wchar_t));
        Open(Utf8FromUtf16(path.c_str()));
      }
      return TRUE;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

void FlutterWindow::Open(std::string path) {
  if (!open_channel_) return;
  if (!app_ready_) {
    waiting_paths_.push_back(std::move(path));
    return;
  }
  open_channel_->InvokeMethod(
      "open", std::make_unique<flutter::EncodableValue>(std::move(path)));
}
