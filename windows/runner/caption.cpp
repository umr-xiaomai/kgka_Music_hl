#include "caption.h"

#include <commctrl.h>
#include <dwmapi.h>
#include <windowsx.h>

#include <algorithm>
#include <cmath>
#include <string>

#include "flutter/encodable_value.h"

namespace {

// 每个窗口按钮的逻辑宽度（96 DPI 下的像素）。
//
// 为什么用固定值而不是 SM_CXSIZE：系统按钮宽度在 Win10/Win11 上分别是
// 44/46 左右，且会随主题微调；而这条顶栏是本应用自己画的，用固定值才能
// 保证「原生命中区」与「Flutter 画出来的按钮」在任何系统上都严丝合缝。
// 46 是 Win11 的取值，也是目前桌面应用里最常见的手感。
constexpr int kButtonWidthDip = 46;

// 把 DIP 换算成当前 DPI 的物理像素。
int DipToPx(int dip, UINT dpi) {
  return ::MulDiv(dip, static_cast<int>(dpi), USER_DEFAULT_SCREEN_DPI);
}

bool PointInRect(const RECT& rect, POINT pt) {
  return pt.x >= rect.left && pt.x < rect.right && pt.y >= rect.top &&
         pt.y < rect.bottom;
}

}  // namespace

CaptionHost::CaptionHost(HWND top_level,
                         HWND client,
                         flutter::BinaryMessenger* messenger)
    : top_level_(top_level), client_(client) {
  UpdateMetrics();

  if (messenger == nullptr) {
    return;
  }
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "kgka_music_hl/caption",
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

CaptionHost::~CaptionHost() {
  if (client_ != nullptr) {
    ::RemoveWindowSubclass(client_, &CaptionHost::ClientSubclassProc,
                           kClientSubclassId);
  }
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
}

void CaptionHost::UpdateMetrics() {
  // 每次现算：跨显示器拖动或系统缩放变化后自动跟随，不需要额外的失效逻辑。
  // 拿不到 DPI 时（窗口还没建好）退回系统 DPI，不会算出 0。
  UINT dpi = top_level_ != nullptr ? ::GetDpiForWindow(top_level_) : 0;
  if (dpi == 0) {
    dpi = ::GetDpiForSystem();
  }
  if (dpi == 0) {
    dpi = USER_DEFAULT_SCREEN_DPI;
  }

  // caption 高度 = 标题栏 + 上边框 + 内边距，与系统原生的那条带完全等高。
  // 96 DPI 下是 23 + 4 + 4 = 31，和实测的运行中窗口一致。
  caption_height_px_ = ::GetSystemMetricsForDpi(SM_CYCAPTION, dpi) +
                       ::GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) +
                       ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);

  button_width_px_ = DipToPx(kButtonWidthDip, dpi);

  frame_x_px_ = ::GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) +
                ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
  frame_y_px_ = ::GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) +
                ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

CaptionHost::ButtonRects CaptionHost::ComputeButtons() const {
  ButtonRects rects{};
  if (top_level_ == nullptr) {
    return rects;
  }
  RECT client;
  ::GetClientRect(top_level_, &client);

  const int w = button_width_px_;
  const int h = caption_height_px_;
  const int right = client.right;

  // 三个按钮右对齐、等宽、无缝相接。系统原生按钮之间约有 2px 间隙，
  // 这里不留：顶栏由应用自己绘制，视觉上并排更整齐，命中区也无缝隙。
  rects.close_btn = {right - w, 0, right, h};
  rects.max_btn = {right - 2 * w, 0, right - w, h};
  rects.min_btn = {right - 3 * w, 0, right - 2 * w, h};
  return rects;
}

