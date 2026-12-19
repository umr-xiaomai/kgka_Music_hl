#include "flutter_window.h"

#include <optional>

#include "caption.h"
#include "flutter/generated_plugin_registrant.h"
#include "short_path.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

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
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // 原生标题栏下沉。
  //
  // 只创建、不安装：是否真的去掉原生标题栏由「透明窗口顶栏」设置决定
  // （默认关闭）。Dart 在 main() 里读到设置后通过 caption 通道的 setEnabled
  // 下发，启用时才会 Install()。
  //
  // 必须放在 SetChildContent 之后：它要给引擎的 view 子窗口挂子类过程，
  // 也得等客户区尺寸确定后才好算按钮几何。
  caption_host_ = std::make_unique<CaptionHost>(
      GetHandle(), flutter_controller_->view()->GetNativeWindow(),
      flutter_controller_->engine()->messenger());

  // 8.3 短路径查询：供 Dart 侧绕开 WinRT Uri 的 ANSI 代码页问题。
  short_path_ = std::make_unique<ShortPath>(
      flutter_controller_->engine()->messenger());
  short_path_->Install();

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // 先释放通道：它持有 messenger 指针，必须在引擎销毁之前析构。
  short_path_ = nullptr;

  // caption 要在 view 子窗口销毁前释放：它给那个子窗口挂了子类过程，
  // 先摘干净再让它被销毁。
  caption_host_.reset();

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

  // 原生标题栏下沉：处理 WM_NCCALCSIZE（去 caption）与 WM_NCHITTEST
  // （把顶栏声明成可拖拽的标题栏）。
  //
  // 必须放在引擎之后：让插件仍有机会先看这些消息。
  if (caption_host_) {
    if (const std::optional<LRESULT> result =
            caption_host_->HandleMessage(message, wparam, lparam)) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
