#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "caption.h"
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

  // 通道注册放在 SetNextFrameCallback / ForceRedraw() 之前：首帧一完成窗口
  // 就会显示并可能立刻收到 Dart 的 invokeMethod，必须保证那时通道已就绪。
  //
  // 托盘与窗口控制在窗口创建完成后挂载：此时才拿得到确定的顶层 HWND，也才
  // 拿得到引擎的 messenger。
  tray_ = std::make_unique<TrayHost>(
      GetHandle(), flutter_controller_->engine()->messenger());
  window_host_ = std::make_unique<WindowHost>(
      GetHandle(), flutter_controller_->engine()->messenger());
  // 恢复窗口的实现只有一份（见 RestoreAndFocus），这里注入给 WindowHost。
  window_host_->set_restore_callback([this]() { RestoreAndFocus(); });

  // 原生标题栏下沉。
  //
  // 只创建、不安装：是否真的去掉原生标题栏由「透明窗口顶栏」设置决定
  // （默认关闭）。Dart 在 main() 里读到设置后通过 caption 通道的 setEnabled
  // 下发，启用时才会 Install()。
  //
  // 必须放在 SetChildContent 之后：此时客户区和子窗口尺寸已经确定，
  // CaptionHost 才能按实际客户区计算几何，通道也已可接收 Dart 的调用。
  caption_host_ = std::make_unique<CaptionHost>(
      GetHandle(), flutter_controller_->engine()->messenger());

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

  // 先摘托盘：窗口销毁后再 Shell_NotifyIcon 会留下无法回收的僵尸图标。
  if (tray_) {
    tray_->Shutdown();
    tray_.reset();
  }
  // caption 持有 messenger 上的方法通道，必须在引擎销毁前释放，
  // 否则通道析构会访问已经销毁的引擎对象。
  caption_host_.reset();
  window_host_.reset();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::RestoreAndFocus() {
  HWND handle = GetHandle();
  if (handle == nullptr) {
    return;
  }

  // 从最小化恢复用 SW_RESTORE；从隐藏（托盘）恢复用 SW_SHOW。
  // SW_RESTORE 对已隐藏的窗口同样有效，两者可以统一用它。
  if (::IsIconic(handle)) {
    ::ShowWindow(handle, SW_RESTORE);
  } else {
    ::ShowWindow(handle, SW_SHOW);
  }

  // SetForegroundWindow 有前台锁限制：调用方进程不是前台进程时可能被拒绝。
  // 先把它顶到 Z 序最前，能显著提高成功率的常见做法。
  ::SetWindowPos(handle, HWND_TOP, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
  ::SetForegroundWindow(handle);
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // 关闭与退出兜底必须排在引擎之前。
  //
  // 引擎只在「进程最后一个顶层窗口」时才把 WM_CLOSE 交回 Dart
  // （didRequestAppExit）。just_audio_windows 的 MediaPlayer 会额外创建一个
  // 顶层 SMTC 窗口，所以在已经加载过音源时这个判定为假、WM_CLOSE 会落到
  // 引擎之外；而在还没加载音源（SMTC 窗口尚不存在）时判定为真，引擎会先
  // 把消息消费掉 —— 于是 WindowHost 既不做 SW_HIDE（关闭到托盘失效），也
  // 没有 3 秒兜底定时器与防重入标记。两种时机必须走同一条路径，所以统一
  // 在引擎之前接管。
  if (message == WM_TIMER && wparam == WindowHost::kQuitFallbackTimerId) {
    if (window_host_) {
      window_host_->OnQuitFallbackTimer();
    }
    return 0;
  }

  if (message == WM_CLOSE) {
    if (window_host_ && window_host_->HandleClose()) {
      return 0;
    }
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

  // 托盘先看：图标回调消息和它自己的菜单 WM_COMMAND 都在这里消化掉，
  // 不能落到 DefWindowProc 之后。关闭消息已在引擎之前接管（见函数开头），
  // 所以这里的先后只影响托盘菜单命令与引擎的无关消息。
  if (tray_ && tray_->HandleMessage(message, wparam, lparam)) {
    return 0;
  }

  // 原生标题栏下沉：处理 WM_NCCALCSIZE（去 caption）、WM_NCHITTEST
  // （左右下缩放边框）与 WM_SIZE（最大化状态通知）。
  //
  // 放在引擎之后：让插件仍有机会先看这些消息。关闭与退出兜底已在引擎
  // 之前处理，不受这里影响。
  if (caption_host_) {
    if (const std::optional<LRESULT> result =
            caption_host_->HandleMessage(message, wparam, lparam)) {
      return *result;
    }
  }

  // 第二次启动时，新进程广播这条消息请我们把已存在的窗口唤到前台。
  // 消息编号由字符串在运行时注册，两个进程拿到的是同一个值。
  static const UINT activate_message =
      ::RegisterWindowMessageW(L"kgka_music_hl_activate");
  if (activate_message != 0 && message == activate_message) {
    RestoreAndFocus();
    return 0;
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;

    // 把顶层窗口的显隐转发给 Flutter 的 view 子窗口。
    //
    // 为什么必须这么做
    // ================
    //
    // 引擎里的 WindowsLifecycleManager 把「每个见过的顶层窗口」和「view 子窗口」
    // 都记进 visible_windows_，只有该集合为空才对外报 AppLifecycleState.hidden
    // （windows_lifecycle_manager.cc: UpdateState）。而 view 子窗口只在 view
    // 析构时才被移出集合（flutter_windows_view.cc:124）—— 隐藏顶层窗口并不会
    // 让它被移除。
    //
    // 后果：单靠 ShowWindow(SW_HIDE) 隐藏窗口，框架永远收不到 hidden，
    // SchedulerBinding._framesEnabled 保持 true，scheduleFrame 照常调度，
    // 于是「隐藏到托盘」后 GPU 仍在以 60fps 渲染。
    //
    // 本机实测（持续动画的探针应用，读 \GPU Engine(*)\Running Time）：
    //   仅 SW_HIDE          GPU 忙 9.9 ms/8s，帧计数持续增长，lifecycle=null
    //   转发后 SW_HIDE      GPU 忙 0 ms/8s，帧计数冻结，lifecycle=hidden
    //
    // 这正是 Flutter 为「外部窗口」提供的接口：让非 Flutter 窗口的消息并入
    // 生命周期判定。官方文档 platform-integration/windows/extern_win 即此法。
    case WM_SHOWWINDOW:
      if (flutter_controller_ && flutter_controller_->view()) {
        flutter_controller_->engine()->ProcessExternalWindowMessage(
            flutter_controller_->view()->GetNativeWindow(), WM_SHOWWINDOW,
            wparam, lparam);
      }
      break;

    case WM_SIZE:
      // 最小化同样要并入：否则「最小化到托盘」时框架仍以为窗口可见，
      // 帧继续跑（实测最小化时 GPU 为 0 —— DWM 不合成 —— 但 CPU 与帧
      // 调度都没有停下）。
      // 只在「最小化」或窗口确实可见时转发。隐藏到托盘后若发生分辨率/
      // DPI 变化触发 SIZE_RESTORED，无条件转发会把已经停下的渲染重新唤醒。
      if ((wparam == SIZE_MINIMIZED || ::IsWindowVisible(hwnd)) &&
          flutter_controller_ && flutter_controller_->view()) {
        flutter_controller_->engine()->ProcessExternalWindowMessage(
            flutter_controller_->view()->GetNativeWindow(), WM_SIZE, wparam,
            lparam);
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
