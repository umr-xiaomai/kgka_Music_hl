#pragma comment(lib, "windowsapp")

#include <atomic>
#include <chrono>
#include <functional>
#include <memory>
#include <stdexcept>

// This must be included before many other Windows headers.
#include <windows.h>

#include <flutter/event_channel.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "platform_thread.hpp"
#include "player_thread.hpp"
#include "uri_utils.hpp"

#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Media.Audio.h>
#include <winrt/Windows.Media.Core.h>
#include <winrt/Windows.Media.Playback.h>
#include <winrt/Windows.System.h>
// One line per method call is useful when working on the plugin and pure noise
// in a shipped app — every setVolume, setSpeed, setPitch, setSkipSilence,
// setLoopMode and setShuffleMode shows up in the user's log. Keep it for debug
// builds, where NDEBUG is not defined. Real errors are logged either way.
#ifndef NDEBUG
#define JAW_TRACE(expr) do { std::cerr << expr << std::endl; } while (0)
#else
#define JAW_TRACE(expr) do { } while (0)
#endif

#define TO_MILLISECONDS(timespan) timespan.count() / 10000
#define TO_MICROSECONDS(timespan) TO_MILLISECONDS(timespan) * 1000

using flutter::EncodableMap;
using flutter::EncodableValue;

using namespace winrt::Windows::Foundation;
using namespace winrt::Windows::Media;

using winrt::Windows::Media::Core::MediaSource;

// Looks for |key| in |map|, returning the associated value if it is present, or
// a nullptr if not.
//
// The variant types are mapped with Dart types in following ways:
// std::monostate       -> null
// bool                 -> bool
// int32_t              -> int
// int64_t              -> int
// double               -> double
// std::string          -> String
// std::vector<uint8_t> -> Uint8List
// std::vector<int32_t> -> Int32List
// std::vector<int64_t> -> Int64List
// std::vector<float>   -> Float32List
// std::vector<double>  -> Float64List
// EncodableList        -> List
// EncodableMap         -> Map
const EncodableValue* ValueOrNull(const EncodableMap& map, const char* key) {
  auto it = map.find(EncodableValue(key));
  if (it == map.end()) {
    return nullptr;
  }
  return &(it->second);
}

// Converts a std::string to std::wstring
auto TO_WIDESTRING = [](std::string string) -> std::wstring {
  if (string.empty()) {
    return std::wstring();
  }
  int32_t target_length =
    ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, string.data(),
      static_cast<int32_t>(string.length()), nullptr, 0);
  if (target_length == 0) {
    return std::wstring();
  }
  std::wstring utf16_string;
  utf16_string.resize(target_length);
  int32_t converted_length =
    ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, string.data(),
      static_cast<int32_t>(string.length()),
      utf16_string.data(), target_length);
  if (converted_length == 0) {
    return std::wstring();
  }
  return utf16_string;
};


class JustAudioEventSink {
public:
  // Prevent copying.
  JustAudioEventSink(JustAudioEventSink const&) = delete;
  JustAudioEventSink& operator=(JustAudioEventSink const&) = delete;

  JustAudioEventSink(flutter::BinaryMessenger* messenger, const std::string& id) {
    auto event_channel =
      std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(messenger, id, &flutter::StandardMethodCodec::GetInstance());

    auto event_handler = std::make_unique<flutter::StreamHandlerFunctions<>>(
      [self = this](const EncodableValue* arguments, std::unique_ptr<flutter::EventSink<>>&& events) -> std::unique_ptr<flutter::StreamHandlerError<>> {
      self->sink = std::move(events);
      return nullptr;
    }, [self = this](const EncodableValue* arguments) -> std::unique_ptr<flutter::StreamHandlerError<>> {
      self->sink.reset();
      return nullptr;
    });

    event_channel->SetStreamHandler(std::move(event_handler));
  }

  void Success(const EncodableValue& event) {
    if (sink) {
      sink->Success(event);
    }
  }

  void Error(const std::string& error_code,
    const std::string& error_message) {
    if (sink) {
      sink->Error(error_code, error_message);
    }
  }
private:
  std::unique_ptr<flutter::EventSink<>> sink = nullptr;
};

class AudioPlayer {
private:
  // Read from WinRT callback threads, written from the platform thread.
  std::atomic<bool> disposed_{false};
  bool engine_shutting_down_ = false;

