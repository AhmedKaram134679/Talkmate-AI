#include "flutter_video_renderer.h"
#include "windows_native_diag_sink.h"

#include <atomic>
#include <chrono>
#include <cstdio>
#include <ctime>
#include <sstream>
#include <string>
#include <unordered_map>

#ifdef _WIN32
#include <process.h>
#endif

namespace flutter_webrtc_plugin {

namespace {
struct NativeDiagState {
  uint64_t frames_received = 0;
  uint64_t texture_notifications = 0;
  uint64_t texture_copies = 0;
  int64_t last_snapshot_ms = 0;
  std::string track_id;
};
std::mutex g_diag_mu;
std::unordered_map<int64_t, NativeDiagState> g_diag_state;
std::atomic<uint64_t> g_diag_event_id{1};

std::string EscapeJson(const std::string& s) {
  std::string out;
  out.reserve(s.size() + 8);
  for (char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default: out.push_back(c); break;
    }
  }
  return out;
}

std::string FormatUtcIso8601() {
  const auto now = std::chrono::system_clock::now();
  const auto ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                      now.time_since_epoch()) %
                  1000;
  const std::time_t tt = std::chrono::system_clock::to_time_t(now);
  std::tm utc_tm{};
#ifdef _WIN32
  gmtime_s(&utc_tm, &tt);
#else
  gmtime_r(&tt, &utc_tm);
#endif
  char buf[64];
  std::snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ",
                utc_tm.tm_year + 1900, utc_tm.tm_mon + 1, utc_tm.tm_mday,
                utc_tm.tm_hour, utc_tm.tm_min, utc_tm.tm_sec,
                static_cast<int>(ms.count()));
  return std::string(buf);
}

void EmitWindowsNativeDiagJsonl(const char* event_name,
                                int64_t texture_id,
                                const std::string& track_id,
                                const char* direction,
                                const char* media_kind,
                                const std::string& payload_json) {
  const uint64_t event_id = g_diag_event_id.fetch_add(1);
  const int64_t mono_ns =
      std::chrono::duration_cast<std::chrono::nanoseconds>(
          std::chrono::steady_clock::now().time_since_epoch())
          .count();
#ifdef _WIN32
  const int pid = _getpid();
#else
  const int pid = 0;
#endif

  std::ostringstream oss;
  oss << "{\"schema_version\":\"j-b-r27.v1\""
      << ",\"event_id\":" << event_id
      << ",\"event_name\":\"" << EscapeJson(event_name) << "\""
      << ",\"timestamp_utc\":\"" << FormatUtcIso8601() << "\""
      << ",\"monotonic_ns\":" << mono_ns
      << ",\"platform\":\"windows\""
      << ",\"process_id\":" << pid
      << ",\"call_id\":null"
      << ",\"correlation_id\":null"
      << ",\"track_id\":";
  if (track_id.empty()) {
    oss << "null";
  } else {
    oss << "\"" << EscapeJson(track_id) << "\"";
  }
  oss << ",\"renderer_id\":null"
      << ",\"texture_id\":" << texture_id
      << ",\"direction\":\"" << direction << "\""
      << ",\"media_kind\":\"" << media_kind << "\""
      << ",\"event_payload\":" << (payload_json.empty() ? "{}" : payload_json)
      << "}\n";

  WindowsNativeDiagSink::Instance().Submit(oss.str());
}
}  // namespace

FlutterVideoRenderer::~FlutterVideoRenderer() {
  uint64_t frames = 0;
  uint64_t notifications = 0;
  uint64_t copies = 0;
  {
    std::lock_guard<std::mutex> lk(g_diag_mu);
    auto it = g_diag_state.find(texture_id_);
    if (it != g_diag_state.end()) {
      frames = it->second.frames_received;
      notifications = it->second.texture_notifications;
      copies = it->second.texture_copies;
      g_diag_state.erase(it);
    }
  }
  std::fprintf(
      stderr,
      "[CALL_DIAG] NATIVE_RENDERER_DISPOSE_COMPLETED: platform=windows, texture_id=%lld, frames_received_total=%llu, texture_notifications_total=%llu, texture_copies_total=%llu\n",
      static_cast<long long>(texture_id_),
      static_cast<unsigned long long>(frames),
      static_cast<unsigned long long>(notifications),
      static_cast<unsigned long long>(copies));
  std::fflush(stderr);
  {
    std::ostringstream payload;
    payload << "{\"frames_received_total\":" << frames
            << ",\"texture_notifications_total\":" << notifications
            << ",\"texture_copies_total\":" << copies << "}";
    EmitWindowsNativeDiagJsonl("NATIVE_RENDERER_DISPOSE_COMPLETED", texture_id_,
                               "", "system", "video", payload.str());
    WindowsNativeDiagSink::Instance().Flush(200);
  }
}

