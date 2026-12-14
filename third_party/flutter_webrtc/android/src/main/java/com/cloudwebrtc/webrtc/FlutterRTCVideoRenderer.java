package com.cloudwebrtc.webrtc;

import android.util.Log;
import android.graphics.SurfaceTexture;
import android.view.Surface;

import com.cloudwebrtc.webrtc.utils.AnyThreadSink;
import com.cloudwebrtc.webrtc.utils.ConstraintsMap;
import com.cloudwebrtc.webrtc.utils.EglUtils;

import java.util.List;

import org.webrtc.EglBase;
import org.webrtc.MediaStream;
import org.webrtc.RendererCommon.RendererEvents;
import org.webrtc.VideoTrack;

import io.flutter.plugin.common.EventChannel;
import io.flutter.view.TextureRegistry;

public class FlutterRTCVideoRenderer implements EventChannel.StreamHandler {

    private static final String TAG = FlutterWebRTCPlugin.TAG;
    private final TextureRegistry.SurfaceProducer producer;
    private int id = -1;
    private MediaStream mediaStream;

    private String ownerTag;
    private volatile String diagOpId = "none";

    public void setDiagOpId(String opId) {
        this.diagOpId = opId != null ? opId : "none";
    }

    public void Dispose() {
        String safeTrackId = null;
        if (videoTrack != null) {
            try {
                safeTrackId = videoTrack.id();
            } catch (IllegalStateException ignored) {
                safeTrackId = "disposed";
            }
        }
        Log.i(TAG, "[CALL_DIAG] NATIVE_RENDERER_DISPOSE_STARTED: platform=android, texture_id=" + id);
        NativeDiagFileSink.emit(
            "NATIVE_RENDERER_DISPOSE_STARTED", null, null,
            safeTrackId, null, id,
            "system", "video", "{}");
        //destroy
        if (surfaceTextureRenderer != null) {
            surfaceTextureRenderer.release();
        }
        if (eventChannel != null)
            eventChannel.setStreamHandler(null);

        eventSink = null;
        producer.release();
        NativeDiagFileSink.flush(200);
    }

    /**
     * The {@code RendererEvents} which listens to rendering events reported by
     * {@link #surfaceTextureRenderer}.
     */
    private RendererEvents rendererEvents;

    private void listenRendererEvents() {
        rendererEvents = new RendererEvents() {
            private int _rotation = -1;
            private int _width = 0, _height = 0;

            @Override
            public void onFirstFrameRendered() {
                Log.i(TAG, "[CALL_DIAG] NATIVE_TEXTURE_FRAME_NOTIFICATION: platform=android, texture_id=" + id + ", event=didFirstFrameRendered");
                NativeDiagFileSink.emit(
                    "NATIVE_TEXTURE_FRAME_NOTIFICATION", null, null,
                    videoTrack != null ? videoTrack.id() : null, null, id,
                    "recv", "video", "{\"event\":\"didFirstFrameRendered\"}");
                ConstraintsMap params = new ConstraintsMap();
                params.putString("event", "didFirstFrameRendered");
                params.putInt("id", id);
                if (eventSink != null) {
                    eventSink.success(params.toMap());
                }
            }

            @Override
            public void onFrameResolutionChanged(
                    int videoWidth, int videoHeight,
                    int rotation) {

                if (eventSink != null) {
                    if (_width != videoWidth || _height != videoHeight) {
                        ConstraintsMap params = new ConstraintsMap();
                        params.putString("event", "didTextureChangeVideoSize");
                        params.putInt("id", id);
                        params.putDouble("width", (double) videoWidth);
                        params.putDouble("height", (double) videoHeight);
                        _width = videoWidth;
                        _height = videoHeight;
                        eventSink.success(params.toMap());
                    }

                    if (_rotation != rotation) {
                        ConstraintsMap params2 = new ConstraintsMap();
                        params2.putString("event", "didTextureChangeRotation");
                        params2.putInt("id", id);
                        params2.putInt("rotation", rotation);
                        _rotation = rotation;
                        eventSink.success(params2.toMap());
                    }
                }
            }
        };
    }

    private final SurfaceTextureRenderer surfaceTextureRenderer;

    /**
     * The {@code VideoTrack}, if any, rendered by this {@code FlutterRTCVideoRenderer}.
     */
    private VideoTrack videoTrack;

    EventChannel eventChannel;
    EventChannel.EventSink eventSink;

    public FlutterRTCVideoRenderer(TextureRegistry.SurfaceProducer producer) {
        this.surfaceTextureRenderer = new SurfaceTextureRenderer("");
        listenRendererEvents();
        surfaceTextureRenderer.init(EglUtils.getRootEglBaseContext(), rendererEvents);
        surfaceTextureRenderer.surfaceCreated(producer);

        this.eventSink = null;
        this.producer = producer;
        this.ownerTag = null;
    }

