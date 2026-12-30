#include "tray.h"

#include <windows.h>

#include <string>
#include <utility>
#include <vector>

#include "resource.h"

namespace {

// UTF-8（Flutter 的 std::string 编码）转 UTF-16。
//
// 菜单文案和 tooltip 里有中文，必须显式解码：直接 reinterpret_cast 会把
// UTF-8 字节按当前 ANSI 代码页解释，中文系统上就是乱码。
std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  const int length = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                           utf8.data(),
                                           static_cast<int>(utf8.size()),
                                           nullptr, 0);
  if (length <= 0) {
    return std::wstring();
  }
  std::wstring wide;
  wide.resize(static_cast<size_t>(length));
  ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                        static_cast<int>(utf8.size()), wide.data(), length);
  return wide;
}

// 菜单命令 ID 的起始值。
//
// 从 0x5000 起而不是 1，是为了不和其它可能产生 WM_COMMAND 的来源
// （加速键表、将来的菜单）撞号。判断归属时用区间检查。
constexpr UINT kMenuCommandBase = 0x5000;
constexpr UINT kMenuCommandMax = 0x5FFF;

}  // namespace

TrayIcon::TrayIcon() = default;

TrayIcon::~TrayIcon() {
  Remove();
  DestroyMenu();
  if (icon_ != nullptr) {
    ::DestroyIcon(icon_);
    icon_ = nullptr;
  }
}

bool TrayIcon::Install(HWND window) {
  if (window == nullptr) {
    return false;
  }
  window_ = window;
  // 显式安装表示「应该有图标」，覆盖之前的主动移除。
  removed_ = false;

  // 任务栏重建消息的编号每个会话可能不同，必须运行时查询。
  if (taskbar_created_message_ == 0) {
    taskbar_created_message_ = ::RegisterWindowMessageW(L"TaskbarCreated");
  }

  if (icon_ == nullptr) {
    // 从自身资源加载。SM_CXSMICON 而不是写死 16：高 DPI（如 150%）下
    // 通知区域要 24px。tray_icon.ico 里已按 16/20/24/32/40/48 各存一帧，
    // LoadImage 会挑最接近的。
    const int size = ::GetSystemMetrics(SM_CXSMICON);
    icon_ = static_cast<HICON>(
        ::LoadImageW(::GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_TRAY_ICON),
                     IMAGE_ICON, size, size, LR_DEFAULTCOLOR));
  }

  // 即便图标资源缺失也照常安装：托盘项仍能弹菜单、承载「显示/退出」，
  // 只是没有图形。这比整个托盘功能不可用要好。
  AddOrUpdateIcon();
  // 安装失败同样视为「不该有图标」：Dart 随后释放控制器并调 Remove()，
  // 若这里不把 removed_ 置回 true，Remove() 提前返回后 Explorer 重启仍会复活图标。
  if (!installed_) {
    removed_ = true;
  }
  return installed_;
}

void TrayIcon::AddOrUpdateIcon() {
  if (window_ == nullptr) {
    return;
  }

  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = 1;
  data.uFlags = NIF_MESSAGE;
  data.uCallbackMessage = kTrayCallbackMessage;
  if (icon_ != nullptr) {
    data.uFlags |= NIF_ICON;
    data.hIcon = icon_;
  }
  // 重建（Explorer 重启后）也带上缓存过的 tooltip，否则悬停提示会变空。
  if (!tooltip_.empty()) {
    data.uFlags |= NIF_TIP;
    wcsncpy_s(data.szTip, tooltip_.c_str(), _TRUNCATE);
  }

  const UINT action = installed_ ? NIM_MODIFY : NIM_ADD;
  if (::Shell_NotifyIconW(action, &data) != FALSE) {
    installed_ = true;
    return;
  }

  // NIM_MODIFY 失败通常意味着图标已经不在了（Explorer 重启过），
  // 退回到 NIM_ADD 重新挂一遍。
  if (installed_ && ::Shell_NotifyIconW(NIM_ADD, &data) != FALSE) {
    installed_ = true;
    return;
  }

  // 两种方式都失败：图标确实不在了。必须把 installed_ 置回 false，否则
  // 后续调用会一直走 NIM_MODIFY 而不重新 NIM_ADD，图标再也回不来。
  installed_ = false;
}

