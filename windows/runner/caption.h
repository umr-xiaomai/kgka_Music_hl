#ifndef RUNNER_CAPTION_H_
#define RUNNER_CAPTION_H_

#include <windows.h>

#include <memory>
#include <optional>

#include "flutter/binary_messenger.h"
#include "flutter/encodable_value.h"
#include "flutter/method_channel.h"
#include "flutter/standard_method_codec.h"

// 把 Windows 原生标题栏「下沉」进窗口内部。
//
// 背景
// ====
//
// 原生 caption 是一条 31px 高的纯黑横带（Win10 无法改色，实测
// DwmSetWindowAttribute(DWMWA_CAPTION_COLOR) 在本机返回 E_INVALIDARG，该属性
// 是 Win11 22000+ 才有的）。它和下方的应用顶栏构成两条平行横带，视觉上很突兀。
//
// 做法
// ====
//
// 把 caption 从「非客户区」变成「客户区」：在 WM_NCCALCSIZE 里只把客户区上边缘
// 拉回窗口上边缘，左右下三条缩放边框保持系统默认。由 Flutter 在窗口顶部绘制
// 一条同样高度的透明顶栏，里面画三个窗口按钮。窗口总高度、按钮位置、按钮行为
// 都保持不变，只是那一条从「系统画的带」变成「应用画的带」。
//
// 为什么顶栏不返回 HTCAPTION / HTMINBUTTON 等命中码
// ==============================================
//
// 直觉做法是让 WM_NCHITTEST 返回各类 HT* 命中码，把交互交回系统。实测
// （独立探针，Win10 22H2 19045.7291）：
//
//   * 只要有一处返回 HTCAPTION，鼠标进入时 DWM 会把原生 caption 重绘出来：
//     整条被涂成系统标题栏颜色（本机实测从应用背景 (6,7,10) 变成 (181,181,182)），
//     盖住 Flutter 画的内容，而且这期间鼠标消息不再送给 Flutter，按钮点不动、
//     悬停高亮也不对。DWMNCRP_DISABLED 挡不住这条。
//   * 返回 HTMINBUTTON / HTMAXBUTTON 时，系统认为「应用要自己管这两个按钮」，
//     不再自己发 SC_MINIMIZE / SC_MAXIMIZE，紧跟着只来一条
//     WM_CAPTURECHANGED(new=NULL) 就没有下文。HTCLOSE 不受影响。
//
// 所以顶栏整条对外都是普通客户区（HTCLIENT），视觉与交互完全交给 Flutter：
//
//   * 最小化 / 最大化 / 关闭：按钮点击经方法通道调 minimize / toggleMaximize /
//     close；原生分别 PostMessage WM_SYSCOMMAND(SC_MINIMIZE / SC_MAXIMIZE /
//     SC_RESTORE) 与 WM_CLOSE，与点系统按钮走同一条链路。
//   * 拖拽移动：Flutter 检测到按住并移动超过阈值后调 startDragMove；原生
//     ReleaseCapture 后发一条合成的 WM_NCLBUTTONDOWN(HTCAPTION)，交给 Windows
//     自己的窗口移动循环（贴边吸附、Win+方向键、多显示器 DPI 处理都保留）。
//   * 双击最大化/还原：Flutter 的 GestureDetector 双击调 toggleMaximize。
//   * 非最大化时左/右/下三边缩放边框：仍在客户区之外的非客户区里，由顶层
//     窗口的 DefWindowProc 判定（见 HandleNcHitTest）；上边缘并入客户区，
//     让给顶栏拖拽，因此非最大化时上边缘不可缩放（最大化四边本就不可缩放）。
//
// 职责边界
// ========
//
// * 原生只管几何、客户区裁切（去掉 caption）、按钮的最终动作。
// * 顶栏与按钮的外观由 Flutter 绘制（要透出应用自己的极光背景，原生画不出来）。
// * 两边必须用同一套几何：高度由原生按系统度量算出（96 DPI 下 31px），
//   按钮槽宽固定 46 逻辑像素。Dart 通过 getMetrics 读取，不自己猜。
class CaptionHost {
 public:
  // top_level: 顶层窗口（接收 WM_NCCALCSIZE / WM_NCHITTEST / WM_SIZE 等消息）。
  // messenger: 引擎的 BinaryMessenger，用于注册 caption 方法通道。
  CaptionHost(HWND top_level, flutter::BinaryMessenger* messenger);
  ~CaptionHost();

  CaptionHost(const CaptionHost&) = delete;
  CaptionHost& operator=(const CaptionHost&) = delete;

  // 真正的去 caption 动作。
  //
  // 必须在窗口已创建、客户区已就绪之后调用：它要触发一次非客户区重算
  // （SWP_FRAMECHANGED），让系统按新的 WM_NCCALCSIZE 规则重算客户区。
  //
  // 「透明窗口顶栏」是设置项，默认关闭：关闭时本方法不被调用，窗口保持
  // 系统原生标题栏，与改动前完全一致。由 Dart 在读到设置后通过 setEnabled
  // 下发，因此窗口创建时**不**自动安装。
  void Install();

  // 顶层窗口的消息从这里进来。
  //
  // 返回有值表示已消费该消息，调用方必须直接返回这个结果。
  std::optional<LRESULT> HandleMessage(UINT message, WPARAM wparam,
                                       LPARAM lparam);

 private:
  // 按窗口当前 DPI（或显式给定的 DPI）重算系统度量。每次用到都现算，
  // 这样跨显示器拖动、系统缩放变化后不需要额外的失效逻辑。
  void UpdateMetrics(UINT dpi = 0);

  LRESULT HandleNcCalcSize(WPARAM wparam, LPARAM lparam);
  LRESULT HandleNcHitTest(LPARAM lparam);

  // setEnabled：是否启用透明顶栏。
  //
  // 启用时才调用 Install()。关闭时什么都不做——窗口创建时本来就没有安装，
  // 而运行中改设置必须重启才生效（原生标题栏已经画在窗口上了）。
  void HandleSetEnabled(
      const flutter::MethodCall<flutter::EncodableValue>& method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // 窗口最大化状态变化时通知 Dart 换「最大化/还原」图标。
  //
  // 只在状态真的变了才发：WM_SIZE 在拖拽缩放时会连续触发几十次，
  // 每次都跨通道通信既浪费也会让 Dart 侧反复 setState。
  void NotifyMaximizedChanged();

  // DPI 变化后把新的度量推给 Dart。
  //
  // 顶栏高度和按钮宽度都是按 DPI 算出来的物理像素：跨显示器拖动（100% →
  // 150%）或改系统缩放后，原生这边已经重算，但 Dart 侧的 CaptionMetrics
  // 还是旧值，顶栏会按旧高度布局 —— 出现空隙或压住内容。只在度量真的变了
  // 才发，避免 WM_DPICHANGED 连续触发时的无谓通信。
  void NotifyMetricsChanged();

  HWND top_level_ = nullptr;

  int caption_height_px_ = 0;
  int button_width_px_ = 0;
  int frame_y_px_ = 0;
  UINT dpi_ = USER_DEFAULT_SCREEN_DPI;

  // 上一次推送过的度量，用于 NotifyMetricsChanged 去重。
  int last_notified_caption_height_px_ = 0;
  int last_notified_button_width_px_ = 0;
  UINT last_notified_dpi_ = 0;

  bool installed_ = false;

  // 上一次已知的最大化状态。初值由 Install() 时按实际窗口状态初始化，
  // 因此第一次 WM_SIZE 不会误报。
  bool last_maximized_ = false;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_CAPTION_H_
