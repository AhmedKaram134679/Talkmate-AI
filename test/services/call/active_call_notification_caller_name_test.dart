import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/services/call/foreground_service.dart';

void main() {
  group('CallForegroundService.resolveActiveCallerName', () {
    test('retains metadataCallerName when participants are not yet populated', () {
      expect(
        CallForegroundService.resolveActiveCallerName(
          participantName: null,
          metadataCallerName: 'AhmedKaram',
          sessionName: 'Session',
        ),
        'AhmedKaram',
      );
    });

    test('prefers non-placeholder participantName and ignores placeholder strings', () {
      expect(
        CallForegroundService.resolveActiveCallerName(
          participantName: '  Ahmed Karam  ',
          metadataCallerName: 'AhmedKaram',
          sessionName: 'Session',
        ),
        'Ahmed Karam',
      );
      expect(
        CallForegroundService.resolveActiveCallerName(
          participantName: 'User',
          metadataCallerName: 'مستخدم TalkMate',
          sessionName: 'AhmedKaram',
        ),
        'AhmedKaram',
      );
    });

    test('falls back safely to TalkMate User when no valid caller name exists', () {
      expect(
        CallForegroundService.resolveActiveCallerName(
          participantName: '',
          metadataCallerName: 'TalkMate User',
          sessionName: 'Unknown',
        ),
        'TalkMate User',
      );
      expect(
        CallForegroundService.resolveActiveCallerName(),
        'TalkMate User',
      );
    });
  });
}
