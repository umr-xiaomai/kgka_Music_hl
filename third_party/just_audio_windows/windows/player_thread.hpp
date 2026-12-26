#pragma once

// This must be included before many other Windows headers.
#include <windows.h>

#include <chrono>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <thread>
#include <utility>
#include <vector>

// Runs closures on a dedicated single-threaded apartment (STA) that owns every
// WinRT MediaPlayer.
//
// Why this exists
// ===============
// MediaPlayer is an apartment-bound WinRT object. When it is created on the
// Flutter platform thread (the thread that pumps the window and also hosts the
// SMTC window MediaPlayer creates for itself), every blocking call it makes --
// `Source()`, `Close()`, `stop()` -- can pump messages while it waits for the
// media pipeline. That nested pump dispatches messages for the very same
// MediaPlayer, re-entering it and taking its internal lock from underneath the
// outer call. The result is a self-deadlock: the platform thread never returns
// from the plugin call, so the window stops answering messages and Windows
// paints it as "not responding" (observed on 2026-12-25: RIP inside
// Windows.Media.Playback.MediaPlayer.dll, reached through
// combase!CoWaitForMultipleHandles).
//
// Owning the player on its own STA removes the re-entrancy: the platform thread
// only posts work here and returns immediately, so the UI can always answer.
//
// The mechanism is a mutex-guarded queue drained by the player thread itself,
// woken through a semaphore. A semaphore rather than a message-only window: the
// first tasks are posted during plugin registration, before any window could be
// pumped, and a window-based wake-up silently dropped them.
class PlayerThread {
 public:
  PlayerThread() { thread_ = std::thread([this] { Run(); }); }

  ~PlayerThread() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stopping_ = true;
    }
    Wake();
    if (thread_.joinable()) {
      thread_.join();
    }
    // Whatever is still queued will never be drained; drop it rather than run it
    // during teardown, when the players it refers to are going away.
    std::lock_guard<std::mutex> lock(mutex_);
    tasks_.clear();
  }

  PlayerThread(const PlayerThread&) = delete;
  PlayerThread& operator=(const PlayerThread&) = delete;

  // Whether the caller already runs on the player thread.
  bool on_player_thread() const {
    return ::GetCurrentThreadId() == thread_id_;
  }

  // Queues work to run on the player thread. Never blocks the caller.
  //
  // The queue does not depend on the window existing: a task posted before the
  // thread finished setting up is picked up by its first drain, and the semaphore
  // wake-up works in every state. Dropping tasks here (as an earlier revision
  // did) made PostAndWait() wait forever during plugin registration.
  void Post(std::function<void()> task) {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      tasks_.push_back(std::move(task));
    }
    Wake();
  }

  // Runs work on the player thread and waits for it to finish. Only safe from a
  // thread that is not itself the player thread, and only used where blocking is
  // unavoidable (engine shutdown).
  void PostAndWait(std::function<void()> task) {
    if (on_player_thread()) {
      task();
      return;
    }
    std::mutex done_mutex;
    std::condition_variable done_cv;
    bool done = false;
    Post([&] {
      task();
      {
        std::lock_guard<std::mutex> lock(done_mutex);
        done = true;
      }
      done_cv.notify_all();
    });
    std::unique_lock<std::mutex> lock(done_mutex);
    // Bounded: a wedged player thread must never take the caller (the Flutter
    // platform thread, during teardown) down with it. The timeout is logged
    // because a silently abandoned task also loses the channel reply.
    if (!done_cv.wait_for(lock, std::chrono::seconds(10), [&] { return done; })) {
      std::cerr << "[just_audio_windows] player thread did not finish in time"
                << std::endl;
    }
  }

 private:
  void Wake() { ::ReleaseSemaphore(wake_event_, 1, nullptr); }

  void Run() {
    // The player thread owns its own apartment, so the MediaPlayer created here
    // is never marshalled from the platform thread's apartment.
    ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    thread_id_ = ::GetCurrentThreadId();

    // The loop must pump messages, not just wait on the semaphore: creating a
    // MediaPlayer and touching its CommandManager/PlaybackSession are
    // apartment-bound calls that block until the owning thread dispatches the
    // messages they post to themselves. Waiting on the semaphore alone made
    // every task hang (observed: "player thread did not finish in time").
    for (;;) {
      // CoWaitForMultipleHandles, not a bare wait: it keeps the STA pumping COM
      // messages while blocked, which is what an apartment-bound MediaPlayer
      // requires. A plain wait here made every MediaPlayer call hang, because
      // the call waits for a message that the blocked thread would have to
      // dispatch itself.
      DWORD index = 0;
      const HRESULT hr = ::CoWaitForMultipleHandles(
          COWAIT_DISPATCH_CALLS | COWAIT_DISPATCH_WINDOW_MESSAGES, INFINITE,
          1, &wake_event_, &index);

      bool stopping = false;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        stopping = stopping_;
      }
      Drain();
      if (stopping) {
        break;
      }
      if (FAILED(hr)) {
        break;
      }
    }
    ::CoUninitialize();
  }

  void Drain() {
    // Swap the queue out and run outside the lock: a task may post more work,
    // and holding the mutex through it would deadlock.
    std::vector<std::function<void()>> tasks;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      tasks.swap(tasks_);
    }
    for (auto& task : tasks) {
      task();
    }
  }

  std::thread thread_;
  HANDLE wake_event_ = ::CreateSemaphoreW(nullptr, 0, 0x7FFFFFFF, nullptr);
  DWORD thread_id_ = 0;

  std::mutex mutex_;
  bool stopping_ = false;
  std::vector<std::function<void()>> tasks_;
};