  // Whether `load` has ever been handled for this player.
  //
  // WinRT reports MediaPlaybackState::None while a source is being swapped in,
  // not only when nothing is loaded: loadSource starts by clearing the playback
  // list, which fires CurrentItemChanged with no media attached. Reporting that
  // as `idle` tells just_audio the platform has gone away — it responds with
  // _setPlatformActive(false), which aborts the load that is still in flight
  // with PlayerInterruptedException('Loading interrupted') and leaves the app
  // with no audio and no obvious reason why. Before any source has been set,
  // None really does mean idle.
  bool source_set_ = false;

  // Platform-thread reentrancy guard for event broadcasting.
  //
  // WinRT delivers PlaybackStateChanged / CurrentItemChanged on thread-pool
  // threads. Reading MediaPlayer properties from there marshals a synchronous
  // COM call onto the STA that owns the player, while the platform thread may
  // be inside mediaPlayer.Source()/stop()/Close() holding the player's internal
  // lock and pumping messages. The two waits form a deadlock that freezes the
  // whole app (the UI thread never returns from the plugin call).
  //
  // So callbacks only enqueue a broadcast; the state is read exclusively on
  // the platform thread. `method_call_depth_` keeps a posted broadcast from
  // re-entering MediaPlayer while a method call (Source/stop/Close) is still
  // running on this thread; it is replayed right after the outermost call
  // returns. Only the platform thread touches these fields.
  int method_call_depth_ = 0;
  bool broadcast_pending_ = false;

  void Dispose() {
    if (disposed_) return;
    disposed_ = true;
    auto session = mediaPlayer.PlaybackSession();
    session.PlaybackStateChanged(playback_state_token_);
    mediaPlayer.MediaFailed(media_failed_token_);
    mediaPlaybackList.CurrentItemChanged(item_changed_token_);
    mediaPlaybackList.ItemFailed(item_failed_token_);
    // Not at engine shutdown: the messenger's engine is already gone, and
    // unregistering dereferences it. The engine drops its handlers with it.
    if (!engine_shutting_down_) {
      player_channel_->SetMethodCallHandler(nullptr);
    }
    event_sink_.reset();
    data_sink_.reset();
    mediaPlayer.Close();
  }
public:
  std::string id;
  Playback::MediaPlayer mediaPlayer{};
  Playback::MediaPlaybackList mediaPlaybackList{};

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> player_channel_;
  std::unique_ptr<JustAudioEventSink> event_sink_ = nullptr;
  std::unique_ptr<JustAudioEventSink> data_sink_ = nullptr;

  bool buffering_progress_warned_ = false;

  // Drains on the platform thread, and outlives every player (see the plugin's
  // destructor), so holding it raw here would still be safe — the shared_ptr
  // just makes that guarantee local.
  std::shared_ptr<PlatformThreadDispatcher> dispatcher_;

  // Owns the MediaPlayer. Every access to the player -- method calls and event
  // reads -- is funnelled onto this thread so a blocking WinRT call can never
  // wedge the Flutter platform thread (see player_thread.hpp).
  std::shared_ptr<PlayerThread> player_thread_;

  // Runs [task] on the player thread, blocking the caller until it finishes.
  //
  // Only used by method-call handling, which the platform thread must not run
  // inline: `Source()`/`Close()` can pump messages and self-deadlock there.
  // The wait is a plain condition variable on a thread that is not the player
  // thread, so it does not dispatch window messages.
  void RunOnPlayerThread(std::function<void()> task) {
    if (!player_thread_ || player_thread_->on_player_thread()) {
      task();
      return;
    }
    player_thread_->PostAndWait(std::move(task));
  }

  // Liveness token for work posted to the platform thread. A posted task takes
  // a weak_ptr and drops itself if this player was destroyed in the meantime.
  // Checking it is enough because both the drain and this player's destruction
  // happen on the platform thread, so the player cannot go away between the
  // check and the call.
  std::shared_ptr<int> life_ = std::make_shared<int>(0);

  // Runs [task] on the platform thread, or inline if there is nothing to
  // marshal onto — which is what this plugin did everywhere before.
  void OnPlatformThread(std::function<void()> task) {
    if (!dispatcher_ || !dispatcher_->available() ||
        dispatcher_->on_platform_thread()) {
      task();
      return;
    }
    std::weak_ptr<int> life = life_;
    dispatcher_->Post([life, task = std::move(task)]() {
      if (life.expired()) return;
      task();
    });
  }