void CaptionHost::Install() {
  if (top_level_ == nullptr || installed_) {
    return;
  }
  installed_ = true;

  UpdateMetrics();

  // 记录初始最大化状态：这样第一次 WM_SIZE 不会发一条「没有变化」的通知。
  last_maximized_ = ::IsZoomed(top_level_) != FALSE;

  // 让系统按新的 WM_NCCALCSIZE 规则重算一次非客户区。
  // 不加 SWP_FRAMECHANGED 的话，窗口要等到下一次尺寸变化才会重算，
  // 启动瞬间仍会看到原生标题栏。
  ::SetWindowPos(top_level_, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                     SWP_FRAMECHANGED);

  // 给 Flutter 的 view 子窗口挂子类过程。
  //
  // 必须挂：引擎的 FLUTTERVIEW 铺满整个客户区，系统做命中测试时从最深的
  // 子窗口开始问；子窗口若返回 HTCLIENT，顶层的 WM_NCHITTEST 根本不会被
  // 调用（实测确认）。子类过程在「顶栏非按钮区域」返回 HTTRANSPARENT，
  // 把决定权交回顶层。
  if (client_ != nullptr) {
    ::SetWindowSubclass(client_, &CaptionHost::ClientSubclassProc,
                        kClientSubclassId, reinterpret_cast<DWORD_PTR>(this));
  }
}

std::optional<LRESULT> CaptionHost::HandleMessage(UINT message,
                                                  WPARAM wparam,
                                                  LPARAM lparam) {
  // 未启用（设置关闭 / 还没收到 setEnabled）：一条消息都不接管。
  //
  // 这一层必须挡住：WM_NCCALCSIZE 一旦放行，系统算出的客户区上边缘就会被
  // 拉回窗口顶，等于把原生标题栏去掉 —— 那正是「设置关闭」时不该发生的事。
  // 未安装时窗口必须与改动前完全一致。
  if (!installed_) {
    return std::nullopt;
  }

  switch (message) {
    case WM_NCCALCSIZE:
      return HandleNcCalcSize(wparam, lparam);

    case WM_NCHITTEST:
      return HandleNcHitTest(lparam);

    case WM_DPICHANGED:
      // DPI 变了，度量要跟着变（按钮宽度、顶栏高度都会变）。
      UpdateMetrics();
      return std::nullopt;

    case WM_SIZE:
      // 窗口尺寸变化时客户区宽度也变了，按钮位置跟着右移/左移；
      // 同时「最大化/还原」状态可能已经改变，要通知 Dart 换图标。
      //
      // 为什么不在点击按钮时就通知：最大化还可能是拖到屏幕顶边、双击标题栏、
      // Win+Up、系统菜单触发的，只有监听 WM_SIZE 才能全部覆盖到。
      NotifyMaximizedChanged();
      return std::nullopt;

    default:
      return std::nullopt;
  }
}

void CaptionHost::NotifyMaximizedChanged() {
  const bool maximized = ::IsZoomed(top_level_) != FALSE;
  if (maximized == last_maximized_) {
    return;
  }
  last_maximized_ = maximized;

  if (!channel_) {
    return;
  }
  flutter::EncodableMap args;
  args[flutter::EncodableValue("maximized")] =
      flutter::EncodableValue(maximized);
  channel_->InvokeMethod("onMaximizedChanged",
                         std::make_unique<flutter::EncodableValue>(args));
}

LRESULT CaptionHost::HandleNcCalcSize(WPARAM wparam, LPARAM lparam) {
  // wparam == FALSE：调用方给的是目标矩形而不是 NCCALCSIZE_PARAMS，
  // 这种情况走系统默认处理。
  if (wparam == FALSE) {
    return ::DefWindowProc(top_level_, WM_NCCALCSIZE, wparam, lparam);
  }

  auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);

  // 先让系统按标准规则算一遍。
  //
  // 为什么不自己从零算：左右下三条缩放边框、菜单栏、滚动条等一堆细节都在
  // DefWindowProc 里，自己算很容易在某个 DPI 或主题下算错。这里只做一件事——
  // 把已经算好的客户区上边缘**拉回**窗口上边缘，等于「吃掉整条 caption，
  // 其余一概不动」。
  const RECT original = params->rgrc[0];
  const LRESULT result = ::DefWindowProc(top_level_, WM_NCCALCSIZE, wparam,
                                        lparam);

  if (::IsZoomed(top_level_)) {
    // 最大化时窗口矩形会比工作区大出一圈（边框停到屏幕外）。系统算出的
    // 客户区已经贴在工作区上边缘；若再把上边缘拉到窗口顶，内容会被推出屏幕。
    // 这里保持系统的结果，只把上边缘补回边框宽度——等价于「最大化时客户区
    // 从工作区顶部开始」，和原生行为一致。
    params->rgrc[0].top = original.top + frame_y_px_;
  } else {
    // 还原/最小化：客户区上边缘 = 窗口上边缘，caption 完全消失。
    params->rgrc[0].top = original.top;
  }

  return result;
}

