package com.cloudwebrtc.webrtc;

import android.graphics.SurfaceTexture;
import android.os.SystemClock;
import android.util.Log;
import android.view.Surface;

import java.util.concurrent.atomic.AtomicLong;

import org.webrtc.EglBase;
import org.webrtc.EglRenderer;
import org.webrtc.GlRectDrawer;
import org.webrtc.RendererCommon;
import org.webrtc.ThreadUtils;
import org.webrtc.VideoFrame;

import java.util.concurrent.CountDownLatch;

import io.flutter.view.TextureRegistry;

/**
 * Display the video stream on a Surface.
 * renderFrame() is asynchronous to avoid blocking the calling thread.
 * This class is thread safe and handles access from potentially three different threads:
 * Interaction from the main app in init, release and setMirror.
 * Interaction from C++ rtc::VideoSinkInterface in renderFrame.
 * Interaction from SurfaceHolder lifecycle in surfaceCreated, surfaceChanged, and surfaceDestroyed.
 */
public class SurfaceTextureRenderer extends EglRenderer {
  // Callback for reporting renderer events. Read-only after initilization so no lock required.
  private RendererCommon.RendererEvents rendererEvents;
  private final Object layoutLock = new Object();
  private boolean isRenderingPaused;
  private boolean isFirstFrameRendered;
  private int rotatedFrameWidth;
  private int rotatedFrameHeight;
  private int frameRotation;
  private final String diagName;
  private volatile int diagTextureId = -1;
  private volatile String diagTrackId = "none";
  private final AtomicLong diagFramesEntered = new AtomicLong(0);
  private final AtomicLong diagFramesSuperEntered = new AtomicLong(0);
  private final AtomicLong diagFramesSuperCompleted = new AtomicLong(0);
  private final AtomicLong diagFramesSuperFailed = new AtomicLong(0);
  private final AtomicLong diagFramesCompleted = new AtomicLong(0);
  private final AtomicLong diagMaxSuperMs = new AtomicLong(0);
  private final AtomicLong diagMaxTotalMs = new AtomicLong(0);
  private final AtomicLong diagLastSnapshotMs = new AtomicLong(0);

  public void setDiagContext(int textureId, String trackId) {
    this.diagTextureId = textureId;
    this.diagTrackId = trackId != null ? trackId : "null";
  }

  private static void updateMax(AtomicLong target, long candidate) {
    long prev;
    while ((prev = target.get()) < candidate) {
      if (target.compareAndSet(prev, candidate)) break;
    }
  }

  /**
   * In order to render something, you must first call init().
   */
  public SurfaceTextureRenderer(String name) {
    super(name);
    this.diagName = name;
  }

  public void init(final EglBase.Context sharedContext,
                   RendererCommon.RendererEvents rendererEvents) {
    init(sharedContext, rendererEvents, EglBase.CONFIG_PLAIN, new GlRectDrawer());
  }