void FlutterVideoRenderer::initialize(
    TextureRegistrar* registrar,
    BinaryMessenger* messenger,
    TaskRunner* task_runner,
    std::unique_ptr<flutter::TextureVariant> texture,
    int64_t trxture_id) {
  registrar_ = registrar;
  texture_ = std::move(texture);
  texture_id_ = trxture_id;
  std::string channel_name =
      "FlutterWebRTC/Texture" + std::to_string(texture_id_);
  event_channel_ = EventChannelProxy::Create(messenger, task_runner, channel_name);
  {
    std::lock_guard<std::mutex> lk(g_diag_mu);
    g_diag_state[texture_id_] = NativeDiagState{};
  }
  std::fprintf(
      stderr,
      "[CALL_DIAG] NATIVE_RENDERER_CREATED: platform=windows, texture_id=%lld\n",
      static_cast<long long>(texture_id_));
  std::fflush(stderr);
  EmitWindowsNativeDiagJsonl("NATIVE_RENDERER_CREATED", texture_id_, "",
                             "system", "video", "{}");
}

const FlutterDesktopPixelBuffer* FlutterVideoRenderer::CopyPixelBuffer(
    size_t width,
    size_t height) const {
  mutex_.lock();
  if (pixel_buffer_.get() && frame_.get()) {
    if (pixel_buffer_->width != frame_->width() ||
        pixel_buffer_->height != frame_->height()) {
      size_t buffer_size =
          (size_t(frame_->width()) * size_t(frame_->height())) * (32 >> 3);
      rgb_buffer_.reset(new uint8_t[buffer_size]);
      pixel_buffer_->width = frame_->width();
      pixel_buffer_->height = frame_->height();
    }

    frame_->ConvertToARGB(RTCVideoFrame::Type::kABGR, rgb_buffer_.get(), 0,
                          static_cast<int>(pixel_buffer_->width),
                          static_cast<int>(pixel_buffer_->height));

    pixel_buffer_->buffer = rgb_buffer_.get();
    mutex_.unlock();
    {
      std::lock_guard<std::mutex> lk(g_diag_mu);
      g_diag_state[texture_id_].texture_copies++;
    }
    return pixel_buffer_.get();
  }
  mutex_.unlock();
  return nullptr;
}

void FlutterVideoRenderer::OnFrame(scoped_refptr<RTCVideoFrame> frame) {
  if (!first_frame_rendered) {
    EncodableMap params;
    params[EncodableValue("event")] = "didFirstFrameRendered";
    params[EncodableValue("id")] = EncodableValue(texture_id_);
    event_channel_->Success(EncodableValue(params));
    pixel_buffer_.reset(new FlutterDesktopPixelBuffer());
    pixel_buffer_->width = 0;
    pixel_buffer_->height = 0;
    first_frame_rendered = true;
  }
  if (rotation_ != frame->rotation()) {
    EncodableMap params;
    params[EncodableValue("event")] = "didTextureChangeRotation";
    params[EncodableValue("id")] = EncodableValue(texture_id_);
    params[EncodableValue("rotation")] =
        EncodableValue((int32_t)frame->rotation());
    event_channel_->Success(EncodableValue(params));
    rotation_ = frame->rotation();
  }
  if (last_frame_size_.width != frame->width() ||
      last_frame_size_.height != frame->height()) {
    EncodableMap params;
    params[EncodableValue("event")] = "didTextureChangeVideoSize";
    params[EncodableValue("id")] = EncodableValue(texture_id_);
    params[EncodableValue("width")] = EncodableValue((int32_t)frame->width());
    params[EncodableValue("height")] = EncodableValue((int32_t)frame->height());
    event_channel_->Success(EncodableValue(params));

    last_frame_size_ = {(size_t)frame->width(), (size_t)frame->height()};
  }
  mutex_.lock();
  frame_ = frame;
  mutex_.unlock();
  registrar_->MarkTextureFrameAvailable(texture_id_);

  {
    const auto now_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                            std::chrono::steady_clock::now().time_since_epoch())
                            .count();
    bool should_snapshot = false;
    uint64_t snap_frames = 0;
    uint64_t snap_notifs = 0;
    uint64_t snap_copies = 0;
    std::string snap_track;
    {
      std::lock_guard<std::mutex> lk(g_diag_mu);
      auto& st = g_diag_state[texture_id_];
      st.frames_received++;
      st.texture_notifications++;
      if (st.last_snapshot_ms == 0 || (now_ms - st.last_snapshot_ms) >= 2500) {
        st.last_snapshot_ms = now_ms;
        should_snapshot = true;
        snap_frames = st.frames_received;
        snap_notifs = st.texture_notifications;
        snap_copies = st.texture_copies;
        snap_track = st.track_id;
      }
    }
    if (should_snapshot) {
      auto& sink = WindowsNativeDiagSink::Instance();
      std::ostringstream payload;
      payload << "{\"frames_received_total\":" << snap_frames
              << ",\"texture_notifications_total\":" << snap_notifs
              << ",\"texture_copies_total\":" << snap_copies
              << ",\"last_frame_width\":" << static_cast<int>(frame->width())
              << ",\"last_frame_height\":" << static_cast<int>(frame->height())
              << ",\"sink_dropped\":" << sink.dropped_count()
              << ",\"sink_write_failures\":" << sink.write_failure_count()
              << "}";
      EmitWindowsNativeDiagJsonl("NATIVE_VIDEO_FRAME_COUNTER_SNAPSHOT",
                                 texture_id_, snap_track, "recv", "video",
                                 payload.str());
    }
  }
}