    public void setEventChannel(EventChannel eventChannel) {
        this.eventChannel = eventChannel;
    }

    public void setId(int id) {
        this.id = id;
    }

    @Override
    public void onListen(Object o, EventChannel.EventSink sink) {
        eventSink = new AnyThreadSink(sink);
    }

    @Override
    public void onCancel(Object o) {
        eventSink = null;
    }

    /**
     * Stops rendering {@link #videoTrack} and releases the associated acquired
     * resources (if rendering is in progress).
     */
    private void removeRendererFromVideoTrack() {
        final String removedTrackId = videoTrack != null ? videoTrack.id() : "null";
        Log.i("JBR39_NATIVE_RENDERER",
            "event=JBR39_REMOVE_SINK_ENTER op_id=" + diagOpId + " texture_id=" + id
                + " track_id=" + removedTrackId);
        NativeDiagFileSink.emit(
            "JBR39_REMOVE_SINK_ENTER", null, diagOpId, removedTrackId, null, id,
            "recv", "video", "{\"op_id\":\"" + diagOpId + "\"}");
        videoTrack.removeSink(surfaceTextureRenderer);
        Log.i("JBR39_NATIVE_RENDERER",
            "event=JBR39_REMOVE_SINK_DONE op_id=" + diagOpId + " texture_id=" + id
                + " track_id=" + removedTrackId);
        NativeDiagFileSink.emit(
            "JBR39_REMOVE_SINK_DONE", null, diagOpId, removedTrackId, null, id,
            "recv", "video", "{\"op_id\":\"" + diagOpId + "\"}");
    }

    /**
     * Sets the {@code MediaStream} to be rendered by this {@code FlutterRTCVideoRenderer}.
     * The implementation renders the first {@link VideoTrack}, if any, of the
     * specified {@code mediaStream}.
     *
     * @param mediaStream The {@code MediaStream} to be rendered by this
     *                    {@code FlutterRTCVideoRenderer} or {@code null}.
     */
    public void setStream(MediaStream mediaStream, String ownerTag) {
        VideoTrack videoTrack;
        this.mediaStream = mediaStream;
        this.ownerTag = ownerTag;
        int vtCount = -1;
        if (mediaStream == null) {
            videoTrack = null;
        } else {
            List<VideoTrack> videoTracks = mediaStream.videoTracks;
            vtCount = videoTracks != null ? videoTracks.size() : 0;
            videoTrack = (videoTracks == null || videoTracks.isEmpty()) ? null : videoTracks.get(0);
        }
        Log.i("JBR37_NATIVE_VIDEO_BINDING",
            "event=JBR37_SET_STREAM_ENTERED op_id=" + diagOpId + " texture_id=" + id
                + " stream_found=" + (mediaStream != null) + " video_track_count=" + vtCount
                + " selected_track_id=" + (videoTrack != null ? videoTrack.id() : "null"));
        NativeDiagFileSink.emit(
            "JBR37_SET_STREAM_ENTERED", null, diagOpId, videoTrack != null ? videoTrack.id() : null, null, id,
            "recv", "video",
            "{\"op_id\":\"" + diagOpId + "\",\"stream_found\":" + (mediaStream != null)
                + ",\"video_track_count\":" + vtCount + "}");

        setVideoTrack(videoTrack);
    }
   /**
     * Sets the {@code MediaStream} to be rendered by this {@code FlutterRTCVideoRenderer}.
     * The implementation renders the first {@link VideoTrack}, if any, of the
     * specified trackId
     *
     * @param mediaStream The {@code MediaStream} to be rendered by this
     *                    {@code FlutterRTCVideoRenderer} or {@code null}.
     * @param trackId The {@code trackId} to be rendered by this
     *                    {@code FlutterRTCVideoRenderer} or {@code null}.
     */
    public void setStream(MediaStream mediaStream,String trackId, String ownerTag) {
        VideoTrack videoTrack;
        this.mediaStream = mediaStream;
        this.ownerTag = ownerTag;
        if (mediaStream == null) {
            videoTrack = null;
        } else {
            List<VideoTrack> videoTracks = mediaStream.videoTracks;

            videoTrack = videoTracks.isEmpty() ? null : videoTracks.get(0);

            for (VideoTrack track : videoTracks){
                if (track.id().equals(trackId)){
                    videoTrack = track;
                }
            }
        }

        setVideoTrack(videoTrack);
    }

