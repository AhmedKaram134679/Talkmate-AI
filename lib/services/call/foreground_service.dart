import 'dart:io';
import 'dart:isolate';
import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Service to manage Android Foreground Task for active calls.
class CallForegroundService {
  static const String _defaultCallerFallback = 'TalkMate User';
  static const Set<String> _placeholderNames = {
    '',
    'TalkMate User',
    'مستخدم TalkMate',
    'User',
    'Unknown',
    'Session',
  };

  /// Resolves the best available non-placeholder caller display name for the
  /// ongoing/active call notification, falling back safely to 'TalkMate User'.
  static String resolveActiveCallerName({
    String? participantName,
    String? metadataCallerName,
    String? sessionName,
  }) {
    for (final candidate in [participantName, metadataCallerName, sessionName]) {
      final trimmed = candidate?.trim() ?? '';
      if (trimmed.isNotEmpty && !_placeholderNames.contains(trimmed)) {
        return trimmed;
      }
    }
    return _defaultCallerFallback;
  }

  static void init() {
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) return;
    debugPrint('📞 CallForegroundService: Initializing...');
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'call_service',
        channelName: 'Active Call Service',
        channelDescription: 'Maintains call connection in background',
        channelImportance: NotificationChannelImportance
            .DEFAULT, // [STRICT]: Lower to avoid sound enforcement
        priority: NotificationPriority.DEFAULT,
        iconData: const NotificationIconData(
          resType: ResourceType.mipmap,
          resPrefix: ResourcePrefix.ic,
          name: 'launcher',
        ),
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: true,
        playSound: false,
      ),
      foregroundTaskOptions: const ForegroundTaskOptions(
        interval: 5000,
        isOnceEvent: false,
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
    debugPrint('✅ CallForegroundService: Init call sent to plugin.');
  }

  static Future<void> start(String callerName, bool isVideo) async {
    if (kIsWeb || !Platform.isAndroid) return;
    final resolvedName = resolveActiveCallerName(participantName: callerName);
    debugPrint(
        '🚀 CallForegroundService: Requesting START for $resolvedName (Video: $isVideo)');

    final title = isVideo ? 'مكالمة فيديو نشطة' : 'مكالمة صوتية نشطة';
    final text = 'مع: $resolvedName';

    try {
      if (await FlutterForegroundTask.isRunningService) {
        debugPrint(
            '🔄 CallForegroundService: Service already running, updating notification...');
        await FlutterForegroundTask.updateService(
          notificationTitle: title,
          notificationText: text,
        );
      } else {
        debugPrint('🎬 CallForegroundService: Starting service...');
        final bool success = await FlutterForegroundTask.startService(
          notificationTitle: title,
          notificationText: text,
          callback: startCallback,
        );
        debugPrint(
            '🏁 CallForegroundService: startService called. Success: $success');
      }
    } catch (e) {
      debugPrint('❌ CallForegroundService Error: $e');
      rethrow;
    }
  }

  /// Updates an already-running active-call foreground notification when a
  /// real caller name is resolved asynchronously after service startup.
  static Future<void> updateCallerName(String callerName, bool isVideo) async {
    if (kIsWeb || !Platform.isAndroid) return;
    final resolvedName = resolveActiveCallerName(participantName: callerName);
    if (resolvedName == _defaultCallerFallback) return;

    try {
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(
          notificationTitle:
              isVideo ? 'مكالمة فيديو نشطة' : 'مكالمة صوتية نشطة',
          notificationText: 'مع: $resolvedName',
        );
      }
    } catch (e) {
      debugPrint('⚠️ CallForegroundService updateCallerName error: $e');
    }
  }

  static Future<void> stop() async {
    if (kIsWeb || !Platform.isAndroid) return;
    await FlutterForegroundTask.stopService();
  }
}

/// The callback function for the foreground task.
/// Must be a top-level function or a static method.
@pragma('vm:entry-point')
void startCallback() {
  FlutterForegroundTask.setTaskHandler(CallTaskHandler());
}

class CallTaskHandler extends TaskHandler {
  @override
  void onStart(DateTime timestamp, SendPort? sendPort) {
    debugPrint('Foreground Service Started');
  }

  @override
  void onRepeatEvent(DateTime timestamp, SendPort? sendPort) {
    // Keep alive logic if needed
  }

  @override
  void onDestroy(DateTime timestamp, SendPort? sendPort) {
    debugPrint('Foreground Service Destroyed');
  }
}