LRESULT CaptionHost::HandleNcHitTest(LPARAM lparam) {
  // 一律走系统默认。
  //
  // 顶栏区域已经被子窗口那边的子类过程接管（返回 HTCLIENT 交给 Flutter），
  // 落不到这里；这里只剩左右下三条缩放边框，交给 DefWindowProc 判定即可。
  // 详见 HandleClientMessage 里关于「返回 HTCAPTION 会让 DWM 重绘 NC」的说明。
  return ::DefWindowProc(top_level_, WM_NCHITTEST, 0, lparam);
}

LRESULT CALLBACK CaptionHost::ClientSubclassProc(HWND hwnd,
                                                 UINT message,
                                                 WPARAM wparam,
                                                 LPARAM lparam,
                                                 UINT_PTR subclass_id,
                                                 DWORD_PTR ref_data) {
  auto* self = reinterpret_cast<CaptionHost*>(ref_data);
  if (self != nullptr) {
    if (message == WM_NCHITTEST) {
      if (const std::optional<LRESULT> result =
              self->HandleClientMessage(hwnd, message, lparam)) {
        return *result;
      }
    } else if (message == WM_NCDESTROY) {
      // 子窗口要销毁了：先摘掉子类，再让它继续走销毁流程。
      ::RemoveWindowSubclass(hwnd, &CaptionHost::ClientSubclassProc,
                             subclass_id);
      self->client_ = nullptr;
    }
  }

  // 必须用 DefSubclassProc，**不能**用 DefWindowProc。
  //
  // DefWindowProc 是「默认窗口过程」，它不知道子类链上游还有谁：直接转发
  // 会跳过 FLUTTERVIEW 原本的窗口过程，引擎就再也收不到鼠标、键盘、触摸
  // 消息——界面照常绘制，但所有元素都点不动。
  // DefSubclassProc 会把消息交给子类链上的下一个过程（也就是原来的
  // 窗口过程），这才是子类化应有的转发方式。
  return ::DefSubclassProc(hwnd, message, wparam, lparam);
}

std::optional<LRESULT> CaptionHost::HandleClientMessage(HWND hwnd,
                                                        UINT message,
                                                        LPARAM lparam) {
  if (message != WM_NCHITTEST) {
    return std::nullopt;
  }

  POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
  ::ScreenToClient(hwnd, &pt);

  // 顶栏整条都返回 HTCLIENT，交给 Flutter。
  //
  // 为什么连空白处也不返回 HTCAPTION
  // ================================
  // 实测：只要**任何**一处返回 HTCAPTION，Windows 就把这条区域当作真正的
  // 标题栏，并在鼠标进入时用 DWM 重绘原生 caption —— 整条被涂成系统标题栏
  // 颜色（本机实测从应用背景 (6,7,10) 变成 (181,181,182)，横跨整个窗口
  // 宽度），盖住 Flutter 画的内容，并且这期间的鼠标消息也不再送给 Flutter，
  // 于是按钮点不动、悬停高亮也不对。DWMNCRP_DISABLED 挡不住这条。
  //
  // 所以顶栏对外始终是「普通客户区」，视觉与交互完全由 Flutter 负责；
  // 拖拽移动由 Dart 检测到拖动后调 startDragMove，再在原生侧用
  // WM_NCLBUTTONDOWN/HTCAPTION 启动系统标准拖拽（贴边吸附、Win+方向键
  // 都还在）。
  (void)pt;
  return HTCLIENT;
}

