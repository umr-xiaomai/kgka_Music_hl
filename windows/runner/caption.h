#ifndef RUNNER_CAPTION_H_
#define RUNNER_CAPTION_H_

#include <windows.h>

#include <optional>
#include <string>

#include "flutter/binary_messenger.h"
#include "flutter/encodable_value.h"
#include "flutter/method_channel.h"
#include "flutter/standard_method_codec.h"

// 把 Windows 原生标题栏「下沉」进窗口内部。
//
// 目标
// ====
//
// 原生 caption 是一条 31px 高的纯黑横带（Win10 无法改色，实测
// DwmSetWindowAttribute(DWMWA_CAPTION_COLOR) 在本机返回 E_INVALIDARG），
// 它和下方的应用顶栏构成两条平行横带，视觉上很突兀。
//
// 做法：把 caption 从「非客户区」变成「客户区」，由 Flutter 在窗口内部
// 绘制一条同样高度的透明顶栏，窗口按钮画在里面。窗口的总高度、按钮位置、
// 按钮行为都保持不变，只是那一条从「系统画的带」变成「应用画的带」。
//
// 为什么不能只靠「命中测试交回系统」
// ================================
//
// 直觉做法是：去掉 caption，然后在 WM_NCHITTEST 里按位置返回
// HTCAPTION / HTMINBUTTON / HTMAXBUTTON / HTCLOSE，让系统照旧处理。
// 实测（独立探针，真实 SendInput 点击，Win10 22H2 19045.7291）：
//
//   配置                                         MIN   MAX   CLOSE  双击标题栏
//   ------------------------------------------   ---   ---   -----  ----------
//   基线（完全不动原生窗口）                      ✓     ✓     ✓      ✓
//   只覆盖 WM_NCHITTEST                          ✗     ✗     ✓      ✓
//   去 caption + 覆盖命中测试                     ✗     ✗     ✓      ✓
//   上面再加「第一次 NCCALCSIZE 放行」            ✗     ✗     ✓      ✓
//   去 caption + 命中测试 + 自己发 SC_MIN/MAX     ✓     ✓     ✓      ✓
//
// 规律：只要窗口过程返回了 HTMINBUTTON / HTMAXBUTTON，系统就不再自己发
// SC_MINIMIZE / SC_MAXIMIZE —— 它认为「应用要自己管这两个按钮」，
// 紧跟着只来一条 WM_CAPTURECHANGED(new=NULL) 就没有下文。
// HTCLOSE 不受影响，所以关闭、拖拽移动、双击最大化、右键系统菜单
// 仍然完整地由系统负责。
//
// 因此这里按交互类型分工：
//
//   * 拖拽移动 / 双击最大化 / 右键系统菜单 / 边缘缩放 —— 交回系统
//   * 关闭按钮 —— 交回系统（系统收到 HTCLOSE 会立刻发 SC_CLOSE）
//   * 最小化 / 最大化 —— 由本类转发 WM_SYSCOMMAND，结果与系统按钮一致
//
// 第二个必须解决的现实问题：FlutterView 子窗口
// ==========================================
//
// 引擎在客户区里放了 FLUTTERVIEW 子窗口并铺满（实测与客户区完全重合）。
// 系统做命中测试从最深的子窗口开始问，子窗口返回 HTCLIENT 就轮不到顶层
// 窗口，顶层写的 WM_NCHITTEST 一条都不会被问到。
//
// 所以本类用 SetWindowSubclass 给 FLUTTERVIEW 挂一个子类过程，在
// 「顶栏区域」和「四周缩放边框」返回 HTTRANSPARENT，让系统继续问顶层。
// 实测确认：子窗口返回 HTTRANSPARENT 后，顶层的 WM_NCHITTEST 立刻被调用，
// 并且返回 HTCAPTION 后拖拽、双击都照常生效。
//
// 职责边界
// ========
//
// * 原生只管几何、命中测试、按钮的最终动作。
// * 顶栏与按钮的「外观」由 Flutter 绘制（要透出应用自己的极光背景，
//   原生画不出来）。
// * 因此两边必须用同一套几何：高度由原生按系统度量算出（96 DPI 下 31px），
//   按钮槽宽是固定的 46 逻辑像素。Dart 通过 getMetrics 读取，不自己猜。
class CaptionHost {
 public:
  // top_level: 顶层窗口（接收 WM_NCCALCSIZE / WM_NCHITTEST）。
  // client: 引擎的 FLUTTERVIEW 子窗口（要被挂子类过程）。
  CaptionHost(HWND top_level,
              HWND client,
              flutter::BinaryMessenger* messenger);
  ~CaptionHost();

