#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

#include "windows_native_diag_sink.h"

namespace fs = std::filesystem;
using flutter_webrtc_plugin::WindowsNativeDiagSink;

static std::vector<std::string> ReadLines(const fs::path& p) {
  std::vector<std::string> lines;
  std::ifstream ifs(p);
  std::string line;
  while (std::getline(ifs, line)) {
    if (!line.empty()) lines.push_back(line);
  }
  return lines;
}

int main() {
  const fs::path base =
      fs::temp_directory_path() / "j_b_r27_post2_win_native_test";
  std::error_code ec;
  fs::remove_all(base, ec);
  fs::create_directories(base, ec);

  // 1 & 2 & 3 & 4 & 7 & 8: Write, flush, graceful shutdown, reject after shutdown.
  {
    const fs::path f = base / "basic.jsonl";
    WindowsNativeDiagSink sink(f, 16, 1024 * 1024);
    for (int i = 0; i < 10; ++i) {
      assert(sink.Submit("{\"event_id\":" + std::to_string(i) + "}\n"));
    }
    assert(sink.Flush(2000));
    sink.Shutdown();
    // Submissions after shutdown must be rejected safely.
    assert(!sink.Submit("{\"event_id\":999}\n"));
    assert(sink.accepted_count() == 10);
    assert(sink.written_count() == 10);
    assert(sink.dropped_count() == 1);
    assert(sink.write_failure_count() == 0);
    assert(ReadLines(f).size() == 10);
    std::cout << "[PASS] basic_write_flush_shutdown_and_post_shutdown_reject\n";
  }

  // 5: Numbered rotation (.1, .2) without overwriting earlier files.
  {
    const fs::path f = base / "rotate.jsonl";
    WindowsNativeDiagSink sink(f, 64, 60);
    for (int i = 0; i < 6; ++i) {
      assert(sink.Submit("{\"event_id\":" + std::to_string(i) +
                         ",\"pad\":\"012345678901234567890123456789\"}\n"));
      assert(sink.Flush(2000));
    }
    sink.Shutdown();
    assert(fs::exists(f.string() + ".1"));
    assert(fs::exists(f.string() + ".2"));
    assert(fs::exists(f));
    assert(sink.written_count() == 6);
    std::cout << "[PASS] numbered_rotation_preserves_all_files\n";
  }

  // 6: Writer failure reporting (target path is an existing directory).
  {
    const fs::path dir_as_file = base / "blocking_dir";
    fs::create_directories(dir_as_file, ec);
    WindowsNativeDiagSink sink(dir_as_file, 16, 1024 * 1024);
    assert(sink.Submit("{\"event_id\":1}\n"));
    assert(sink.Submit("{\"event_id\":2}\n"));
    assert(sink.Flush(2000));
    sink.Shutdown();
    assert(sink.accepted_count() == 2);
    assert(sink.written_count() == 0);
    assert(sink.write_failure_count() == 2);
    std::cout << "[PASS] writer_failure_counted_and_non_crashing\n";
  }

  // 1 & 2: Bounded queue overflow accounting (capacity = 2, burst = 500).
  {
    const fs::path f = base / "overflow.jsonl";
    WindowsNativeDiagSink sink(f, 2, 1024 * 1024);
    uint64_t ok = 0;
    uint64_t rej = 0;
    for (int i = 0; i < 500; ++i) {
      if (sink.Submit("{\"burst\":" + std::to_string(i) + "}\n")) {
        ok++;
      } else {
        rej++;
      }
    }
    sink.Shutdown();
    assert(sink.accepted_count() == ok);
    assert(sink.dropped_count() == rej);
    assert(sink.accepted_count() + sink.dropped_count() == 500);
    assert(sink.written_count() == ok);
    std::cout << "[PASS] bounded_queue_overflow_accounting (accepted=" << ok
              << ", dropped=" << rej << ")\n";
  }

  fs::remove_all(base, ec);
  std::cout << "ALL_WINDOWS_NATIVE_DIAG_SINK_TESTS_PASSED\n";
  return 0;
}