void CaptionHost::HandleSetEnabled(
    const flutter::MethodCall<flutter::EncodableValue>& method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  bool enabled = false;
  if (const auto* args =
          std::get_if<flutter::EncodableMap>(method_call.arguments())) {
    const auto it = args->find(flutter::EncodableValue("enabled"));
    if (it != args->end()) {
      if (const auto* value = std::get_if<bool>(&it->second)) {
        enabled = *value;
      }
    }
  }

  // 关闭时什么都不做：窗口创建时本来就没安装，不存在需要回退的状态。
  // 运行中改设置一律要重启才生效（原生标题栏已经画在窗口上了）。
  if (enabled) {
    Install();
  }
  result->Success();
}

void CaptionHost::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  const std::string& method = method_call.method_name();

  if (method == "setEnabled") {
    HandleSetEnabled(method_call, std::move(result));
    return;
  }

  if (method == "getMetrics") {
    UpdateMetrics();
    flutter::EncodableMap map;
    map[flutter::EncodableValue("captionHeight")] =
        flutter::EncodableValue(caption_height_px_);
    map[flutter::EncodableValue("buttonWidth")] =
        flutter::EncodableValue(button_width_px_);
    result->Success(flutter::EncodableValue(map));
    return;
  }

  if (method == "isMaximized") {
    result->Success(flutter::EncodableValue(
        top_level_ != nullptr && ::IsZoomed(top_level_) != FALSE));
    return;
  }

  if (method == "startDragMove") {
    if (top_level_ != nullptr) {
      // 启动系统标准的窗口拖拽。
      //
      // 为什么用 WM_NCLBUTTONDOWN + HTCAPTION 而不是自己跟踪鼠标算位置：
      // 这条路径走的是 Windows 自己的移动循环，贴边吸附（Aero Snap）、
      // 拖到屏幕顶最大化、Win+方向键、以及与 DPI 相关的多显示器处理
      // 全都保持系统原生行为。自己算位置会把这些全部丢掉。
      //
      // 这是「用户已经按住并拖动顶栏」时才调用，所以此时发一条合成的
      // 非客户区左键按下是合适的：系统会接管后续的鼠标捕获与移动，
      // Flutter 那边的这次手势会被自然打断。
      ::ReleaseCapture();
      ::SendMessage(top_level_, WM_NCLBUTTONDOWN, HTCAPTION, 0);
    }
    result->Success();
    return;
  }

  if (method == "minimize") {
    if (top_level_ != nullptr) {
      // 走标准系统命令，而不是 ShowWindow(SW_MINIMIZE)：前者会走完整的
      // 最小化动画与 WM_SYSCOMMAND 链路，和点系统按钮的效果完全一致。
      ::PostMessage(top_level_, WM_SYSCOMMAND, SC_MINIMIZE, 0);
    }
    result->Success();
    return;
  }

  if (method == "toggleMaximize") {
    if (top_level_ != nullptr) {
      // 已最大化时再点最大化按钮应当还原，这与系统按钮的行为一致。
      const WPARAM command = ::IsZoomed(top_level_) ? SC_RESTORE : SC_MAXIMIZE;
      ::PostMessage(top_level_, WM_SYSCOMMAND, command, 0);
    }
    result->Success();
    return;
  }

  if (method == "close") {
    if (top_level_ != nullptr) {
      // 发 WM_CLOSE 而不是 DestroyWindow：这样会完整经过 runner 已有的
      // 关闭流程（落盘 → 退出，或按设置隐藏到托盘），
      // 与点系统关闭按钮、点托盘「退出」之外的关闭路径完全一致。
      ::PostMessage(top_level_, WM_CLOSE, 0, 0);
    }
    result->Success();
    return;
  }

  result->NotImplemented();
}
