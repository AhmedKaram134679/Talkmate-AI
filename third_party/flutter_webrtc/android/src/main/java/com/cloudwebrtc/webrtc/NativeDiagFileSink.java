package com.cloudwebrtc.webrtc;

import android.content.Context;
import android.os.Process;
import android.os.SystemClock;
import android.util.Log;

import java.io.BufferedWriter;
import java.io.File;
import java.io.FileWriter;
import java.io.IOException;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.TimeZone;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;

/**
 * J-B-R27 Independent Native Diagnostic Sink for Android.
 *
 * Persists structured JSONL (`schema_version = "j-b-r27.v1"`) events directly to
 * `context.getExternalFilesDir("talkmate_diagnostics")/android_native_events.jsonl`
 * (falling back to internal files dir if external storage is unavailable).
 *
 * Guarantees:
 * - Zero dependency on Android Logcat.
 * - Strictly non-blocking `offerEvent(...)` safe to call from `SurfaceTextureRenderer.onFrame()`.
 * - Bounded queue (2048 entries) with atomic sink-health counters.
 * - Single background daemon thread performs all file I/O; fail-closed on errors.
 */
public final class NativeDiagFileSink {
    private static final String TAG = "NativeDiagFileSink";
    public static final String SCHEMA_VERSION = "j-b-r27.v1";
    private static final String DIR_NAME = "talkmate_diagnostics";
    private static final String FILE_NAME = "android_native_events.jsonl";
    private static final int QUEUE_CAPACITY = 2048;
    private static final long MAX_FILE_BYTES = 10L * 1024L * 1024L;

    private static final AtomicBoolean initialized = new AtomicBoolean(false);
    private static final AtomicBoolean workerStarted = new AtomicBoolean(false);
    private static final AtomicBoolean shuttingDown = new AtomicBoolean(false);
    private static final AtomicBoolean writing = new AtomicBoolean(false);
    private static final AtomicLong nextEventId = new AtomicLong(1);

    private static final AtomicLong submittedCount = new AtomicLong(0);
    private static final AtomicLong persistedCount = new AtomicLong(0);
    private static final AtomicLong rejectedCount = new AtomicLong(0);
    private static final AtomicLong rejectedAfterShutdownCount = new AtomicLong(0);
    private static final AtomicLong writeFailureCount = new AtomicLong(0);

    private static volatile String lastShutdownStatus = "ACTIVE";
    private static volatile int lastShutdownPendingCount = 0;

    private static final ArrayBlockingQueue<String> queue = new ArrayBlockingQueue<>(QUEUE_CAPACITY);
    private static volatile File targetFile = null;
    private static volatile boolean isExternalStorage = false;
    private static ExecutorService writerExecutor = null;

    private NativeDiagFileSink() {}

    public static void init(Context context) {
        if (context == null) return;
        if (!initialized.compareAndSet(false, true)) return;
        shuttingDown.set(false);

        try {
            File dir = context.getExternalFilesDir(DIR_NAME);
            if (dir != null) {
                isExternalStorage = true;
            } else {
                isExternalStorage = false;
                dir = new File(context.getFilesDir(), DIR_NAME);
            }
            if (!dir.exists()) {
                //noinspection ResultOfMethodCallIgnored
                dir.mkdirs();
            }
            targetFile = new File(dir, FILE_NAME);
            startWorkerIfNeeded();

            String payload = "{\"resolved_path\":\"" + escapeJson(targetFile.getAbsolutePath())
                    + "\",\"is_external_storage\":" + isExternalStorage + "}";
            emit("NATIVE_DIAG_SINK_INITIALIZED", null, null, null, null, -1, "system", "system", payload);
        } catch (Throwable t) {
            Log.w(TAG, "Failed to initialize NativeDiagFileSink: " + t.getMessage());
        }
    }

    /**
     * Bounded flush for non-frame lifecycle paths (e.g. renderer Dispose).
     * Waits until BOTH the queue is empty AND any in-flight file write/flush completes.
     * NEVER call from SurfaceTextureRenderer.onFrame().
     */
    public static boolean flush(long timeoutMs) {
        final long deadline = SystemClock.elapsedRealtime() + Math.max(0L, timeoutMs);
        while ((!queue.isEmpty() || writing.get()) && SystemClock.elapsedRealtime() < deadline) {
            try {
                Thread.sleep(10L);
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
                return false;
            }
        }
        return queue.isEmpty() && !writing.get();
    }