void TrayIcon::Remove() {
  // 入口无条件先标记主动移除：Install() 失败时 installed_ 本来就是 false，
  // 若因提前返回跳过这一步，后续 TaskbarCreated 仍会挂出无人接管的僵尸图标。
  removed_ = true;
  // 若右键菜单还开在 TrackPopupMenu 模态循环里（例如菜单展开期间窗口被销毁
  // 走到析构/Remove），先 EndMenu 让模态循环正常退出，不直接掐断循环。
  if (menu_open_) {
    ::EndMenu();
  }
  if (installed_ && window_ != nullptr) {
    NOTIFYICONDATAW data{};
    data.cbSize = sizeof(data);
    data.hWnd = window_;
    data.uID = 1;
    ::Shell_NotifyIconW(NIM_DELETE, &data);
  }
  installed_ = false;
}

void TrayIcon::SetToolTip(const std::wstring& tooltip) {
  // 先缓存再判 installed_：图标此刻不在（安装失败或 Explorer 正在重启）时
  // 也要记住文案，重建时才能带上。
  tooltip_ = tooltip;
  if (!installed_ || window_ == nullptr) {
    return;
  }
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = 1;
  data.uFlags = NIF_TIP;
  // szTip 长度固定，用 wcsncpy_s 保证不越界。
  wcsncpy_s(data.szTip, tooltip.c_str(), _TRUNCATE);

  if (::Shell_NotifyIconW(NIM_MODIFY, &data) == FALSE) {
    // 图标可能已丢失，重新挂一次再设 tooltip。
    installed_ = false;
    AddOrUpdateIcon();
    if (!installed_) {
      if (unavailable_callback_) unavailable_callback_();
      return;
    }
    data.uFlags = NIF_TIP;
    ::Shell_NotifyIconW(NIM_MODIFY, &data);
  }
}

void TrayIcon::DestroyMenu() {
  if (menu_ != nullptr) {
    ::DestroyMenu(menu_);
    menu_ = nullptr;
  }
}

void TrayIcon::SetMenuItems(std::vector<MenuEntry> items) {
  // 菜单正在显示时不能重建：DestroyMenu() 会销毁正在被 TrackPopupMenu
  // 使用的句柄。先记下来，等菜单关闭后由 ShowContextMenu 补建。
  if (menu_open_) {
    pending_items_ = std::move(items);
    menu_dirty_ = true;
    return;
  }
  items_ = std::move(items);
  RebuildMenu();
}

void TrayIcon::RebuildMenu() {
  DestroyMenu();
  menu_ = ::CreatePopupMenu();
  if (menu_ == nullptr) {
    return;
  }

  for (size_t index = 0; index < items_.size(); ++index) {
    const MenuEntry& entry = items_[index];
    if (entry.type == "separator") {
      ::AppendMenuW(menu_, MF_SEPARATOR, 0, nullptr);
      continue;
    }

    UINT flags = MF_STRING;
    if (!entry.enabled) {
      flags |= MF_GRAYED;
    }
    if (entry.type == "checkbox" && entry.checked) {
      flags |= MF_CHECKED;
    }

    // ID 用 base + 序号，回传时按下标取 key，避免字符串比较。
    const UINT command_id = kMenuCommandBase + static_cast<UINT>(index);
    ::AppendMenuW(menu_, flags, command_id, entry.label.c_str());
  }
}

