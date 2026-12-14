import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/core/communication/communication_controller.dart';

void main() {
  group('CommunicationController background lifecycle safety (Phase 03.38-F)', () {
    test('does not leave ringing or active session when app is paused/backgrounded', () {
      expect(
        CommunicationController.shouldLeaveSessionOnLifecycleState(
          AppLifecycleState.paused,
        ),
        isFalse,
      );
      expect(
        CommunicationController.shouldLeaveSessionOnLifecycleState(
          AppLifecycleState.inactive,
        ),
        isFalse,
      );
      expect(
        CommunicationController.shouldLeaveSessionOnLifecycleState(
          AppLifecycleState.hidden,
        ),
        isFalse,
      );
      expect(
        CommunicationController.shouldLeaveSessionOnLifecycleState(
          AppLifecycleState.resumed,
        ),
        isFalse,
      );
    });

    test('triggers teardown only on genuine AppLifecycleState.detached', () {
      expect(
        CommunicationController.shouldLeaveSessionOnLifecycleState(
          AppLifecycleState.detached,
        ),
        isTrue,
      );
    });
  });
}
