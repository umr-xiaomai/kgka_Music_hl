#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>

#include "caption.h"
#include "tray.h"
#include "win32_window.h"

// 前向声明：避免把 method_channel 头文件带进所有包含者。
class ShortPath;

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // 把窗口从隐藏/最小化状态恢复并切到前台。
  //
  // 两个调用方：第二次启动时的广播消息、托盘左键单击。两者都要求「让用户
  // 看到主界面」，行为必须一致，所以收敛到一个实现。
  void RestoreAndFocus();

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // 通知区域图标 + 与 Dart 的托盘通道。
  //
  // 放在这里而不是做成插件：它需要接管顶层窗口消息（WM_SHOWWINDOW 转发、
  // 托盘回调），而 runner 已经持有这个窗口。由窗口持有也保证了销毁顺序——
  // 窗口没了，托盘一定先被摘掉。
  std::unique_ptr<TrayHost> tray_;

  // 主窗口的显示/隐藏与关闭策略（给 Dart 的「关闭窗口后最小化到托盘」用）。
  std::unique_ptr<WindowHost> window_host_;

  // 原生标题栏下沉：去 caption、顶栏消息处理、窗口按钮动作。
  std::unique_ptr<CaptionHost> caption_host_;

  // 8.3 短路径查询通道。
  std::unique_ptr<ShortPath> short_path_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