void TrayIcon::ShowContextMenu() {
  if (menu_ == nullptr || window_ == nullptr) {
    return;
  }
  // 防止重入：菜单已经打开时再点托盘不再叠一层。
  if (menu_open_) {
    return;
  }

  POINT cursor{};
  if (!::GetCursorPos(&cursor)) {
    return;
  }

  // TrackPopupMenu 是阻塞式模态循环：期间窗口消息、Dart 通道消息都会派发，
  // 本对象可能在返回前就被销毁（WM_DESTROY 释放 tray_）。因此只把需要的
  // 值拷到局部，返回后用存活标记确认对象仍在，再派发回调。
  const HWND host = window_;
  const HMENU menu = menu_;
  std::weak_ptr<int> life = life_;
  menu_open_ = true;

  // TrackPopupMenu 的经典要求：先把窗口设为前台，菜单关闭后再补一条无害
  // 消息。缺了这两步，点在菜单外面时菜单不会消失，会一直挂在屏幕上。
  ::SetForegroundWindow(host);
  const UINT command = ::TrackPopupMenu(
      menu,
      // 右键菜单从光标位置向左上展开，与系统其它托盘菜单一致。
      TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY | TPM_LEFTALIGN |
          TPM_BOTTOMALIGN,
      cursor.x, cursor.y, 0, host, nullptr);
  ::PostMessageW(host, WM_NULL, 0, 0);

  // 对象已销毁：菜单句柄和回调都随之失效，直接返回。
  if (life.expired()) {
    return;
  }

  menu_open_ = false;

  // 先按 command 在打开时的旧 items_ 里取出 key，再替换 items_：
  // command 对应的是用户展开并点击的那份菜单，若先被 pending_items_ 覆盖，
  // 第 N 项点击就会触发新菜单的第 N 项（甚至误触「退出」）。
  std::string selected_key;
  bool has_selection = false;
  if (command >= kMenuCommandBase && command <= kMenuCommandMax) {
    const size_t index = static_cast<size_t>(command - kMenuCommandBase);
    if (index < items_.size()) {
      selected_key = items_[index].key;
      has_selection = true;
    }
  }

  // 菜单展开期间收到的新菜单项，现在补建。
  if (menu_dirty_) {
    menu_dirty_ = false;
    items_ = std::move(pending_items_);
    pending_items_.clear();
    RebuildMenu();
  }

  if (has_selection && menu_click_callback_) {
    menu_click_callback_(selected_key);
  }
}

bool TrayIcon::HandleMessage(UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == kTrayCallbackMessage) {
    switch (LOWORD(lparam)) {
      case WM_LBUTTONUP:
        if (activate_callback_) {
          activate_callback_();
        }
        return true;
      case WM_RBUTTONUP:
      case WM_CONTEXTMENU:
        ShowContextMenu();
        return true;
      default:
        // 其它鼠标事件（移动、双击等）也归托盘所有，不再往下传。
        return true;
    }
  }

  if (message == WM_COMMAND) {
    // 走 TrackPopupMenu(TPM_RETURNCMD) 时不会收到 WM_COMMAND，这里只是给
    // 键盘导航等路径兜底：仍按 ID 区间判断归属，不抢别人的命令。
    const UINT command = static_cast<UINT>(LOWORD(wparam));
    if (command >= kMenuCommandBase && command <= kMenuCommandMax) {
      const size_t index = static_cast<size_t>(command - kMenuCommandBase);
      if (index < items_.size() && menu_click_callback_) {
        menu_click_callback_(items_[index].key);
      }
      return true;
    }
    return false;
  }

  if (taskbar_created_message_ != 0 && message == taskbar_created_message_) {
    // 主动移除过、或从未安装成功过：不该有图标，别把僵尸图标挂回去。
    if (removed_ || window_ == nullptr) {
      return false;
    }
    // Explorer 重启后通知区域被清空，系统广播这条消息。
    // 不补挂的话图标永久消失，用户只能重启应用。
    installed_ = false;
    AddOrUpdateIcon();
    if (!installed_ && unavailable_callback_) {
      // 重建失败：通知 Dart 撤掉隐藏策略并恢复窗口，避免应用藏在托盘里
      // 却没有任何入口能把它找回来。
      unavailable_callback_();
    }
    // 不消费：其它模块也可能需要知道任务栏重建了。
    return false;
  }

  return false;
}

TrayHost::TrayHost(HWND window, flutter::BinaryMessenger* messenger)
    : window_(window), tray_(std::make_unique<TrayIcon>()) {
  tray_->set_menu_click_callback([this](const std::string& key) {
    InvokeDart("onMenuCommand", key);
  });
  tray_->set_activate_callback([this]() { InvokeDart("onActivate"); });
  tray_->set_unavailable_callback([this]() { InvokeDart("onUnavailable"); });

  // 注意：这里不挂图标。图标由 Dart 在 `install` 里请求时再挂——
  // 否则「Dart 还没准备好接收菜单点击」的极短窗口期内，用户点托盘会
  // 触发一个无人接收的回调。Dart 侧在初始化完成的同一时刻下发首版菜单，
  // 那时挂图标才是有意义的。
  if (messenger != nullptr) {
    channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        messenger, "kgka_music_hl/tray",
        &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler(
        [this](const flutter::MethodCall<flutter::EncodableValue>& call,
               std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                   result) { HandleMethodCall(call, std::move(result)); });
  }
}