  // Queues a state broadcast to run on the platform thread. Safe to call from
  // WinRT callback threads: nothing on the MediaPlayer is touched there.
  void ScheduleBroadcast() {
    if (disposed_) return;
    // Callbacks are delivered on the player thread, which owns the session, so
    // reading the state here needs no marshalling. Only the channel write is
    // handed to the platform thread.
    if (player_thread_ && !player_thread_->on_player_thread()) {
      player_thread_->Post([this] {
        if (disposed_) return;
        if (method_call_depth_ > 0) {
          broadcast_pending_ = true;
          return;
        }
        broadcastState();
      });
      return;
    }
    if (method_call_depth_ > 0) {
      broadcast_pending_ = true;
      return;
    }
    broadcastState();
  }

  // Tokens for event unsubscription
  winrt::event_token playback_state_token_{};
  winrt::event_token media_failed_token_{};
  winrt::event_token item_changed_token_{};
  winrt::event_token item_failed_token_{};

public:
  AudioPlayer(std::string idx, flutter::BinaryMessenger* messenger,
              std::shared_ptr<PlatformThreadDispatcher> dispatcher,
              std::shared_ptr<PlayerThread> player_thread) {
    id = idx;
    dispatcher_ = std::move(dispatcher);
    player_thread_ = std::move(player_thread);

    // The player object itself -- channels, event sinks, MediaPlayer -- is
    // created on the platform thread. Only the calls that can block for an
    // unbounded time (Source/Close) are moved to the player thread below.
    //
    // Creating the whole player on the player thread was tried and does not
    // work: the MethodChannel must be registered from the thread that owns the
    // messenger, and registering it elsewhere makes every later method call
    // fail with MissingPluginException.
    CreateOnPlayerThread(idx, messenger);
  }

  void CreateOnPlayerThread(std::string idx, flutter::BinaryMessenger* messenger) {

    // Opt out of the System Media Transport Controls.
    //
    // MediaPlayer.CommandManager.IsEnabled defaults to true, so Windows
    // auto-integrates every player with the SMTC: the OS shows a media flyout
    // and routes hardware media keys straight to mediaPlayer. That is wrong for
    // a platform implementation on two counts. The flyout is blank, because
    // nothing here ever publishes a title, artist or artwork. And a media key
    // moves the native player without telling the Dart side, so just_audio's
    // `playing` — which it updates from our data events — flips underneath the
    // app while the app's own transport state does not, leaving position math
    // and any UI built on it out of sync.
    //
    // Callers that want OS controls should publish them deliberately, which on
    // Flutter means audio_service. Leaving this on takes that choice away.
    mediaPlayer.CommandManager().IsEnabled(false);

    // Set up channels
    player_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        messenger, "com.ryanheise.just_audio.methods." + idx,
        &flutter::StandardMethodCodec::GetInstance()
        );

    player_channel_->SetMethodCallHandler(
      [player = this](const auto& call, auto result) {
      player->HandleMethodCall(call, std::move(result));
    });

    event_sink_ = std::make_unique<JustAudioEventSink>(messenger, "com.ryanheise.just_audio.events." + idx);
    data_sink_ = std::make_unique<JustAudioEventSink>(messenger, "com.ryanheise.just_audio.data." + idx);

    /// Set up event callbacks
    // Playback event
    playback_state_token_ = mediaPlayer.PlaybackSession().PlaybackStateChanged([this](auto, const auto& args) -> void {
      if (disposed_) return;
      ScheduleBroadcast();
    });

    // Player error event
    media_failed_token_ = mediaPlayer.MediaFailed([this](auto, const Playback::MediaPlayerFailedEventArgs& args) -> void {
      if (disposed_) return;
      std::string errorMessage = winrt::to_string(args.ErrorMessage());

      std::cerr << "[just_audio_windows] Media error: " << errorMessage << std::endl;

      auto code = "unknown";

      switch (args.Error()) {
      case Playback::MediaPlayerError::Unknown:
        break;
      case Playback::MediaPlayerError::Aborted:
        code = "aborted";
        break;
      case Playback::MediaPlayerError::NetworkError:
        code = "networkError";
        break;
      case Playback::MediaPlayerError::DecodingError:
        code = "decodingError";
        break;
      case Playback::MediaPlayerError::SourceNotSupported:
        code = "sourceNotSupported";
        break;
      }

      OnPlatformThread([this, code, errorMessage] {
        if (disposed_) return;
        event_sink_->Error(code, errorMessage);
      });
    });