    /**
     * Graceful shutdown for plugin detachment (FlutterWebRTCPlugin.stopListening).
     * 1. Rejects new submissions (shuttingDown = true).
     * 2. Allows drainLoop() to drain all accepted events and exit cleanly via shutdown().
     * 3. Invokes shutdownNow() ONLY as an emergency fallback if bounded awaitTermination expires.
     * 4. Records explicit shutdown status (SHUTDOWN_COMPLETED / FLUSH_TIMED_OUT / WRITER_INTERRUPTED).
     */
    public static String shutdown(long timeoutMs) {
        if (!shuttingDown.compareAndSet(false, true)) return lastShutdownStatus;
        final boolean drained = flush(timeoutMs);
        ExecutorService exec = writerExecutor;
        boolean terminated = true;
        if (exec != null) {
            exec.shutdown();
            try {
                terminated = exec.awaitTermination(Math.max(100L, timeoutMs), java.util.concurrent.TimeUnit.MILLISECONDS);
                if (!terminated) {
                    exec.shutdownNow();
                    exec.awaitTermination(100L, java.util.concurrent.TimeUnit.MILLISECONDS);
                }
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
                exec.shutdownNow();
                terminated = false;
            }
        }
        lastShutdownPendingCount = queue.size();
        if (!terminated) {
            lastShutdownStatus = "WRITER_INTERRUPTED";
            Log.w(TAG, "NativeDiagFileSink shutdown: WRITER_INTERRUPTED, pending=" + lastShutdownPendingCount
                    + ", persisted=" + persistedCount.get() + ", write_failures=" + writeFailureCount.get());
        } else if (!drained || lastShutdownPendingCount > 0) {
            lastShutdownStatus = "FLUSH_TIMED_OUT";
            Log.w(TAG, "NativeDiagFileSink shutdown: FLUSH_TIMED_OUT, pending=" + lastShutdownPendingCount
                    + ", persisted=" + persistedCount.get() + ", write_failures=" + writeFailureCount.get());
        } else if (writeFailureCount.get() > 0) {
            lastShutdownStatus = "WRITER_FAILED";
        } else {
            lastShutdownStatus = "SHUTDOWN_COMPLETED";
        }
        return lastShutdownStatus;
    }

    public static String getLastShutdownStatus() { return lastShutdownStatus; }
    public static int getLastShutdownPendingCount() { return lastShutdownPendingCount; }
    public static long getRejectedAfterShutdownCount() { return rejectedAfterShutdownCount.get(); }

    private static void startWorkerIfNeeded() {
        if (!workerStarted.compareAndSet(false, true)) return;
        writerExecutor = Executors.newSingleThreadExecutor(r -> {
            Thread t = new Thread(r, "TalkMate-NativeDiagSink");
            t.setDaemon(true);
            return t;
        });
        writerExecutor.execute(NativeDiagFileSink::drainLoop);
    }

    private static void drainLoop() {
        while (true) {
            try {
                String first = queue.poll(100L, java.util.concurrent.TimeUnit.MILLISECONDS);
                if (first == null) {
                    if (shuttingDown.get() && queue.isEmpty()) {
                        return;
                    }
                    continue;
                }
                File f = targetFile;
                if (f == null) {
                    rejectedCount.incrementAndGet();
                    continue;
                }
                writing.set(true);
                try {
                    rotateIfNeeded(f);
                    try (BufferedWriter bw = new BufferedWriter(new FileWriter(f, true))) {
                        bw.write(first);
                        bw.newLine();
                        long written = 1;
                        String next;
                        while (written < 128 && (next = queue.poll()) != null) {
                            bw.write(next);
                            bw.newLine();
                            written++;
                        }
                        bw.flush();
                        persistedCount.addAndGet(written);
                    } catch (IOException ioe) {
                        writeFailureCount.incrementAndGet();
                    }
                } finally {
                    writing.set(false);
                }
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
                return;
            } catch (Throwable t) {
                writeFailureCount.incrementAndGet();
            }
        }
    }

