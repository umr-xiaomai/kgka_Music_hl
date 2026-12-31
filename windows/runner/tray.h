#ifndef RUNNER_TRAY_H_
#define RUNNER_TRAY_H_

#include <windows.h>
#include <shellapi.h>

#include <functional>
#include <memory>
#include <optional>
#include <string>
#include <variant>
#include <vector>

#include "flutter/binary_messenger.h"
#include "flutter/encodable_value.h"
#include "flutter/method_channel.h"
#include "flutter/standard_method_codec.h"

// 通知区域（系统托盘）图标。
//
// 为什么自己写而不用 tray_manager 之类的插件
// ==========================================
//
// 这个 runner 为了两件事本来就必须改原生代码：
//
//   1. 把顶层窗口的 WM_SHOWWINDOW / WM_SIZE 转发给 Flutter 的 view 子窗口。
//      不转发的话，引擎永远认为 view 仍「可见」，框架收不到
//      AppLifecycleState.hidden，帧调度不会停 —— 也就是「隐藏到托盘」后
//      仍在满速渲染（详见 flutter_window.cpp 里的实测数据）。
//   2. 命名互斥体单实例 + 广播激活消息（详见 main.cpp）。
//
// 既然必须动原生代码，再引入插件只为省几百行 C++ 并不划算：插件会把托盘、
// 窗口、退出三件事拆散到两个包和一栈间接依赖里，新增依赖也不利于最小化
// 改动。
//
// 职责边界
// ========
//
// * 原生只做「系统集成」：挂图标、建菜单、弹菜单、把点击的 key 回传给 Dart。
// * 菜单文案、可用性、勾选状态全部由 Dart 计算后下发；播放、收藏这类需要
//   业务判断的动作也在 Dart 侧执行。原生不复制任何业务逻辑，也就不会有
//   两份状态需要同步。
//
// 健壮性
// ======
//
// * 图标从 exe 自身资源加载（IDI_TRAY_ICON），不依赖运行时文件路径，
//   不受安装目录、工作目录、中文路径影响。
// * 监听系统广播的 "TaskbarCreated"：资源管理器重启后通知区域会被清空，
//   不自行补挂的话图标就永久消失。
class TrayIcon {
 public:
  // 用户点了某个菜单项；参数是 Dart 下发菜单时给该项的 key。
  using MenuClickCallback = std::function<void(const std::string&)>;

  // 左键单击托盘图标（约定为「显示主界面」）。
  using ActivateCallback = std::function<void()>;

  // 图标在运行中丢失且重建失败（如 Explorer 重启后 NIM_ADD 失败）。
  // 应用据此撤掉「关闭到托盘」的隐藏策略并恢复可见窗口。
  using UnavailableCallback = std::function<void()>;

  TrayIcon();
  ~TrayIcon();

  TrayIcon(const TrayIcon&) = delete;
  TrayIcon& operator=(const TrayIcon&) = delete;

  // 挂上托盘图标。window 接收托盘回调消息（顶层窗口铺）。
  // 重复调用安全：已存在时仅更新。
  bool Install(HWND window);

  // 移除托盘图标。退出前必须调用，否则任务栏会残留一个死图标，
  // 直到用户把鼠标划过它才消失。
  void Remove();

  void SetToolTip(const std::wstring& tooltip);

  struct MenuEntry {
    std::string key;
    std::wstring label;
    // "normal" | "separator" | "checkbox"
    std::string type;
    bool checked = false;
    bool enabled = true;
  };

  // 用 Dart 下发的条目重建右键菜单。
  void SetMenuItems(std::vector<MenuEntry> items);

  // 在鼠标位置弹出右键菜单。
  void ShowContextMenu();

  void set_menu_click_callback(MenuClickCallback callback) {
    menu_click_callback_ = std::move(callback);
  }
  void set_activate_callback(ActivateCallback callback) {
    activate_callback_ = std::move(callback);
  }
  void set_unavailable_callback(UnavailableCallback callback) {
    unavailable_callback_ = std::move(callback);
  }

  // 处理发给托盘图标的消息；归属本对象的调用返回 true 表示「已消费」。
  bool HandleMessage(UINT message, WPARAM wparam, LPARAM lparam);

 private:
  void AddOrUpdateIcon();
  void DestroyMenu();
  // 按 items_ 重建弹出菜单；菜单展开期间不要调用（见 menu_open_）。
  void RebuildMenu();

  HWND window_ = nullptr;
  HICON icon_ = nullptr;
  HMENU menu_ = nullptr;
  bool installed_ = false;

  // 图标上的鼠标事件以这个自定义消息送到 window_。
  static constexpr UINT kTrayCallbackMessage = WM_APP + 1;

  // 任务栏重建时系统广播的消息编号，每个会话不同，运行时查询。
  UINT taskbar_created_message_ = 0;

  std::vector<MenuEntry> items_;
  MenuClickCallback menu_click_callback_;
  ActivateCallback activate_callback_;
  UnavailableCallback unavailable_callback_;

  // 右键菜单是否正处在阻塞式 TrackPopupMenu 循环里。
  //
  // 菜单展开期间，Dart 通道消息和窗口消息仍在派发：切歌会触发 setMenu，
  // 若此时直接 DestroyMenu() 重建，正在显示的菜单会被销毁（菜单中途消失、
  // 返回后下标错位）。因此菜单打开期间只记下待更新的项，等关闭后再重建。
  bool menu_open_ = false;
  bool menu_dirty_ = false;
  std::vector<MenuEntry> pending_items_;