  /**
   * Initialize this class, sharing resources with |sharedContext|. The custom |drawer| will be used
   * for drawing frames on the EGLSurface. This class is responsible for calling release() on
   * |drawer|. It is allowed to call init() to reinitialize the renderer after a previous
   * init()/release() cycle.
   */
  public void init(final EglBase.Context sharedContext,
                   RendererCommon.RendererEvents rendererEvents, final int[] configAttributes,
                   RendererCommon.GlDrawer drawer) {
    ThreadUtils.checkIsOnMainThread();
    this.rendererEvents = rendererEvents;
    synchronized (layoutLock) {
      isFirstFrameRendered = false;
      rotatedFrameWidth = 0;
      rotatedFrameHeight = 0;
      frameRotation = -1;
    }
    super.init(sharedContext, configAttributes, drawer);
  }
  @Override
  public void init(final EglBase.Context sharedContext, final int[] configAttributes,
                   RendererCommon.GlDrawer drawer) {
    init(sharedContext, null /* rendererEvents */, configAttributes, drawer);
  }
  /**
   * Limit render framerate.
   *
   * @param fps Limit render framerate to this value, or use Float.POSITIVE_INFINITY to disable fps
   *            reduction.
   */
  @Override
  public void setFpsReduction(float fps) {
    synchronized (layoutLock) {
      isRenderingPaused = fps == 0f;
    }
    super.setFpsReduction(fps);
  }
  @Override
  public void disableFpsReduction() {
    synchronized (layoutLock) {
      isRenderingPaused = false;
    }
    super.disableFpsReduction();
  }
  @Override
  public void pauseVideo() {
    synchronized (layoutLock) {
      isRenderingPaused = true;
    }
    super.pauseVideo();
  }
  // VideoSink interface.
  @Override
  public void onFrame(VideoFrame frame) {
    final long tStart = SystemClock.elapsedRealtime();
    final long entered = diagFramesEntered.incrementAndGet();
    final int w = frame.getRotatedWidth();
    final int h = frame.getRotatedHeight();
    final long tsNs = frame.getTimestampNs();
    if (entered == 1) {
      final String rId = diagName + "@" + Integer.toHexString(System.identityHashCode(this));
      final long tid = Thread.currentThread().getId();
      Log.i("FlutterWebRTCPlugin",
          "[CALL_DIAG] NATIVE_ONFRAME_FIRST_ENTERED: platform=android, texture_id=" + diagTextureId
              + ", renderer_id=" + rId
              + ", track_id=" + diagTrackId
              + ", frame_width=" + w + ", frame_height=" + h
              + ", frame_timestamp=" + tsNs
              + ", thread_id=" + tid);
      NativeDiagFileSink.emit(
          "NATIVE_ONFRAME_FIRST_ENTERED", null, null, diagTrackId, rId, diagTextureId,
          "recv", "video",
          "{\"frame_width\":" + w + ",\"frame_height\":" + h
              + ",\"frame_timestamp\":" + tsNs + ",\"thread_id\":" + tid + "}");
    }
    if(surface == null) {
      producer.setSize(w, h);
      surface = producer.getSurface();
      createEglSurface(surface);
      Log.i("JBR39_NATIVE_RENDERER",
          "event=JBR39_EGL_SURFACE_CREATED texture_id=" + diagTextureId + " track_id=" + diagTrackId
              + " size=" + w + "x" + h + " surface_valid=" + (surface != null)
              + " frames_entered=" + entered);
      NativeDiagFileSink.emit(
          "JBR39_EGL_SURFACE_CREATED", null, null, diagTrackId,
          diagName + "@" + Integer.toHexString(System.identityHashCode(this)), diagTextureId,
          "recv", "video",
          "{\"width\":" + w + ",\"height\":" + h + ",\"surface_valid\":" + (surface != null)
              + ",\"frames_entered\":" + entered + "}");
    }
    updateFrameDimensionsAndReportEvents(frame);
    diagFramesSuperEntered.incrementAndGet();
    final long tSuperStart = SystemClock.elapsedRealtime();
    try {
      super.onFrame(frame);
    } catch (Throwable t) {
      final long failed = diagFramesSuperFailed.incrementAndGet();
      if (failed == 1) {
        final String rId = diagName + "@" + Integer.toHexString(System.identityHashCode(this));
        Log.e("FlutterWebRTCPlugin",
            "[CALL_DIAG] NATIVE_SUPER_ONFRAME_FAILED: platform=android, texture_id=" + diagTextureId
                + ", renderer_id=" + rId
                + ", track_id=" + diagTrackId
                + ", seq=" + entered
                + ", error_class=" + t.getClass().getName()
                + ", error_msg=" + t.getMessage());
        NativeDiagFileSink.emit(
            "NATIVE_SUPER_ONFRAME_FAILED", null, null, diagTrackId, rId, diagTextureId,
            "recv", "video",
            "{\"seq\":" + entered
                + ",\"error_class\":\"" + NativeDiagFileSink.escapeJson(t.getClass().getName()) + "\""
                + ",\"error_msg\":\"" + NativeDiagFileSink.escapeJson(t.getMessage()) + "\"}");
      }
      throw t;
    }
    final long superMs = SystemClock.elapsedRealtime() - tSuperStart;
    updateMax(diagMaxSuperMs, superMs);
    diagFramesSuperCompleted.incrementAndGet();

    final long completed = diagFramesCompleted.incrementAndGet();
    final long totalMs = SystemClock.elapsedRealtime() - tStart;
    updateMax(diagMaxTotalMs, totalMs);
    final long nowMs = SystemClock.elapsedRealtime();
    final long prevMs = diagLastSnapshotMs.get();
    if (completed == 1 || prevMs == 0 || (nowMs - prevMs) >= 2500) {
      if (completed == 1 || diagLastSnapshotMs.compareAndSet(prevMs, nowMs)) {
        if (completed == 1) {
          diagLastSnapshotMs.set(nowMs);
        }
        final String rId = diagName + "@" + Integer.toHexString(System.identityHashCode(this));
        final long fEnt = diagFramesEntered.get();
        final long sEnt = diagFramesSuperEntered.get();
        final long sCmp = diagFramesSuperCompleted.get();
        final long sFail = diagFramesSuperFailed.get();
        final long maxSuper = diagMaxSuperMs.get();
        final long maxTot = diagMaxTotalMs.get();
        final boolean surfValid = (surface != null);
        final long tid = Thread.currentThread().getId();
        Log.i("FlutterWebRTCPlugin",
            "[CALL_DIAG] NATIVE_VIDEO_FRAME_COUNTER_SNAPSHOT: platform=android, texture_id=" + diagTextureId
                + ", renderer_id=" + rId
                + ", track_id=" + diagTrackId
                + ", frames_entered=" + fEnt
                + ", super_entered=" + sEnt
                + ", super_completed=" + sCmp
                + ", super_failed=" + sFail
                + ", frames_completed=" + completed
                + ", max_super_ms=" + maxSuper
                + ", max_total_ms=" + maxTot
                + ", last_frame_width=" + w
                + ", last_frame_height=" + h
                + ", last_frame_timestamp=" + tsNs
                + ", surface_valid=" + surfValid
                + ", thread_id=" + tid);
        NativeDiagFileSink.emit(
            "NATIVE_VIDEO_FRAME_COUNTER_SNAPSHOT", null, null, diagTrackId, rId, diagTextureId,
            "recv", "video",
            "{\"frames_entered\":" + fEnt
                + ",\"super_entered\":" + sEnt
                + ",\"super_completed\":" + sCmp
                + ",\"super_failed\":" + sFail
                + ",\"frames_completed\":" + completed
                + ",\"max_super_ms\":" + maxSuper
                + ",\"max_total_ms\":" + maxTot
                + ",\"last_frame_width\":" + w
                + ",\"last_frame_height\":" + h
                + ",\"last_frame_timestamp\":" + tsNs
                + ",\"surface_valid\":" + surfValid
                + ",\"thread_id\":" + tid
                + ",\"sink_rejected\":" + NativeDiagFileSink.getRejectedCount()
                + ",\"sink_write_failures\":" + NativeDiagFileSink.getWriteFailureCount() + "}");
      }
    }
  }