    private static void rotateIfNeeded(File f) {
        try {
            if (f.exists() && f.length() >= MAX_FILE_BYTES) {
                // J-B-R27-POST.1: Numbered rotation (.1, .2, ...) preserves all rotated evidence.
                for (int seq = 1; seq <= 10000; seq++) {
                    File candidate = new File(f.getAbsolutePath() + "." + seq);
                    if (!candidate.exists()) {
                        //noinspection ResultOfMethodCallIgnored
                        f.renameTo(candidate);
                        return;
                    }
                }
            }
        } catch (Throwable ignored) {}
    }

    public static void emit(
            String eventName,
            String callId,
            String correlationId,
            String trackId,
            String rendererId,
            int textureId,
            String direction,
            String mediaKind,
            String payloadJsonObject) {
        submittedCount.incrementAndGet();
        if (shuttingDown.get()) {
            rejectedCount.incrementAndGet();
            rejectedAfterShutdownCount.incrementAndGet();
            return;
        }
        if (targetFile == null) {
            rejectedCount.incrementAndGet();
            return;
        }

        final long eventId = nextEventId.getAndIncrement();
        final long monotonicNs = SystemClock.elapsedRealtimeNanos();
        final int pid = Process.myPid();
        final String tsUtc = formatUtcNow();

        StringBuilder sb = new StringBuilder(384);
        sb.append("{\"schema_version\":\"").append(SCHEMA_VERSION).append('"');
        sb.append(",\"event_id\":").append(eventId);
        sb.append(",\"event_name\":\"").append(escapeJson(eventName)).append('"');
        sb.append(",\"timestamp_utc\":\"").append(tsUtc).append('"');
        sb.append(",\"monotonic_ns\":").append(monotonicNs);
        sb.append(",\"platform\":\"android\"");
        sb.append(",\"process_id\":").append(pid);
        appendNullableString(sb, "call_id", callId);
        appendNullableString(sb, "correlation_id", correlationId);
        appendNullableString(sb, "track_id", trackId);
        appendNullableString(sb, "renderer_id", rendererId);
        if (textureId >= 0) {
            sb.append(",\"texture_id\":").append(textureId);
        } else {
            sb.append(",\"texture_id\":null");
        }
        appendNullableString(sb, "direction", direction);
        appendNullableString(sb, "media_kind", mediaKind);
        sb.append(",\"event_payload\":")
          .append(payloadJsonObject != null ? payloadJsonObject : "{}");
        sb.append('}');

        if (!queue.offer(sb.toString())) {
            rejectedCount.incrementAndGet();
        }
    }

    private static void appendNullableString(StringBuilder sb, String key, String value) {
        sb.append(",\"").append(key).append("\":");
        if (value == null) {
            sb.append("null");
        } else {
            sb.append('"').append(escapeJson(value)).append('"');
        }
    }

    private static String formatUtcNow() {
        SimpleDateFormat sdf = new SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US);
        sdf.setTimeZone(TimeZone.getTimeZone("UTC"));
        return sdf.format(new Date());
    }

    public static String escapeJson(String s) {
        if (s == null) return "";
        StringBuilder out = new StringBuilder(s.length() + 16);
        for (int i = 0; i < s.length(); i++) {
            char c = s.charAt(i);
            switch (c) {
                case '"': out.append("\\\""); break;
                case '\\': out.append("\\\\"); break;
                case '\b': out.append("\\b"); break;
                case '\f': out.append("\\f"); break;
                case '\n': out.append("\\n"); break;
                case '\r': out.append("\\r"); break;
                case '\t': out.append("\\t"); break;
                default:
                    if (c < 0x20) {
                        out.append(String.format(Locale.US, "\\u%04x", (int) c));
                    } else {
                        out.append(c);
                    }
            }
        }
        return out.toString();
    }

    public static long getSubmittedCount() { return submittedCount.get(); }
    public static long getPersistedCount() { return persistedCount.get(); }
    public static long getRejectedCount() { return rejectedCount.get(); }
    public static long getWriteFailureCount() { return writeFailureCount.get(); }
}
