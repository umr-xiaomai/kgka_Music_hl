#ifndef RUNNER_SHORT_PATH_H_
#define RUNNER_SHORT_PATH_H_

#include <flutter/binary_messenger.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>

// 把含非 ASCII 字符的本地路径转换成 Windows 8.3 短路径（全 ASCII）。
//
// 为什么需要：just_audio_windows 的原生 loadSource() 最终调用
// MediaSource::CreateFromUri(Uri(TO_WIDESTRING(...)))，而 WinRT 的 Uri 在这里
// 按系统 ANSI 代码页解释字符串。中文系统（CP936）下 UTF-8 的中文会被拆成
// 乱码字节，于是报 ERROR_FILE_NOT_FOUND。短路径是纯 ASCII，能绕开这一点。
//
// 局限：卷上可能禁用 8.3 名称（fsutil 8dot3name set 0），此时
// GetShortPathNameW 返回的长度不足以容纳短名，或短名里仍含非 ASCII 字符。
// 这两种情况都返回空串，由 Dart 侧回退到别名方案。
class ShortPath {
 public:
  explicit ShortPath(flutter::BinaryMessenger* messenger);
  ~ShortPath();

  // 注册方法通道。必须在引擎 messenger 可用之后调用。
  void Install();

 private:
  // 处理 getShortPath 调用。
  //
  // 入参：path（UTF-8 的完整路径）。
  // 返回：{ "path": <短路径> }；不可用时 path 为空串。
  //
  // 判定「可用」的条件：短路径非空、长度小于长路径（确实生成了短名）、
  // 且短路径中不含非 ASCII 字符。
  std::string GetShortPath(const std::string& utf8_path) const;

  flutter::BinaryMessenger* messenger_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_SHORT_PATH_H_