  private Surface surface = null;

  private TextureRegistry.SurfaceProducer producer;

  public void surfaceCreated(final TextureRegistry.SurfaceProducer producer) {
    ThreadUtils.checkIsOnMainThread();
    final long tid = Thread.currentThread().getId();
    Log.i("JBR39_NATIVE_RENDERER",
        "event=JBR39_SURFACE_CREATED texture_id=" + diagTextureId + " track_id=" + diagTrackId
            + " producer_id=" + (producer != null ? producer.id() : -1) + " thread_id=" + tid);
    NativeDiagFileSink.emit(
        "JBR39_SURFACE_CREATED", null, null, diagTrackId,
        diagName + "@" + Integer.toHexString(System.identityHashCode(this)), diagTextureId,
        "recv", "video",
        "{\"producer_id\":" + (producer != null ? producer.id() : -1) + ",\"thread_id\":" + tid + "}");
    this.producer = producer;
    this.producer.setCallback(
            new TextureRegistry.SurfaceProducer.Callback() {
              @Override
              public void onSurfaceAvailable() {
                Log.i("JBR39_NATIVE_RENDERER",
                    "event=JBR39_SURFACE_AVAILABLE texture_id=" + diagTextureId + " track_id=" + diagTrackId);
                NativeDiagFileSink.emit(
                    "JBR39_SURFACE_AVAILABLE", null, null, diagTrackId,
                    diagName + "@" + Integer.toHexString(System.identityHashCode(SurfaceTextureRenderer.this)),
                    diagTextureId, "recv", "video", "{}");
              }

              @Override
              public void onSurfaceCleanup() {
                Log.i("JBR39_NATIVE_RENDERER",
                    "event=JBR39_SURFACE_CLEANUP texture_id=" + diagTextureId + " track_id=" + diagTrackId
                        + " frames_entered=" + diagFramesEntered.get()
                        + " surface_valid=" + (surface != null));
                NativeDiagFileSink.emit(
                    "JBR39_SURFACE_CLEANUP", null, null, diagTrackId,
                    diagName + "@" + Integer.toHexString(System.identityHashCode(SurfaceTextureRenderer.this)),
                    diagTextureId, "recv", "video",
                    "{\"frames_entered\":" + diagFramesEntered.get()
                        + ",\"surface_valid\":" + (surface != null) + "}");
                surfaceDestroyed();
              }
            }
    );
  }