void FlutterVideoRenderer::SetVideoTrack(scoped_refptr<RTCVideoTrack> track) {
  if (track_ != track) {
    if (track_) {
      const std::string old_tid = track_->id().std_string();
      std::fprintf(
          stderr,
          "[CALL_DIAG] NATIVE_VIDEO_SINK_DETACHED: platform=windows, texture_id=%lld\n",
          static_cast<long long>(texture_id_));
      std::fflush(stderr);
      EmitWindowsNativeDiagJsonl("NATIVE_VIDEO_SINK_DETACHED", texture_id_,
                                 old_tid, "recv", "video", "{}");
      track_->RemoveRenderer(this);
    }
    track_ = track;
    last_frame_size_ = {0, 0};
    first_frame_rendered = false;
    {
      std::lock_guard<std::mutex> lk(g_diag_mu);
      g_diag_state[texture_id_].track_id =
          track_ ? track_->id().std_string() : "";
    }
    if (track_) {
      const std::string new_tid = track_->id().std_string();
      std::fprintf(
          stderr,
          "[CALL_DIAG] NATIVE_VIDEO_SINK_ATTACHED: platform=windows, texture_id=%lld\n",
          static_cast<long long>(texture_id_));
      std::fflush(stderr);
      EmitWindowsNativeDiagJsonl("NATIVE_VIDEO_SINK_ATTACHED", texture_id_,
                                 new_tid, "recv", "video", "{}");
      track_->AddRenderer(this);
    }
  }
}

bool FlutterVideoRenderer::CheckMediaStream(std::string mediaId) {
  if (0 == mediaId.size() || 0 == media_stream_id.size()) {
    return false;
  }
  return mediaId == media_stream_id;
}

bool FlutterVideoRenderer::CheckVideoTrack(std::string mediaId) {
  if (0 == mediaId.size() || !track_) {
    return false;
  }
  return mediaId == track_->id().std_string();
}

FlutterVideoRendererManager::FlutterVideoRendererManager(
    FlutterWebRTCBase* base)
    : base_(base) {}

void FlutterVideoRendererManager::CreateVideoRendererTexture(
    std::unique_ptr<MethodResultProxy> result) {
  auto texture = new RefCountedObject<FlutterVideoRenderer>();
  auto textureVariant =
      std::make_unique<flutter::TextureVariant>(flutter::PixelBufferTexture(
          [texture](size_t width,
                    size_t height) -> const FlutterDesktopPixelBuffer* {
            return texture->CopyPixelBuffer(width, height);
          }));

  auto texture_id = base_->textures_->RegisterTexture(textureVariant.get());
  texture->initialize(base_->textures_, base_->messenger_, base_->task_runner_,
                      std::move(textureVariant), texture_id);
  renderers_[texture_id] = texture;
  EncodableMap params;
  params[EncodableValue("textureId")] = EncodableValue(texture_id);
  result->Success(EncodableValue(params));
}

void FlutterVideoRendererManager::VideoRendererSetSrcObject(
    int64_t texture_id,
    const std::string& stream_id,
    const std::string& owner_tag,
    const std::string& track_id) {
  scoped_refptr<RTCMediaStream> stream =
      base_->MediaStreamForId(stream_id, owner_tag);

  auto it = renderers_.find(texture_id);
  if (it != renderers_.end()) {
    FlutterVideoRenderer* renderer = it->second.get();
    if (stream.get()) {
      auto video_tracks = stream->video_tracks();
      if (video_tracks.size() > 0) {
        if (track_id == std::string()) {
          renderer->SetVideoTrack(video_tracks[0]);
        } else {
          for (auto track : video_tracks.std_vector()) {
            if (track->id().std_string() == track_id) {
              renderer->SetVideoTrack(track);
              break;
            }
          }
        }
        renderer->media_stream_id = stream_id;
      }
    } else {
      renderer->SetVideoTrack(nullptr);
    }
  }
}

void FlutterVideoRendererManager::VideoRendererDispose(
    int64_t texture_id,
    std::unique_ptr<MethodResultProxy> result) {
  auto it = renderers_.find(texture_id);
  if (it != renderers_.end()) {
    it->second->SetVideoTrack(nullptr);
#if defined(_WINDOWS)
    base_->textures_->UnregisterTexture(texture_id,
                                        [&, it] { renderers_.erase(it); });
#else
    base_->textures_->UnregisterTexture(texture_id);
    renderers_.erase(it);
#endif
    result->Success();
    return;
  }
  result->Error("VideoRendererDisposeFailed",
                "VideoRendererDispose() texture not found!");
}

}  // namespace flutter_webrtc_plugin
