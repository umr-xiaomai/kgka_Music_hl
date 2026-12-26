#pragma comment(lib, "windowsapp")

#include "include/just_audio_windows/just_audio_windows_plugin.h"

// This must be included before many other Windows headers.
#include <windows.h>

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <map>
#include <memory>
#include <sstream>

#include "platform_thread.hpp"
#include "player.hpp"
#include "player_thread.hpp"

using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

// static std::unordered_map<std::string, AudioPlayer> players;
std::vector<std::unique_ptr<AudioPlayer>> players_;

// Marshals WinRT event callbacks onto the platform thread. Shared by every
// player, and destroyed after all of them (see ~JustAudioWindowsPlugin) so a
// player can never outlive the dispatcher it posts to.
std::shared_ptr<PlatformThreadDispatcher> dispatcher_;

// Owns every MediaPlayer. Created before the players and destroyed after them.
std::shared_ptr<PlayerThread> player_thread_;

class JustAudioWindowsPlugin : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows *registrar);

  JustAudioWindowsPlugin();

  virtual ~JustAudioWindowsPlugin();

 private:
  // Called when a method is called on this plugin's channel from Dart.
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue> &method_call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
      flutter::BinaryMessenger* messenger);
  // Loops through cameras and returns camera
  // with matching camera_id or nullptr.
  AudioPlayer* GetPlayerByPlayerId(std::string id);

  // Disposes camera by camera id.
  void DisposePlayerByPlayerId(std::string id);
};

// static
void JustAudioWindowsPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows *registrar) {
  auto channel =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          registrar->messenger(), "com.ryanheise.just_audio.methods",
          &flutter::StandardMethodCodec::GetInstance());

  dispatcher_ = std::make_shared<PlatformThreadDispatcher>();
  player_thread_ = std::make_shared<PlayerThread>();

  auto plugin = std::make_unique<JustAudioWindowsPlugin>();

  channel->SetMethodCallHandler(
      [plugin_pointer = plugin.get(), messenger_pointer = registrar->messenger()](const auto &call, auto result) {
        plugin_pointer->HandleMethodCall(call, std::move(result), std::move(messenger_pointer));
      });

  registrar->AddPlugin(std::move(plugin));
}

JustAudioWindowsPlugin::JustAudioWindowsPlugin() {}

JustAudioWindowsPlugin::~JustAudioWindowsPlugin() {
  // players_ has static storage, so without this the players are destroyed at
  // process exit — after the plugin and after the dispatcher they post to. Tear
  // them down here instead, while the dispatcher is still alive, then release it.
  // The plugin is destroyed as the engine shuts down, when the messenger can no
  // longer take calls, so the players must not unregister their channels.
  //
  // Teardown must happen HERE, on the platform thread, not on the player
  // thread: MediaPlayer and the SMTC window it creates belong to this
  // apartment (see AudioPlayer's constructor). Close() sends a message to that
  // window and waits for its owner to pump it; from the player thread that is
  // this thread, which PostAndWait() blocks without pumping. Observed: the
  // 10 s PostAndWait() timeout fires twice, then ~PlayerThread's join() never
  // returns and the process lingers with no window (2026-12-26).
  // The barrier first lets an in-flight Source() finish before its MediaPlayer
  // goes away; every other call already runs inline on this thread.
  if (player_thread_) {
    player_thread_->PostAndWait([] {});
  }
  for (auto& player : players_) {
    player->DisposeForEngineShutdown();
  }
  players_.clear();
  player_thread_.reset();
  dispatcher_.reset();
}

void JustAudioWindowsPlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue> &method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
    flutter::BinaryMessenger* messenger) {
  const auto* args =std::get_if<flutter::EncodableMap>(method_call.arguments());
  if (args) {
    if (method_call.method_name().compare("init") == 0) {
      const auto* id = std::get_if<std::string>(ValueOrNull(*args, "id"));
      if (!id) {
        return result->Error("argument_error", "id argument missing");
      }
      auto player = std::make_unique<AudioPlayer>(*id, messenger, dispatcher_,
                                                  player_thread_);
      players_.push_back(std::move(player));
      result->Success();
    } else if (method_call.method_name().compare("disposePlayer") == 0) {
      const auto* id = std::get_if<std::string>(ValueOrNull(*args, "id"));
      if (!id) {
        return result->Error("argument_error", "id argument missing");
      }
      const std::string player_id = *id;
      // Destroying the player closes the MediaPlayer, which belongs to this
      // (platform) thread's apartment -- so Close() must run here, with the
      // message loop alive. See the destructor for why the player thread
      // deadlocks. The barrier waits for an in-flight Source() first.
      player_thread_->PostAndWait([] {});
      DisposePlayerByPlayerId(player_id);
      result->Success(flutter::EncodableMap());
    } else if (method_call.method_name().compare("disposeAllPlayers") == 0) {
      player_thread_->PostAndWait([] {});
      players_.clear();
      result->Success(flutter::EncodableMap());
    } else {
      result->NotImplemented();
    }
  } else {
    result->NotImplemented();
  }
}

AudioPlayer* JustAudioWindowsPlugin::GetPlayerByPlayerId(std::string id) {
  for (auto it = begin(players_); it != end(players_); ++it) {
    if ((*it)->HasPlayerId(id)) {
      return it->get();
    }
  }
  return nullptr;
}

void JustAudioWindowsPlugin::DisposePlayerByPlayerId(std::string id) {
  for (auto it = begin(players_); it != end(players_); ++it) {
    if ((*it)->HasPlayerId(id)) {
      players_.erase(it);
      return;
    }
  }
}

}  // namespace

void JustAudioWindowsPluginRegisterWithRegistrar(
    FlutterDesktopPluginRegistrarRef registrar) {
  JustAudioWindowsPlugin::RegisterWithRegistrar(
      flutter::PluginRegistrarManager::GetInstance()
          ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));
}