  public void surfaceDestroyed() {
    ThreadUtils.checkIsOnMainThread();
    final long tid = Thread.currentThread().getId();
    Log.i("JBR39_NATIVE_RENDERER",
        "event=JBR39_SURFACE_DESTROYED_ENTER texture_id=" + diagTextureId + " track_id=" + diagTrackId
            + " frames_entered=" + diagFramesEntered.get() + " thread_id=" + tid);
    NativeDiagFileSink.emit(
        "JBR39_SURFACE_DESTROYED_ENTER", null, null, diagTrackId,
        diagName + "@" + Integer.toHexString(System.identityHashCode(this)), diagTextureId,
        "recv", "video",
        "{\"frames_entered\":" + diagFramesEntered.get() + ",\"thread_id\":" + tid + "}");
    final CountDownLatch completionLatch = new CountDownLatch(1);
    releaseEglSurface(completionLatch::countDown);
    ThreadUtils.awaitUninterruptibly(completionLatch);
    surface = null;
    Log.i("JBR39_NATIVE_RENDERER",
        "event=JBR39_SURFACE_DESTROYED_DONE texture_id=" + diagTextureId + " track_id=" + diagTrackId);
    NativeDiagFileSink.emit(
        "JBR39_SURFACE_DESTROYED_DONE", null, null, diagTrackId,
        diagName + "@" + Integer.toHexString(System.identityHashCode(this)), diagTextureId,
        "recv", "video", "{}");
  }

  // Update frame dimensions and report any changes to |rendererEvents|.
  private void updateFrameDimensionsAndReportEvents(VideoFrame frame) {
    synchronized (layoutLock) {
      if (isRenderingPaused) {
        return;
      }
      if (!isFirstFrameRendered) {
        isFirstFrameRendered = true;
        if (rendererEvents != null) {
          rendererEvents.onFirstFrameRendered();
        }
      }
      if (rotatedFrameWidth != frame.getRotatedWidth()
              || rotatedFrameHeight != frame.getRotatedHeight()
              || frameRotation != frame.getRotation()) {
        final int prevW = rotatedFrameWidth;
        final int prevH = rotatedFrameHeight;
        final int newW = frame.getRotatedWidth();
        final int newH = frame.getRotatedHeight();
        final int newRot = frame.getRotation();
        if (rendererEvents != null) {
          rendererEvents.onFrameResolutionChanged(
                  frame.getBuffer().getWidth(), frame.getBuffer().getHeight(), frame.getRotation());
        }
        rotatedFrameWidth = newW;
        rotatedFrameHeight = newH;
        producer.setSize(rotatedFrameWidth, rotatedFrameHeight);
        frameRotation = newRot;
        Log.i("JBR39_NATIVE_RENDERER",
            "event=JBR39_RESOLUTION_SET_SIZE texture_id=" + diagTextureId + " track_id=" + diagTrackId
                + " prev=" + prevW + "x" + prevH + " new=" + newW + "x" + newH + " rot=" + newRot
                + " frames_entered=" + diagFramesEntered.get());
        NativeDiagFileSink.emit(
            "JBR39_RESOLUTION_SET_SIZE", null, null, diagTrackId,
            diagName + "@" + Integer.toHexString(System.identityHashCode(this)), diagTextureId,
            "recv", "video",
            "{\"prev_w\":" + prevW + ",\"prev_h\":" + prevH + ",\"new_w\":" + newW
                + ",\"new_h\":" + newH + ",\"rot\":" + newRot
                + ",\"frames_entered\":" + diagFramesEntered.get() + "}");
      }
    }
  }
}