  CaptionHost(const CaptionHost&) = delete;
  CaptionHost& operator=(const CaptionHost&) = delete;

  // 真正的去 caption 动作。
  //
  // 必须在窗口已创建、客户区已就绪之后调用：它要改写窗口样式并触发一次
  // 非客户区重算（SWP_FRAMECHANGED），让系统按新规则重算客户区。
  //
  // 「透明窗口顶栏」是设置项，默认关闭：关闭时本方法不被调用，窗口
  // 保持系统原生标题栏，与改动前完全一致。由 Dart 在读到设置后通过
  // setEnabled 下发，因此窗口创建时**不**自动安装。
  void Install();

  // 顶层窗口的消息从这里进来。
  //
  // 返回有值表示已消费该消息，调用方必须直接返回这个结果。
  std::optional<LRESULT> HandleMessage(UINT message,
                                       WPARAM wparam,
                                       LPARAM lparam);

  // 顶栏高度（物理像素）。Dart 侧用它决定预留多少空间。
  int caption_height_px() const { return caption_height_px_; }

  // 按钮槽宽（物理像素）。三个按钮等宽、右对齐。
  int button_width_px() const { return button_width_px_; }

 private:
  // 窗口当前 DPI 下的系统度量。每次用到都重算，这样跨显示器拖动、
  // 系统缩放变化后不需要额外的失效逻辑。
  void UpdateMetrics();

  // 三个按钮的矩形（客户区坐标，物理像素）。
  struct ButtonRects {
    RECT min_btn;
    RECT max_btn;
    RECT close_btn;
  };
  ButtonRects ComputeButtons() const;

  LRESULT HandleNcCalcSize(WPARAM wparam, LPARAM lparam);
  LRESULT HandleNcHitTest(LPARAM lparam);

  // setEnabled：是否启用透明顶栏。
  //
  // 启用时才调用 Install()。关闭时什么都不做 —— 窗口创建时本来就没有安装，
  // 而运行中改设置必须重启才生效（原生标题栏已经画在窗口上了）。
  void HandleSetEnabled(
      const flutter::MethodCall<flutter::EncodableValue>& method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // 子窗口（FLUTTERVIEW）的子类过程需要访问本对象，用静态函数 + 单例指针。
  static LRESULT CALLBACK ClientSubclassProc(HWND hwnd, UINT message,
                                             WPARAM wparam, LPARAM lparam,
                                             UINT_PTR subclass_id,
                                             DWORD_PTR ref_data);
  std::optional<LRESULT> HandleClientMessage(HWND hwnd, UINT message,
                                             LPARAM lparam);

  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  // 窗口最大化状态变化时通知 Dart 换「最大化/还原」图标。
  //
  // 只在状态真的变了才发：WM_SIZE 在拖拽缩放时会连续触发几十次，
  // 每次都跨通道通信既浪费也会让 Dart 侧反复 setState。
  void NotifyMaximizedChanged();

  HWND top_level_ = nullptr;
  HWND client_ = nullptr;

  int caption_height_px_ = 0;
  int button_width_px_ = 0;
  int frame_x_px_ = 0;
  int frame_y_px_ = 0;

  bool installed_ = false;

  // 上一次已知的最大化状态。初值由 Install() 时按实际窗口状态初始化，
  // 因此第一次 WM_SIZE 不会误报。
  bool last_maximized_ = false;

  // 子类过程的 ID，卸载时必须用同一个值。
  static constexpr UINT_PTR kClientSubclassId = 0xCA97;

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_CAPTION_H_
