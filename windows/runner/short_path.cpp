#include "short_path.h"

#include <windows.h>

#include <vector>

namespace {

// UTF-8 → UTF-16。
std::wstring Widen(const std::string& utf8) {
  if (utf8.empty()) return std::wstring();
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) return std::wstring();
  std::wstring wide(static_cast<size_t>(needed), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        wide.data(), needed);
  return wide;
}

// UTF-16 → UTF-8。
std::string Narrow(const std::wstring& wide) {
  if (wide.empty()) return std::string();
  const int needed = ::WideCharToMultiByte(CP_UTF8, 0, wide.data(),
                                            static_cast<int>(wide.size()),
                                            nullptr, 0, nullptr, nullptr);
  if (needed <= 0) return std::string();
  std::string utf8(static_cast<size_t>(needed), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                        utf8.data(), needed, nullptr, nullptr);
  return utf8;
}

// 是否全 ASCII。短路径必须满足这一点才有意义。
bool IsAscii(const std::wstring& text) {
  for (const wchar_t unit : text) {
    if (unit > 127) return false;
  }
  return true;
}

}  // namespace

ShortPath::ShortPath(flutter::BinaryMessenger* messenger)
    : messenger_(messenger) {}

ShortPath::~ShortPath() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
}

void ShortPath::Install() {
  channel_ = std::make_unique<
      flutter::MethodChannel<flutter::EncodableValue>>(
      messenger_, "kgka_music_hl/short_path",
      &flutter::StandardMethodCodec::GetInstance());

  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "getShortPath") {
          result->NotImplemented();
          return;
        }
        const auto* args =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (args == nullptr) {
          result->Error("bad_args", "expected a map argument");
          return;
        }
        const auto path_it = args->find(flutter::EncodableValue("path"));
        if (path_it == args->end()) {
          result->Error("bad_args", "missing 'path'");
          return;
        }
        const auto* utf8_path =
            std::get_if<std::string>(&path_it->second);
        if (utf8_path == nullptr) {
          result->Error("bad_args", "'path' must be a string");
          return;
        }

        flutter::EncodableMap reply;
        reply[flutter::EncodableValue("path")] =
            flutter::EncodableValue(GetShortPath(*utf8_path));
        result->Success(flutter::EncodableValue(std::move(reply)));
      });
}

std::string ShortPath::GetShortPath(const std::string& utf8_path) const {
  const std::wstring wide = Widen(utf8_path);
  if (wide.empty()) return std::string();

  // 第一次调用只取所需缓冲区长度（不含结尾 NUL）。
  const DWORD needed =
      ::GetShortPathNameW(wide.c_str(), nullptr, 0);
  if (needed == 0) return std::string();

  std::vector<wchar_t> buffer(needed + 1, L'\0');
  const DWORD written =
      ::GetShortPathNameW(wide.c_str(), buffer.data(),
                          static_cast<DWORD>(buffer.size()));
  if (written == 0 || written >= buffer.size()) {
    // written >= buffer.size() 说明缓冲区仍不够；按失败处理。
    return std::string();
  }

  const std::wstring short_path(buffer.data(), written);

  // 短名没有真正生成（返回的就是长路径）或仍含非 ASCII：都不可用。
  if (short_path.empty() || !IsAscii(short_path)) return std::string();
  if (short_path == wide) return std::string();

  return Narrow(short_path);
}
