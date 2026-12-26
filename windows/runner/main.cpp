#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {

// 单实例互斥体名。
//
// 带 "Local\" 前缀：只在当前登录会话内唯一。用 "Global\" 会让「同一台机器
// 上另一个用户也开着 KA Music」变成错误状态，而每个用户各自跑一份是合理的。
constexpr wchar_t kInstanceMutexName[] =
    L"Local\\kgka_music_hl_single_instance";

// 「请把已存在的实例唤到前台」的广播消息。
//
// 为什么用广播而不是按窗口类名找窗口
// ==================================
//
// Flutter 默认 runner 的顶层窗口类名是通用的 FLUTTER_RUNNER_WIN32_WINDOW，
// 所有 Flutter 应用共用。按这个类名 FindWindow 可能命中**别的** Flutter
// 应用（本机就有其它 Flutter 程序），把别人的窗口弹出来。
//
// 因此改成：新实例只负责广播一条自定义消息，然后退出；已经存在的实例在
// 自己的窗口过程里收到这条消息，自己把窗口显示出来。
//
// 消息编号每个会话不同，所以两个进程都必须用它注册得到的同一个字符串。
constexpr wchar_t kActivateMessageName[] = L"kgka_music_hl_activate";

// 把已存在的实例唤到前台。
//
// 返回 false 表示没有找到可复用的实例（例如刚被关掉），调用方应继续正常启动。
bool ActivateExistingInstance() {
  const UINT activate_message = ::RegisterWindowMessageW(kActivateMessageName);
  if (activate_message == 0) {
    return false;
  }
  // 广播前先放弃自己的前台权：后台进程调用 SetForegroundWindow 会被系统的
  // 前台锁拦下（只闪烁任务栏而不真正激活）。AllowSetForegroundWindow
  // (ASFW_ANY) 把这个权利让给后续调用者，让已存在的实例能真正到前台。
  ::AllowSetForegroundWindow(ASFW_ANY);

  // HWND_BROADCAST：消息会送到所有顶层窗口，只有本应用的窗口会响应。
  // 用 PostMessage 而不是 SendMessage：不阻塞等待别的进程。
  ::PostMessageW(HWND_BROADCAST, activate_message, 0, 0);
  return true;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // 单实例：第二次启动只把已有窗口唤到前台，然后退出。
  //
  // 为什么必须做
  // ============
  //
  // 「关闭窗口后最小化到托盘」意味着进程在用户「关掉」软件之后仍然活着。
  // 此时从开始菜单或桌面快捷方式再启动一次，如果没有单实例保护，就会得到
  // 第二个进程、第二个播放器、第二个托盘图标，两个播放器还会抢同一个音频
  // 设备。用户视角就是「软件打不开 / 打开后很怪」。
  //
  // 用互斥体的「已存在」判定，而不是「先用 FindWindow 找窗口」：互斥体在
  // 进程启动早期就能判定，不存在「窗口还没创建完」的竞态窗口期。
  //
  // 互斥体句柄故意不关闭、不保存：它在进程退出时由系统回收，这正是我们
  // 需要的生命周期（进程活着 = 单实例占位存在）。
  HANDLE instance_mutex =
      ::CreateMutexW(nullptr, FALSE, kInstanceMutexName);
  if (instance_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS) {
    ActivateExistingInstance();
    // 注意：这里不能释放 instance_mutex 之外的东西，也不能 CoUninitialize，
    // 因为还没有 CoInitializeEx。直接返回即可。
    return EXIT_SUCCESS;
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  // Windows 默认的 Impeller OpenGLES 在本应用的动画与分栏合成下明显卡顿，
  // 固定改用 Skia 渲染；调试/分析时仍可通过引擎环境开关覆盖。
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"KA Music", origin, size)) {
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