  // 存活标记：TrackPopupMenu 返回后用它确认本对象仍在。
  //
  // 菜单展开期间窗口可能被销毁（WM_DESTROY → FlutterWindow::OnDestroy()
  // 释放 tray_），TrackPopupMenu 返回后若继续访问 window_/items_/
  // menu_click_callback_ 就是 Use-After-Free。回调里只持有 weak_ptr，
  // 对象已销毁时直接放弃。
  std::shared_ptr<int> life_ = std::make_shared<int>(0);

  // 最近一次下发的 tooltip。
  //
  // Explorer 重启后重建图标时必须一起带上：NOTIFYICONDATA 每次都是新填的，
  // 不缓存的话重建出来的图标悬停提示是空的。
  std::wstring tooltip_;

  // 是否被主动 Remove 过（或从未安装成功）。
  //
  // 与 installed_ 的区别：installed_ 描述「当前有没有图标」，这个描述
  // 「该不该有」。没有它的话，一次失败的安装或主动移除之后，后续
  // Explorer 重启的 TaskbarCreated 会无条件把图标挂回去，留下一个没有
  // 控制器接管的僵尸图标。
  bool removed_ = false;
};

// 把 TrayIcon 接到 Flutter 引擎上：
//   * 向 Dart 暴露 MethodChannel "kgka_music_hl/tray"
//   * 把原生侧的用户操作以 onMenuCommand / onActivate 回推给 Dart
//
// 只依赖 BinaryMessenger，不依赖 PluginRegistrarWindows —— 这个对象由
// runner 自己持有（见 FlutterWindow），生命周期跟着窗口走。
class TrayHost {
 public:
  TrayHost(HWND window, flutter::BinaryMessenger* messenger);
  ~TrayHost();

  TrayHost(const TrayHost&) = delete;
  TrayHost& operator=(const TrayHost&) = delete;

  // 顶层窗口的消息从这里进来；返回 true 表示已经消费。
  bool HandleMessage(UINT message, WPARAM wparam, LPARAM lparam);

  // 退出前摘掉托盘图标，避免任务栏残留死图标。
  void Shutdown();

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void InvokeDart(const char* method);
  void InvokeDart(const char* method, const std::string& argument);

  HWND window_ = nullptr;
  std::unique_ptr<TrayIcon> tray_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

// 向 Dart 暴露主窗口的显示/隐藏控制（MethodChannel "kgka_music_hl/window"）。
//
// 为什么需要：Flutter 在 Windows 上没有 SystemNavigator.pop 的实现，
// 所以要「关闭窗口但保持进程与播放」只能自己实现。
//
// 「点关闭按钮时怎么办」由 Dart 通过 setClosePolicy 下发（见 HandleClose）。
class WindowHost {
 public:
  WindowHost(HWND window, flutter::BinaryMessenger* messenger);
  ~WindowHost();

  WindowHost(const WindowHost&) = delete;
  WindowHost& operator=(const WindowHost&) = delete;

  // 处理 WM_CLOSE。
  //
  // 返回 true 表示已经接管（消息不要再往下传）。
  //
  // 为什么不交给引擎的 AppLifecycleManager 去问框架
  // ==============================================
  //
  // 引擎只在「这是进程内最后一个顶层窗口」时才通过 System.requestAppExit
  // 询问 Dart（windows_lifecycle_manager.cc: IsLastWindowOfProcess）。
  // 而 just_audio_windows 的 WinRT MediaPlayer 会额外创建一个顶层窗口
  // 「MediaPlayer SMTC window - {...}」——一旦加载过音源它就在，于是引擎
  // 永远认为还有别的窗口，**从不**发出退出询问：实测 didRequestAppExit
  // 一次都没被调用，窗口直接关掉、进程直接退出。
  //
  // 所以关闭语义必须由 runner 自己决定，不能依赖引擎的窗口计数。
  bool HandleClose();

  // 给「退出」路径的兜底定时器用：到点仍未收到 Dart 的 close，就强制销毁窗口，
  // 避免用户面对一个关不掉的窗口。
  void OnQuitFallbackTimer();

  // 「把窗口恢复到前台」的实现由 runner 注入。
  //
  // 恢复要同时处理最小化（SW_RESTORE）、隐藏到托盘（SW_SHOW）、Z 序与前台
  // 激活，FlutterWindow::RestoreAndFocus 已经完整实现了这套逻辑（第二实例
  // 广播激活消息时也用它）。这里再写一份必然和它分叉，所以改成委托。
  using RestoreCallback = std::function<void()>;
  void set_restore_callback(RestoreCallback callback) {
    restore_callback_ = std::move(callback);
  }

  // 兜底定时器 ID。runner 的窗口过程按它识别自家的 WM_TIMER。
  // 用固定 ID 而不是 SetTimer 返回值：这个窗口只用一个定时器。
  static constexpr UINT_PTR kQuitFallbackTimerId = 0xC1;

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  HWND window_ = nullptr;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;

  // 关闭窗口时是否隐藏到托盘而不是退出。由 Dart 的持久化设置同步过来。
  bool hide_on_close_ = false;

  // 「退出」已交由 Dart 处理，正在等待它调用 close。
  bool awaiting_dart_quit_ = false;

  // 原生兜底必须大于 Dart 各步超时之和：落盘 2s + 摘托盘 0.5s +
  // 释放播放器 2s + 刷日志 0.5s = 5s，留 1s 余量给窗口销毁与消息泵退出。
  static constexpr UINT kQuitFallbackDelayMs = 6000;

  RestoreCallback restore_callback_;
};

#endif  // RUNNER_TRAY_H_