    /**
     * Sets the {@code VideoTrack} to be rendered by this {@code FlutterRTCVideoRenderer}.
     *
     * @param videoTrack The {@code VideoTrack} to be rendered by this
     *                   {@code FlutterRTCVideoRenderer} or {@code null}.
     */
    public void setVideoTrack(VideoTrack videoTrack) {
        VideoTrack oldValue = this.videoTrack;
        Log.i("JBR37_NATIVE_VIDEO_BINDING",
            "event=JBR37_SET_VIDEO_TRACK_ENTERED op_id=" + diagOpId + " texture_id=" + id
                + " old_track_id=" + (oldValue != null ? oldValue.id() : "null")
                + " new_track_id=" + (videoTrack != null ? videoTrack.id() : "null")
                + " same_ref=" + (oldValue == videoTrack));
        NativeDiagFileSink.emit(
            "JBR37_SET_VIDEO_TRACK_ENTERED", null, diagOpId, videoTrack != null ? videoTrack.id() : null, null, id,
            "recv", "video",
            "{\"op_id\":\"" + diagOpId + "\",\"same_ref\":" + (oldValue == videoTrack) + "}");

        if (oldValue != videoTrack) {
            if (oldValue != null) {
                removeRendererFromVideoTrack();
            }

            this.videoTrack = videoTrack;
            if (surfaceTextureRenderer != null) {
                surfaceTextureRenderer.setDiagContext(id, videoTrack != null ? videoTrack.id() : "null");
            }

            if (videoTrack != null) {
                try {
                    Log.w(TAG, "FlutterRTCVideoRenderer.setVideoTrack, set video track to " + videoTrack.id());
                    Log.i(TAG, "[CALL_DIAG] NATIVE_VIDEO_SINK_ATTACHED: platform=android, texture_id=" + id + ", track_id=" + videoTrack.id());
                    NativeDiagFileSink.emit(
                        "NATIVE_VIDEO_SINK_ATTACHED", null, null,
                        videoTrack.id(), null, id,
                        "recv", "video", "{}");
                    tryAddRendererToVideoTrack();
                } catch (Exception e) {
                    Log.e(TAG, "tryAddRendererToVideoTrack " + e);
                    Log.e("JBR39_NATIVE_RENDERER",
                        "event=JBR39_ADD_SINK_FAILED op_id=" + diagOpId + " texture_id=" + id
                            + " track_id=" + videoTrack.id() + " error=" + e);
                    NativeDiagFileSink.emit(
                        "JBR39_ADD_SINK_FAILED", null, diagOpId, videoTrack.id(), null, id,
                        "recv", "video",
                        "{\"op_id\":\"" + diagOpId + "\",\"error\":\""
                            + NativeDiagFileSink.escapeJson(e.toString()) + "\"}");
                }
            } else {
                Log.w(TAG, "FlutterRTCVideoRenderer.setVideoTrack, set video track to null");
                Log.i(TAG, "[CALL_DIAG] NATIVE_VIDEO_SINK_DETACHED: platform=android, texture_id=" + id);
                NativeDiagFileSink.emit(
                    "NATIVE_VIDEO_SINK_DETACHED", null, null,
                    oldValue != null ? oldValue.id() : null, null, id,
                    "recv", "video", "{}");
            }
        }
    }

    /**
     * Starts rendering {@link #videoTrack} if rendering is not in progress and
     * all preconditions for the start of rendering are met.
     */
    private void tryAddRendererToVideoTrack() throws Exception {
        if (videoTrack != null) {
            EglBase.Context sharedContext = EglUtils.getRootEglBaseContext();

            if (sharedContext == null) {
                // If SurfaceViewRenderer#init() is invoked, it will throw a
                // RuntimeException which will very likely kill the application.
                Log.e(TAG, "Failed to render a VideoTrack!");
                return;
            }

            surfaceTextureRenderer.release();
            listenRendererEvents();
            surfaceTextureRenderer.init(sharedContext, rendererEvents);
            surfaceTextureRenderer.surfaceCreated(producer);

            videoTrack.addSink(surfaceTextureRenderer);
            Log.i("JBR37_NATIVE_VIDEO_BINDING",
                "event=JBR37_ADD_SINK_COMPLETED op_id=" + diagOpId + " texture_id=" + id
                    + " track_id=" + videoTrack.id());
            NativeDiagFileSink.emit(
                "JBR37_ADD_SINK_COMPLETED", null, diagOpId, videoTrack.id(), null, id,
                "recv", "video", "{\"op_id\":\"" + diagOpId + "\"}");
        }
    }

    public boolean checkMediaStream(String id, String ownerTag) {
        if (null == id || null == mediaStream || ownerTag == null || !ownerTag.equals(this.ownerTag)) {
            return false;
        }
        return id.equals(mediaStream.getId());
    }

    public boolean checkVideoTrack(String id, String ownerTag) {
        if (null == id || null == videoTrack  || ownerTag == null || !ownerTag.equals(this.ownerTag)) {
            return false;
        }
        return id.equals(videoTrack.id());
    }
}