TrayHost::~TrayHost() {
  Shutdown();
}

void TrayHost::Shutdown() {
  if (tray_) {
    // 先断开回 Dart 的通路，再摘图标：移除过程中不该再触发业务回调。
    tray_->set_menu_click_callback(nullptr);
    tray_->set_activate_callback(nullptr);
    tray_->set_unavailable_callback(nullptr);
    tray_->Remove();
  }
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
}

bool TrayHost::HandleMessage(UINT message, WPARAM wparam, LPARAM lparam) {
  return tray_ && tray_->HandleMessage(message, wparam, lparam);
}

void TrayHost::InvokeDart(const char* method) {
  if (channel_) {
    channel_->InvokeMethod(method, nullptr);
  }
}

void TrayHost::InvokeDart(const char* method, const std::string& argument) {
  if (channel_) {
    channel_->InvokeMethod(
        method, std::make_unique<flutter::EncodableValue>(argument));
  }
}

void TrayHost::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = method_call.method_name();

  if (method == "install") {
    // 幂等：重复调用只更新图标，不重建。
    const bool ok = tray_ && tray_->Install(window_);
    result->Success(flutter::EncodableValue(ok));
    return;
  }

  if (method == "setMenu") {
    const auto* args =
        std::get_if<flutter::EncodableMap>(method_call.arguments());
    if (args == nullptr) {
      result->Error("bad_args", "setMenu expects a map");
      return;
    }
    const auto items_it = args->find(flutter::EncodableValue("items"));
    if (items_it == args->end()) {
      result->Error("bad_args", "setMenu requires items");
      return;
    }
    const auto* raw_items =
        std::get_if<flutter::EncodableList>(&items_it->second);
    if (raw_items == nullptr) {
      result->Error("bad_args", "items must be a list");
      return;
    }

    std::vector<TrayIcon::MenuEntry> entries;
    entries.reserve(raw_items->size());
    for (const auto& raw : *raw_items) {
      const auto* map = std::get_if<flutter::EncodableMap>(&raw);
      if (map == nullptr) {
        continue;
      }
      TrayIcon::MenuEntry entry;

      const auto key_it = map->find(flutter::EncodableValue("key"));
      if (key_it != map->end()) {
        if (const auto* key = std::get_if<std::string>(&key_it->second)) {
          entry.key = *key;
        }
      }

      const auto label_it = map->find(flutter::EncodableValue("label"));
      if (label_it != map->end()) {
        if (const auto* label = std::get_if<std::string>(&label_it->second)) {
          entry.label = Utf8ToWide(*label);
        }
      }

      const auto type_it = map->find(flutter::EncodableValue("type"));
      if (type_it != map->end()) {
        if (const auto* type = std::get_if<std::string>(&type_it->second)) {
          entry.type = *type;
        }
      }
      if (entry.type.empty()) {
        entry.type = "normal";
      }

      const auto checked_it = map->find(flutter::EncodableValue("checked"));
      if (checked_it != map->end()) {
        if (const auto* checked = std::get_if<bool>(&checked_it->second)) {
          entry.checked = *checked;
        }
      }

      const auto enabled_it = map->find(flutter::EncodableValue("enabled"));
      if (enabled_it != map->end()) {
        if (const auto* enabled = std::get_if<bool>(&enabled_it->second)) {
          entry.enabled = *enabled;
        }
      }

      entries.push_back(std::move(entry));
    }

    tray_->SetMenuItems(std::move(entries));
    result->Success();
    return;
  }

  if (method == "setToolTip") {
    const auto* args =
        std::get_if<flutter::EncodableMap>(method_call.arguments());
    if (args != nullptr) {
      const auto it = args->find(flutter::EncodableValue("tooltip"));
      if (it != args->end()) {
        if (const auto* tooltip = std::get_if<std::string>(&it->second)) {
          tray_->SetToolTip(Utf8ToWide(*tooltip));
        }
      }
    }
    result->Success();
    return;
  }

  if (method == "remove") {
    tray_->Remove();
    result->Success();
    return;
  }

  result->NotImplemented();
}

