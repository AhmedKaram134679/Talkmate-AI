#ifndef FLUTTER_WEBRTC_WINDOWS_NATIVE_DIAG_SINK_H_
#define FLUTTER_WEBRTC_WINDOWS_NATIVE_DIAG_SINK_H_

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <deque>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace flutter_webrtc_plugin {

// J-B-R27-POST.2: Asynchronous, bounded-queue, dedicated-writer-thread native
// diagnostic sink for Windows.
// - Frame-processing threads NEVER perform disk I/O and NEVER wait for writer I/O.
// - WriterLoop() pops a batch under queue_mu_, releases queue_mu_, and performs
//   all filesystem/ofstream operations without holding queue_mu_.
// - Supports explicit bounded Flush(timeout_ms) and graceful Shutdown().
class WindowsNativeDiagSink {
 public:
  static constexpr size_t kDefaultMaxQueueCapacity = 2048;
  static constexpr uintmax_t kDefaultMaxFileBytes = 10ULL * 1024ULL * 1024ULL;

  explicit WindowsNativeDiagSink(
      std::filesystem::path target_path_override = std::filesystem::path(),
      size_t max_queue_capacity = kDefaultMaxQueueCapacity,
      uintmax_t max_file_bytes = kDefaultMaxFileBytes)
      : target_path_override_(std::move(target_path_override)),
        max_queue_capacity_(max_queue_capacity),
        max_file_bytes_(max_file_bytes) {}

  ~WindowsNativeDiagSink() { Shutdown(); }

  WindowsNativeDiagSink(const WindowsNativeDiagSink&) = delete;
  WindowsNativeDiagSink& operator=(const WindowsNativeDiagSink&) = delete;

  static WindowsNativeDiagSink& Instance() {
    static WindowsNativeDiagSink sink;
    return sink;
  }

  // Non-blocking submission (short in-memory queue_mu_ lock only; zero disk I/O).
  bool Submit(std::string line) {
    if (stopping_.load(std::memory_order_acquire)) {
      dropped_count_.fetch_add(1, std::memory_order_relaxed);
      return false;
    }
    EnsureStarted();
    {
      std::lock_guard<std::mutex> lk(queue_mu_);
      if (stopping_.load(std::memory_order_acquire) ||
          queue_.size() >= max_queue_capacity_) {
        dropped_count_.fetch_add(1, std::memory_order_relaxed);
        return false;
      }
      queue_.push_back(std::move(line));
      accepted_count_.fetch_add(1, std::memory_order_relaxed);
    }
    cv_.notify_one();
    return true;
  }

  // Bounded flush for non-frame lifecycle paths (e.g. renderer disposal).
  // NEVER call from OnFrame() or CopyPixelBuffer().
  bool Flush(uint32_t timeout_ms) {
    if (!started_.load(std::memory_order_acquire)) {
      return true;
    }
    std::unique_lock<std::mutex> lk(queue_mu_);
    return flush_cv_.wait_for(
        lk, std::chrono::milliseconds(timeout_ms),
        [this]() { return queue_.empty() && !writing_; });
  }

  // Graceful shutdown: rejects new submissions, drains queued records, joins worker.
  void Shutdown() {
    bool expected = false;
    if (!stopping_.compare_exchange_strong(expected, true,
                                           std::memory_order_acq_rel)) {
      return;
    }
    {
      std::lock_guard<std::mutex> lk(queue_mu_);
    }
    cv_.notify_all();
    if (worker_.joinable()) {
      worker_.join();
    }
  }

  uint64_t accepted_count() const {
    return accepted_count_.load(std::memory_order_relaxed);
  }
  uint64_t written_count() const {
    return written_count_.load(std::memory_order_relaxed);
  }
  uint64_t dropped_count() const {
    return dropped_count_.load(std::memory_order_relaxed);
  }
  uint64_t write_failure_count() const {
    return write_failure_count_.load(std::memory_order_relaxed);
  }

 private:
  void EnsureStarted() {
    std::call_once(start_flag_, [this]() {
      target_path_ = target_path_override_.empty() ? ResolveDefaultPath()
                                                   : target_path_override_;
      if (!target_path_.empty()) {
        std::error_code ec;
        std::filesystem::create_directories(target_path_.parent_path(), ec);
      }
      started_.store(true, std::memory_order_release);
      worker_ = std::thread([this]() { WriterLoop(); });
    });
  }

  static std::filesystem::path ResolveDefaultPath() {
#ifdef _WIN32
    char* appdata_buf = nullptr;
    size_t appdata_len = 0;
    if (_dupenv_s(&appdata_buf, &appdata_len, "APPDATA") == 0 &&
        appdata_buf != nullptr && appdata_buf[0] != '\0') {
      std::filesystem::path dir = std::filesystem::path(appdata_buf) /
                                  "TalkMate AI" / "TalkMate AI" /
                                  "talkmate_diagnostics";
      std::free(appdata_buf);
      std::error_code ec;
      std::filesystem::create_directories(dir, ec);
      return dir / "windows_native_events.jsonl";
    }
    if (appdata_buf != nullptr) {
      std::free(appdata_buf);
    }
#endif
    return std::filesystem::path();
  }

  void RotateIfNeeded(const std::filesystem::path& path) const {
    std::error_code ec;
    if (!std::filesystem::exists(path, ec) || ec) return;
    const auto sz = std::filesystem::file_size(path, ec);
    if (ec || sz < max_file_bytes_) return;

    // Numbered rotation (.1, .2, ...) preserves all rotated evidence.
    for (uint64_t seq = 1; seq <= 10000; ++seq) {
      std::filesystem::path candidate =
          path.string() + "." + std::to_string(seq);
      if (!std::filesystem::exists(candidate, ec) && !ec) {
        std::filesystem::rename(path, candidate, ec);
        return;
      }
    }
  }

  void WriterLoop() {
    std::vector<std::string> batch;
    batch.reserve(128);

    while (true) {
      batch.clear();
      {
        std::unique_lock<std::mutex> lk(queue_mu_);
        cv_.wait(lk, [this]() {
          return stopping_.load(std::memory_order_acquire) || !queue_.empty();
        });
        while (!queue_.empty() && batch.size() < 128) {
          batch.push_back(std::move(queue_.front()));
          queue_.pop_front();
        }
        if (batch.empty() && stopping_.load(std::memory_order_acquire)) {
          writing_ = false;
          flush_cv_.notify_all();
          return;
        }
        writing_ = true;
      }

      if (target_path_.empty()) {
        write_failure_count_.fetch_add(batch.size(), std::memory_order_relaxed);
      } else {
        try {
          RotateIfNeeded(target_path_);
          std::ofstream ofs(target_path_, std::ios::out | std::ios::app);
          if (!ofs.is_open()) {
            write_failure_count_.fetch_add(batch.size(),
                                           std::memory_order_relaxed);
          } else {
            for (const auto& line : batch) {
              ofs << line;
            }
            ofs.flush();
            if (ofs.good()) {
              written_count_.fetch_add(batch.size(), std::memory_order_relaxed);
            } else {
              write_failure_count_.fetch_add(batch.size(),
                                             std::memory_order_relaxed);
            }
          }
        } catch (...) {
          write_failure_count_.fetch_add(batch.size(),
                                         std::memory_order_relaxed);
        }
      }

      {
        std::lock_guard<std::mutex> lk(queue_mu_);
        writing_ = false;
        if (queue_.empty()) {
          flush_cv_.notify_all();
        }
      }
    }
  }

  std::filesystem::path target_path_override_;
  size_t max_queue_capacity_;
  uintmax_t max_file_bytes_;

  std::once_flag start_flag_;
  std::atomic<bool> started_{false};
  std::filesystem::path target_path_;

  std::mutex queue_mu_;
  std::condition_variable cv_;
  std::condition_variable flush_cv_;
  std::deque<std::string> queue_;
  bool writing_ = false;
  std::atomic<bool> stopping_{false};
  std::thread worker_;

  std::atomic<uint64_t> accepted_count_{0};
  std::atomic<uint64_t> written_count_{0};
  std::atomic<uint64_t> dropped_count_{0};
  std::atomic<uint64_t> write_failure_count_{0};
};

}  // namespace flutter_webrtc_plugin

#endif  // FLUTTER_WEBRTC_WINDOWS_NATIVE_DIAG_SINK_H_