    mediaPlaybackList.MaxPlayedItemsToKeepOpen(2);
    item_changed_token_ = mediaPlaybackList.CurrentItemChanged([this](auto, const auto& args) -> void {
      if (disposed_) return;
      ScheduleBroadcast();
    });
    item_failed_token_ = mediaPlaybackList.ItemFailed([this](auto, const Playback::MediaPlaybackItemFailedEventArgs& args) -> void {
      if (disposed_) return;
      auto error = winrt::hresult_error(args.Error().ExtendedError());

      auto message = winrt::to_string(error.message());

      std::cerr << "[just_audio_windows] Item error: " << message << std::endl;

      auto code = "unknown";

      switch (args.Error().ErrorCode()) {
      case Playback::MediaPlaybackItemErrorCode::Aborted:
        code = "aborted";
        break;
      case Playback::MediaPlaybackItemErrorCode::NetworkError:
        code = "networkError";
        break;
      case Playback::MediaPlaybackItemErrorCode::DecodeError:
        code = "decodeError";
        break;
      case Playback::MediaPlaybackItemErrorCode::SourceNotSupportedError:
        code = "sourceNotSupportedError";
        break;
      case Playback::MediaPlaybackItemErrorCode::EncryptionError:
        code = "encryptionError";
        break;
      }

      OnPlatformThread([this, code, message] {
        if (disposed_) return;
        event_sink_->Error(code, message);
      });
    });
  }

  ~AudioPlayer() {
    Dispose();
  }

  // Disposes the player during engine shutdown, without touching the
  // messenger. Only the plugin's destructor may call this: anywhere else the
  // engine is alive, and the method channel would keep a handler pointing at a
  // destroyed player.
  void DisposeForEngineShutdown() {
    engine_shutting_down_ = true;
    Dispose();
  }

  bool HasPlayerId(std::string playerId) {
    return id == playerId;
  }

  void HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& method_call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result
  ) {
    // Marks a plugin method call in progress on the platform thread. Nested
    // message pumps inside MediaPlayer calls may run posted broadcasts; those
    // are deferred until this call has returned instead of re-entering the
    // player. See ScheduleBroadcast().
    struct MethodCallScope {
      explicit MethodCallScope(AudioPlayer* player) : self(player) {
        self->method_call_depth_++;
      }
      ~MethodCallScope() {
        self->method_call_depth_--;
        if (self->method_call_depth_ == 0 && self->broadcast_pending_ &&
            !self->disposed_) {
          self->broadcast_pending_ = false;
          self->ScheduleBroadcast();
        }
      }
      AudioPlayer* self;
    };

    // The body runs on the platform thread: the method channel belongs to this
    // thread and replies must be sent from it. Only the individual native calls
    // that can block for an unbounded time are handed to the player thread.
    MethodCallScope scope(this);
    const std::string method_name = method_call.method_name();
    const auto* args = std::get_if<flutter::EncodableMap>(method_call.arguments());

    JAW_TRACE("[just_audio_windows] Called " << method_name);

    if (method_name.compare("load") == 0) {
      const auto* audioSourceData = std::get_if<flutter::EncodableMap>(ValueOrNull(*args, "audioSource"));
      const auto* initialPosition = std::get_if<int>(ValueOrNull(*args, "initialPosition"));
      const auto* initialIndex = std::get_if<int>(ValueOrNull(*args, "initialIndex"));

      // Before loadSource, not after: clearing the playback list inside it
      // already broadcasts a state event.
      source_set_ = true;

      // `catch (char* error)` caught nothing: no code here throws a raw string,
      // while createMediaSource throws std::invalid_argument for a source type
      // it does not support, and every WinRT call in this path can throw
      // winrt::hresult_error. An uncaught C++ exception escaping a method-call
      // handler calls std::terminate, so what should have been a catchable Dart
      // error killed the process instead. The seeks moved inside the try for the
      // same reason: they sat outside it, so a WinRT throw from either one had
      // nothing to catch it either.
      try {
        // Source() blocks until the media pipeline accepts the new source, and
        // on this platform it can block indefinitely. Running it on the player
        // thread keeps the Flutter platform thread -- which pumps the window --
        // free, so the UI never freezes.
        RunOnPlayerThread([this, audioSourceData = *audioSourceData] {
          if (disposed_) return;
          loadSource(audioSourceData);
        });

        if (initialIndex != nullptr) {
          seekToItem((uint32_t)*initialIndex);
        }

        if (initialPosition != nullptr) {
          seekToPosition(*initialPosition);
        }
      } catch (const winrt::hresult_error& error) {
        return result->Error("load_error", winrt::to_string(error.message()));
      } catch (const std::exception& error) {
        return result->Error("load_error", error.what());
      } catch (...) {
        return result->Error("load_error", "Unknown error loading the audio source");
      }

      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("play") == 0) {
      if (!disposed_) {
        mediaPlayer.Play();
      }
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("pause") == 0) {
      if (!disposed_) {
        mediaPlayer.Pause();
      }
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setVolume") == 0) {
      const auto* volume = std::get_if<double>(ValueOrNull(*args, "volume"));
      if (!volume) {
        return result->Error("volume_error", "volume argument missing");
      }
      float volumeFloat = (float)*volume;
      if (!disposed_) {
        mediaPlayer.Volume(volumeFloat);
      }
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setSpeed") == 0) {
      const auto* speed = std::get_if<double>(ValueOrNull(*args, "speed"));
      if (!speed) {
        return result->Error("speed_error", "speed argument missing");
      }
      float speedFloat = (float)*speed;
      if (!disposed_) {
        mediaPlayer.PlaybackRate(speedFloat);
      }
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setPitch") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setSkipSilence") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setLoopMode") == 0) {
      const auto* loopModePtr = std::get_if<int32_t>(ValueOrNull(*args, "loopMode"));
      if (loopModePtr == nullptr) {
        return result->Error("loopMode_error", "loopMode argument missing");
      }

      if (!disposed_) {
        switch (*loopModePtr) {
        case 0: // off
          mediaPlayer.IsLoopingEnabled(false);
          mediaPlaybackList.AutoRepeatEnabled(false);
          break;
        case 1: // one
          mediaPlayer.IsLoopingEnabled(true);
          mediaPlaybackList.AutoRepeatEnabled(false);
          break;
        case 2: // all
          mediaPlayer.IsLoopingEnabled(false);
          mediaPlaybackList.AutoRepeatEnabled(true);
          break;
        default:
          return result->Error("loopMode_error", "loopMode is invalid");
        }
      }  
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setShuffleMode") == 0) {
      const auto* shuffleModePtr = std::get_if<int32_t>(ValueOrNull(*args, "shuffleMode"));
      if (shuffleModePtr == nullptr) {
        return result->Error("shuffleMode_error", "shuffleMode argument missing");
      }

      switch (*shuffleModePtr) {
      case 0: // none
        mediaPlaybackList.ShuffleEnabled(false);
        break;
      case 1: // all
        mediaPlaybackList.ShuffleEnabled(true);
        break;
      default:
        return result->Error("shuffleMode_error", "shuffleMode is invalid");
      }

      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setShuffleOrder") == 0) {
      const auto* source = std::get_if<flutter::EncodableMap>(ValueOrNull(*args, "audioSource"));

      setShuffleOrder(*source);

      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setAutomaticallyWaitsToMinimizeStalling") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setCanUseNetworkResourcesForLiveStreamingWhilePaused") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setPreferredPeakBitRate") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("seek") == 0) {
      const auto* index = std::get_if<int>(ValueOrNull(*args, "index"));
      if (index != nullptr) {
        seekToItem((uint32_t)*index);
      }

      const auto* position = ValueOrNull(*args, "position");

      if (position != nullptr && !position->IsNull()) {
        seekToPosition((*position).LongValue());
      }
      
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("concatenatingInsertAll") == 0) {
      const auto* index = std::get_if<int>(ValueOrNull(*args, "index"));
      const auto* children = std::get_if<flutter::EncodableList>(ValueOrNull(*args, "children"));

      auto items = mediaPlaybackList.Items();

      int currentIndex = *index;
      for (auto& child : *children) {
        const auto* childMap = std::get_if<flutter::EncodableMap>(&child);
        auto mediaSource = createMediaPlaybackItem(*childMap);
        auto item = Playback::MediaPlaybackItem(mediaSource);

        items.InsertAt(currentIndex, item);
        currentIndex++;
      }

      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("concatenatingRemoveRange") == 0) {
      const auto* start = std::get_if<int>(ValueOrNull(*args, "startIndex"));
      const auto* end = std::get_if<int>(ValueOrNull(*args, "endIndex")); // Does not include this item

      int startIndex = *start;
      int endIndex = *end;

      auto items = mediaPlaybackList.Items();
      auto size = (int) items.Size();

      if (endIndex > startIndex && startIndex >= 0 && endIndex <= size) {
        int count = endIndex - startIndex;

        for (int i = 0; i < count; i++) {
          // The item to remove should always be located at `startIndex`.
          items.RemoveAt(startIndex);
        }
        return result->Success(flutter::EncodableMap());
      } else {
        return result->Error("concatenatingRemoveRange_error", "invalid range");
      }
    } else if (method_name.compare("concatenatingMove") == 0) {
      const auto* from = std::get_if<int>(ValueOrNull(*args, "currentIndex"));
      const auto* to = std::get_if<int>(ValueOrNull(*args, "newIndex"));

      auto items = mediaPlaybackList.Items();
      auto size = (int) items.Size();

      int currentIndex = *from;
      int newIndex = *to;

      auto item = items.GetAt(currentIndex);

      if (currentIndex >= size || newIndex > size) {
        return result->Error("concatenatingMove_error", "index out of bounds");
      }

      items.RemoveAt(currentIndex);
      items.InsertAt(newIndex, item);
      // Do nothing if the two equals
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("setAndroidAudioAttributes") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("audioEffectSetEnabled") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("androidLoudnessEnhancerSetTargetGain") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("androidEqualizerGetParameters") == 0) {
      result->Success(flutter::EncodableMap());
    } else if (method_name.compare("androidEqualizerBandSetGain") == 0) {
      result->Success(flutter::EncodableMap());
    } else {
      result->NotImplemented();
    }
  }

  void loadSource(const flutter::EncodableMap& source) const& {
    if(disposed_) return;
    auto items = mediaPlaybackList.Items();
    items.Clear(); // Always clear the list since we are resetting

    const std::string* type = std::get_if<std::string>(ValueOrNull(source, "type"));

    if (type->compare("concatenating") == 0) {
      const auto* children = std::get_if<flutter::EncodableList>(ValueOrNull(source, "children"));

      for (auto& child : *children) {
        const auto* childMap = std::get_if<flutter::EncodableMap>(&child);
        auto item = createMediaPlaybackItem(*childMap);
        items.Append(item);
      }

      mediaPlayer.Source(mediaPlaybackList.as<Playback::IMediaPlaybackSource>());
    } else {
      mediaPlayer.Source(createMediaPlaybackItem(source).as<Playback::IMediaPlaybackSource>());
    }
  }

  /**
  * Creates a single MediaPlaybackItem, which can be used directly or inside a list.
  */
  Playback::MediaPlaybackItem createMediaPlaybackItem(const flutter::EncodableMap& source) const& {
    const std::string* type = std::get_if<std::string>(ValueOrNull(source, "type"));

    if (type->compare("clipping") == 0) {
      const auto* child = std::get_if<flutter::EncodableMap>(ValueOrNull(source, "child"));
      auto childSource = createMediaSource(*child);

      const auto* startUs = std::get_if<int32_t>(ValueOrNull(*child, "start"));
      const auto* endUs = std::get_if<int32_t>(ValueOrNull(*child, "end"));

      auto start = 0; // Default to 0
      if (startUs != nullptr) {
        start = *startUs;
      }

      if (endUs != nullptr) {
        // We have a duration limit
        auto duration = *endUs - start;

        return Playback::MediaPlaybackItem(
          childSource,
          TimeSpan(std::chrono::microseconds(start)),
          TimeSpan(std::chrono::microseconds(duration))
        );
      } else {
        return Playback::MediaPlaybackItem(
          childSource,
          TimeSpan(std::chrono::microseconds(start))
        );
      }
    } else {
      return Playback::MediaPlaybackItem(createMediaSource(source));
    }
  }

  /**
  * Creates a single MediaSource.
  */
  MediaSource createMediaSource(const flutter::EncodableMap& source) const {
      const std::string* type = std::get_if<std::string>(ValueOrNull(source, "type"));
      if (type->compare("progressive") == 0 || type->compare("dash") == 0 || type->compare("hls") == 0) {
          const auto* uri = std::get_if<std::string>(ValueOrNull(source, "uri"));
          return MediaSource::CreateFromUri(
              Uri(TO_WIDESTRING(EncodeSpacesInUri(*uri)))
          );
      }
      else {
          throw std::invalid_argument("Source is unsupported or can not be nested: " + *type);
      }
  }


  void broadcastState() {
    try {
      broadcastPlaybackEvent();
    } catch (winrt::hresult_error const& ex) {
      std::cerr << "[just_audio_windows] Broadcast event error: " << winrt::to_string(ex.message()) << std::endl;
    }

    try {
      broadcastDataEvent();
    } catch (winrt::hresult_error const& ex) {
      std::cerr << "[just_audio_windows] Broadcast data error: " << winrt::to_string(ex.message()) << std::endl;
    }
  }

  void broadcastPlaybackEvent() {
    if(disposed_) return;
    auto session = mediaPlayer.PlaybackSession();

    auto eventData = flutter::EncodableMap();

    auto duration = TO_MICROSECONDS(session.NaturalDuration());

    auto now = std::chrono::system_clock::now();

    // Try to get the buffering progress or use 1 if an error occurs
    double bufferingProgress;
    try
    {
      bufferingProgress = session.BufferingProgress();
    }
    catch (...)
    {
      // If an error occurs, log it and use 1 as the buffering progress. Once
      // per player: a source that does not support the property does not start
      // supporting it, so this otherwise repeated on every playback event.
      if (!buffering_progress_warned_) {
        buffering_progress_warned_ = true;
        std::cerr << "[just_audio_windows]: Broadcast playback event error: Error accessing BufferingProgress. Using default value of 1." << std::endl;
      }
      bufferingProgress = 1;
    }

    eventData[flutter::EncodableValue("processingState")] = flutter::EncodableValue(processingState(session.PlaybackState()));
    eventData[flutter::EncodableValue("updatePosition")] = flutter::EncodableValue(TO_MICROSECONDS(session.Position())); //int
    eventData[flutter::EncodableValue("updateTime")] = flutter::EncodableValue(TO_MILLISECONDS(now.time_since_epoch())); //int
    eventData[flutter::EncodableValue("bufferedPosition")] = flutter::EncodableValue((int64_t)(duration * bufferingProgress)); //int
    eventData[flutter::EncodableValue("duration")] = flutter::EncodableValue(duration); //int

    if (mediaPlaybackList.Items().Size() > 0) {
      int64_t currentIndex = mediaPlaybackList.CurrentItemIndex();
      if (currentIndex != 4294967295) { // UINT32_MAX - 1
        eventData[flutter::EncodableValue("currentIndex")] = flutter::EncodableValue(currentIndex); //int
      }
    } else {
      eventData[flutter::EncodableValue("currentIndex")] = flutter::EncodableValue(0); //int
    }

    // Only the channel write is deferred. The payload above is deliberately
    // built on whatever thread the event arrived on: processingState and the
    // position/duration fields read live session state, so building it on the
    // platform thread instead would report whatever WinRT happens to say by the
    // time it gets there. Mid-load that is MediaPlaybackState::None, which maps
    // to `idle`, and just_audio treats an idle event as the platform having gone
    // away and tears the player down under an in-flight load.
    OnPlatformThread([this, eventData = std::move(eventData)] {
      if (disposed_) return;
      event_sink_->Success(eventData);
    });
  }

  int processingState(Playback::MediaPlaybackState state) {
    if(disposed_) return 0;
    auto session = mediaPlayer.PlaybackSession();

    if (state == Playback::MediaPlaybackState::None) {
      // See source_set_: once a source has been set, None is a gap between
      // sources rather than an idle player.
      return source_set_ ? 1 /*loading*/ : 0 /*idle*/;
    } else if (state == Playback::MediaPlaybackState::Opening) {
      return 1; //loading
    } else if (state == Playback::MediaPlaybackState::Buffering) {
      return 2;//buffering
    } else if (session.NaturalDuration().count() > 0 &&
               session.Position().count() == session.NaturalDuration().count()) {
      return 4; //completed
    }
    return 3; //ready
  }

  void broadcastDataEvent() {
    if(disposed_) return;
    auto session = mediaPlayer.PlaybackSession();
    auto eventData = flutter::EncodableMap();

    auto isPlaying = session.PlaybackState() == Playback::MediaPlaybackState::Playing;

    eventData[flutter::EncodableValue("playing")] = flutter::EncodableValue(isPlaying);
    eventData[flutter::EncodableValue("volume")] = flutter::EncodableValue(mediaPlayer.Volume());
    eventData[flutter::EncodableValue("speed")] = flutter::EncodableValue(session.PlaybackRate());
    eventData[flutter::EncodableValue("loopMode")] = flutter::EncodableValue(getLoopMode());
    eventData[flutter::EncodableValue("shuffleMode")] = flutter::EncodableValue(getShuffleMode());

    // As above: payload here, write on the platform thread.
    OnPlatformThread([this, eventData = std::move(eventData)] {
      if (disposed_) return;
      data_sink_->Success(eventData);
    });
  }

  int getLoopMode() {
    if (mediaPlayer.IsLoopingEnabled()) {
      // one
      return 1;
    } else if (mediaPlaybackList.AutoRepeatEnabled()) {
      // all
      return 2;
    } else {
      // pff
      return 0;
    }
  }

  int getShuffleMode() {
    // TODO(bdlukaa): playlists
    return 0;
  }

  flutter::EncodableMap collectIcyMetadata() {
    auto icyData = flutter::EncodableMap();

    // TODO: Icy Metadata
    // mediaPlayer.PlaybackMediaMarkers();

    return icyData;
  }

  /// Transforms a num into positive, if negative
  int negativeToPositive(int num) {
    if (num < 0) { return num * (-1); }
    return num;
  }

  void seekToItem(uint32_t index) {
    if (index >= mediaPlaybackList.Items().Size()) {
      return;
    }

    try {
      mediaPlaybackList.MoveTo(index);
    } catch (winrt::hresult_error const& ex) {
      std::cerr << "[just_audio_windows] Failed to seek to item: " << winrt::to_string(ex.message()) << std::endl;
    }

    // Defer until the enclosing method call returns (see ScheduleBroadcast):
    // MoveTo() is asynchronous and prompting a synchronous state read here can
    // observe a mid-transition session (and re-enter the player).
    ScheduleBroadcast();
  }

  void seekToPosition(int64_t microseconds) {
    if(disposed_) return;
    mediaPlayer.Position(TimeSpan(std::chrono::microseconds(microseconds)));

    ScheduleBroadcast();
  }

  void setShuffleOrder(const flutter::EncodableMap& source) {
    const std::string* type = std::get_if<std::string>(ValueOrNull(source, "type"));
    // const std::string* id = std::get_if<std::string>(ValueOrNull(source, "id"));

    if (type->compare("concatenating") == 0) {
      const auto* shuffleOrder = std::get_if<flutter::EncodableList>(ValueOrNull(source, "shuffleOrder"));

      // A copy of mediaPlaybackList.Items()
      std::vector<Playback::MediaPlaybackItem> itemsCopy {};
      for (auto item : mediaPlaybackList.Items()) {
        itemsCopy.push_back(item);
      }

      // then we apply the suffling to itemsCopy
      for (int i = 0; i < ((int) shuffleOrder->size()); i++) {
        auto item = itemsCopy.at(i);

        auto insertAt = (*shuffleOrder).at(i).LongValue();

        // delete the item at i
        itemsCopy.erase(itemsCopy.begin() + i);
        itemsCopy.insert(itemsCopy.begin() + insertAt, item);
      }

      // and finnaly provide it to the player list
      mediaPlaybackList.SetShuffledItems(itemsCopy);

      itemsCopy.clear();
      itemsCopy.shrink_to_fit();

      const auto* children = std::get_if<flutter::EncodableList>(ValueOrNull(source, "children"));
      for (auto child : *children) {
        setShuffleOrder(std::get<flutter::EncodableMap>(child));
      }
    } else if (type->compare("looping") == 0) {
      const flutter::EncodableMap* child = std::get_if<flutter::EncodableMap>(ValueOrNull(source, "child"));
      setShuffleOrder(*child);
    } else {
      // can not shuffle a single-audio media source
    }
  }

};