WindowHost::WindowHost(HWND window, flutter::BinaryMessenger* messenger)
    : window_(window) {
  if (messenger == nullptr) {
    return;
  }
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "kgka_music_hl/window",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

WindowHost::~WindowHost() {
  if (window_ != nullptr) {
    ::KillTimer(window_, kQuitFallbackTimerId);
  }
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
}

bool WindowHost::HandleClose() {
  if (window_ == nullptr) {
    return false;
  }

  // 已经在等 Dart 落地并退出：忽略重复的关闭请求，避免走两遍。
  if (awaiting_dart_quit_) {
    return true;
  }

  if (!hide_on_close_) {
    // 关闭即退出。
    //
    // 不能直接放行消息：引擎的「最后一个窗口」判定被 MediaPlayer 的 SMTC
    // 窗口破坏（见头文件说明），放行会让窗口消失、进程立刻结束，Dart 侧
    // 来不及把队列与进度落盘。改为先问 Dart，由它落盘后再回调 close。
    awaiting_dart_quit_ = true;
    if (channel_) {
      channel_->InvokeMethod("onCloseRequested", nullptr);
      // 兜底：Dart 若因故没能回到 close（例如崩溃），3 秒后强拆窗口，
      // 否则用户会面对一个「点了叉没反应、又关不掉」的窗口。
      ::SetTimer(window_, kQuitFallbackTimerId, kQuitFallbackDelayMs, nullptr);
    } else {
      awaiting_dart_quit_ = false;
      return false;
    }
    return true;
  }

  // 关闭即隐藏到托盘。
  //
  // 这里直接隐藏而不问 Dart：隐藏是纯窗口操作，不需要业务参与；
  // 而如果先问 Dart 再隐藏，用户会看到窗口「闪一下才消失」。
  ::ShowWindow(window_, SW_HIDE);
  return true;
}

void WindowHost::OnQuitFallbackTimer() {
  if (window_ == nullptr) {
    return;
  }
  ::KillTimer(window_, kQuitFallbackTimerId);
  // Dart 没能在期限内完成落盘并回调 close：放弃等待，直接销毁窗口，
  // 让进程正常退出。宁可少存一次状态，也不要把窗口留在关不掉的状态。
  ::DestroyWindow(window_);
}

void WindowHost::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = method_call.method_name();

  if (method == "setClosePolicy") {
    const auto* args =
        std::get_if<flutter::EncodableMap>(method_call.arguments());
    if (args != nullptr) {
      const auto it = args->find(flutter::EncodableValue("hideOnClose"));
      if (it != args->end()) {
        if (const auto* hide = std::get_if<bool>(&it->second)) {
          hide_on_close_ = *hide;
        }
      }
    }
    result->Success();
    return;
  }

  if (method == "hide") {
    if (window_ != nullptr) {
      // SW_HIDE 而不是最小化：最小化会在任务栏留一个按钮，且用户可能通过
      // 点击它「恢复」窗口，与「关到托盘」的预期不符。
      ::ShowWindow(window_, SW_HIDE);
    }
    result->Success();
    return;
  }

  if (method == "show") {
    // 委托给 runner 的实现，避免与 RestoreAndFocus 各写一份而慢慢分叉。
    if (restore_callback_) {
      restore_callback_();
    }
    result->Success();
    return;
  }

  if (method == "isVisible") {
    const bool visible =
        window_ != nullptr && ::IsWindowVisible(window_) != FALSE;
    result->Success(flutter::EncodableValue(visible));
    return;
  }

  if (method == "close") {
    // 销毁窗口 → WM_DESTROY → PostQuitMessage → 消息循环结束 → 进程正常退出。
    //
    // 不用 PostMessage(WM_CLOSE)：那会再走一遍关闭策略判定，
    // 而「Dart 已经落盘完毕，现在退出」的语义是无条件的。
    //
    // 顺序必须是「先应答，后销毁」：DestroyWindow 会同步派发 WM_DESTROY，
    // 在返回前就执行 FlutterWindow::OnDestroy() 里的 window_host_.reset()
    // 与 flutter_controller_ = nullptr —— 也就是销毁 this 和引擎。若先销毁，
    // 后面的 result->Success() 就是在已释放的对象上调用（UAF）。
    ::KillTimer(window_, kQuitFallbackTimerId);
    awaiting_dart_quit_ = false;
    HWND target = window_;
    result->Success();
    // 从此处起不能再访问任何成员。
    if (target != nullptr) {
      ::DestroyWindow(target);
    }
    return;
  }

  result->NotImplemented();
}
