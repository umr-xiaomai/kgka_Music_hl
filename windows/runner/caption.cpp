#include "caption.h"

#include <string>

#include "flutter/encodable_value.h"

namespace {

// 每个窗口按钮的逻辑宽度（96 DPI 下的像素）。
//
// 为什么用固定值而不是 SM_CXSIZE：系统按钮宽度在 Win10/Win11 上分别是
// 44/46 左右，且会随主题微调；而这条顶栏是本应用自己画的，用固定值才能
// 保证 Flutter 画出来的按钮在各系统上宽度一致。
// 46 是 Win11 的取值，也是最常见的桌面应用手感。
constexpr int kButtonWidthDip = 46;

// 把 DIP 换算成当前 DPI 的物理像素。
int DipToPx(int dip, UINT dpi) {
  return ::MulDiv(dip, static_cast<int>(dpi), USER_DEFAULT_SCREEN_DPI);
}

}  // namespace

CaptionHost::CaptionHost(HWND top_level, flutter::BinaryMessenger* messenger)
    : top_level_(top_level) {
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
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
}

void CaptionHost::UpdateMetrics(UINT dpi) {
  // 每次现算：跨显示器拖动或系统缩放变化后自动跟随，不需要额外的失效逻辑。
  // 拿不到 DPI 时（窗口还没建好）退回系统 DPI，不会算出 0。
  if (dpi == 0) {
    dpi = top_level_ != nullptr ? ::GetDpiForWindow(top_level_) : 0;
  }
  if (dpi == 0) {
    dpi = ::GetDpiForSystem();
  }
  if (dpi == 0) {
    dpi = USER_DEFAULT_SCREEN_DPI;
  }
  dpi_ = dpi;

  // caption 高度 = 标题栏 + 上边框 + 内边距，与系统原生的那条带完全等高。
  // 96 DPI 下是 23 + 4 + 4 = 31，和实测的运行中窗口一致。
  caption_height_px_ = ::GetSystemMetricsForDpi(SM_CYCAPTION, dpi) +
                       ::GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) +
                       ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);

  button_width_px_ = DipToPx(kButtonWidthDip, dpi);

  frame_y_px_ = ::GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) +
                ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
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
}

std::optional<LRESULT> CaptionHost::HandleMessage(UINT message,
                                                  WPARAM wparam,
                                                  LPARAM lparam) {
  // 未启用（设置关闭 / 还没收到 setEnabled）：一条消息都不接管。
  //
  // 这一层必须挡住：WM_NCCALCSIZE 一旦放行，系统算出的客户区上边缘就会被
  // 拉回窗口顶，等于把原生标题栏去掉——那正是「设置关闭」时不该发生的事。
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
      // 直接取消息里的新 DPI：此刻 Win32Window 尚未按 suggested rect 调整窗口，
      // 而且 Dart 侧 FlutterView 的 DPR 可能还没更新，必须把新 DPI 一并推给 Dart。
      UpdateMetrics(HIWORD(wparam));
      NotifyMetricsChanged();
      return std::nullopt;
      // 原生这边已经重算，Dart 侧的 CaptionMetrics 还是旧值，必须推过去，
      // 否则顶栏会按旧高度布局（留空隙或压住内容）。
      NotifyMetricsChanged();
      return std::nullopt;

    case WM_SIZE:
      // 窗口尺寸变化后「最大化/还原」状态可能已经改变，要通知 Dart 换图标。
      //
      // 为什么不在点击按钮时就通知：最大化还可能是拖到屏幕顶边、双击顶栏、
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

void CaptionHost::NotifyMetricsChanged() {
  if (!channel_) {
    return;
  }
  // 只有度量或 DPI 真的变了才跨通道推送，避免连续 DPI/尺寸消息反复 setState。
  if (caption_height_px_ == last_notified_caption_height_px_ &&
      button_width_px_ == last_notified_button_width_px_ &&
      dpi_ == last_notified_dpi_) {
    return;
  }
  last_notified_caption_height_px_ = caption_height_px_;
  last_notified_button_width_px_ = button_width_px_;
  last_notified_dpi_ = dpi_;

  // 用与 getMetrics 相同的字段名，Dart 侧可以直接复用解析逻辑。
  flutter::EncodableMap args;
  args[flutter::EncodableValue("captionHeight")] =
      flutter::EncodableValue(caption_height_px_);
  args[flutter::EncodableValue("buttonWidth")] =
      flutter::EncodableValue(button_width_px_);
  args[flutter::EncodableValue("dpi")] = flutter::EncodableValue(dpi_);
  channel_->InvokeMethod("onMetricsChanged",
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
  const LRESULT result =
      ::DefWindowProc(top_level_, WM_NCCALCSIZE, wparam, lparam);

  if (::IsZoomed(top_level_)) {
    // 最大化时窗口矩形会比工作区大出一圈（边框停到屏幕外）。系统算出的
    // 客户区已经贴在工作区上边缘；若再把上边缘拉到窗口顶，内容会被推出屏幕。
    // 这里把上边缘补回边框宽度——等价于「最大化时客户区从工作区顶部开始」，
    // 和原生行为一致。
    params->rgrc[0].top = original.top + frame_y_px_;
  } else {
    // 还原/最小化：客户区上边缘 = 窗口上边缘，caption 完全消失。
    params->rgrc[0].top = original.top;
  }

  return result;
}

LRESULT CaptionHost::HandleNcHitTest(LPARAM lparam) {
  // 顶栏整条是客户区，鼠标落在上面时系统问的是 FlutterView 子窗口，轮不到
  // 这里；能到这里的只有客户区外侧的左右下缩放边框。交给 DefWindowProc 按
  // 屏幕坐标判定 HTLEFT / HTRIGHT / HTBOTTOM 等命中码即可。
  return ::DefWindowProc(top_level_, WM_NCHITTEST, 0, lparam);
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
    map[flutter::EncodableValue("dpi")] = flutter::EncodableValue(dpi_);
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
      // 发 WM_CLOSE 而不是 DestroyWindow：这样会完整经过窗口原有的关闭流程
      // （WM_CLOSE → Win32Window 的默认处理 → DestroyWindow），
      // 与点系统关闭按钮的行为完全一致。
      ::PostMessage(top_level_, WM_CLOSE, 0, 0);
    }
    result->Success();
    return;
  }

  result->NotImplemented();
}
