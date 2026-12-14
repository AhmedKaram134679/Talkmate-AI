import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/core/communication/call_notification_manager.dart';

void main() {
  group('CallNotificationManager ringtone role & platform policy', () {
    test('caller selects call_incomming.mp3 and callee selects call_ringtone.mp3', () {
      expect(
        CallNotificationManager.ringtoneAssetForRole(isCaller: true),
        'call_incomming.mp3',
      );
      expect(
        CallNotificationManager.ringtoneAssetForRole(isCaller: false),
        'call_ringtone.mp3',
      );
    });

    test('Android incoming calls suppress Dart playback so native RingtoneController is sole owner', () {
      expect(
        CallNotificationManager.shouldPlayDartIncomingRingtone(
          isWebOverride: false,
          platformOverride: TargetPlatform.android,
        ),
        isFalse,
      );
    });

    test('Windows, iOS, and Web retain Dart incoming ringtone playback', () {
      expect(
        CallNotificationManager.shouldPlayDartIncomingRingtone(
          isWebOverride: false,
          platformOverride: TargetPlatform.windows,
        ),
        isTrue,
      );
      expect(
        CallNotificationManager.shouldPlayDartIncomingRingtone(
          isWebOverride: false,
          platformOverride: TargetPlatform.iOS,
        ),
        isTrue,
      );
      expect(
        CallNotificationManager.shouldPlayDartIncomingRingtone(
          isWebOverride: true,
          platformOverride: TargetPlatform.android,
        ),
        isTrue,
      );
    });
  });
}
