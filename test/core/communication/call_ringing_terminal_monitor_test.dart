import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart';
import 'package:talkmate_ai/core/app_brain/assimilation/engine/sovereign_communication_engine.dart';
import 'package:talkmate_ai/core/communication/call_ringing_screen.dart';
import 'package:talkmate_ai/data/models/call_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_call_repository.dart';
import 'package:talkmate_ai/services/audio/app_audio_service.dart';
import 'package:talkmate_ai/services/call/call_manager.dart';

class _FakeCallRepository implements ICallRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeSovereignEngine extends GetxService
    implements SovereignCommunicationEngine {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeAppAudioService extends GetxService implements AppAudioService {
  @override
  Future<void> stop(String asset) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  setUpAll(() {
    Get.testMode = true;
    Get.put(AuthController());
    Get.put<ICallRepository>(_FakeCallRepository());
    Get.put<SovereignCommunicationEngine>(_FakeSovereignEngine());
    Get.put<AppAudioService>(_FakeAppAudioService());
  });

  group('CallRingingTerminalMonitor', () {
    test('1. matching remote ended event triggers cleanup', () async {
      final controller = StreamController<Map<String, dynamic>>();
      var cleaned = 0;
      final monitor = CallRingingTerminalMonitor(
        callId: 'call-1',
        fetchStatus: (_) async => 'ringing',
        streamUpdates: (_) => controller.stream,
        onTerminal: (_, __) async => cleaned++,
      )..start();

      controller.add({'id': 'call-1', 'status': 'ended'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cleaned, 1);

      monitor.dispose();
      await controller.close();
    });

    test('2. matching remote rejected event triggers cleanup', () async {
      final controller = StreamController<Map<String, dynamic>>();
      var cleaned = 0;
      final monitor = CallRingingTerminalMonitor(
        callId: 'call-2',
        fetchStatus: (_) async => 'ringing',
        streamUpdates: (_) => controller.stream,
        onTerminal: (_, __) async => cleaned++,
      )..start();

      controller.add({'id': 'call-2', 'status': 'rejected'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cleaned, 1);

      monitor.dispose();
      await controller.close();
    });

    test('3. terminal event for another callId does not trigger cleanup', () async {
      final controller = StreamController<Map<String, dynamic>>();
      var cleaned = 0;
      final monitor = CallRingingTerminalMonitor(
        callId: 'call-3',
        fetchStatus: (_) async => 'ringing',
        streamUpdates: (_) => controller.stream,
        onTerminal: (_, __) async => cleaned++,
      )..start();

      controller.add({'id': 'other-call', 'status': 'ended'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cleaned, 0);

      monitor.dispose();
      await controller.close();
    });

    test('4. already-terminal initial record is handled immediately', () async {
      final controller = StreamController<Map<String, dynamic>>();
      var cleaned = 0;
      final monitor = CallRingingTerminalMonitor(
        callId: 'call-4',
        fetchStatus: (_) async => 'ended',
        streamUpdates: (_) => controller.stream,
        onTerminal: (_, __) async => cleaned++,
      )..start();

      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cleaned, 1);

      monitor.dispose();
      await controller.close();
    });

    test('5. duplicate terminal events trigger cleanup only once', () async {
      final controller = StreamController<Map<String, dynamic>>();
      var cleaned = 0;
      final monitor = CallRingingTerminalMonitor(
        callId: 'call-5',
        fetchStatus: (_) async => 'ended',
        streamUpdates: (_) => controller.stream,
        onTerminal: (_, __) async => cleaned++,
      )..start();

      controller.add({'id': 'call-5', 'status': 'ended'});
      controller.add({'id': 'call-5', 'status': 'rejected'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cleaned, 1);

      monitor.dispose();
      await controller.close();
    });

    test('6. dispose cancels monitoring and prevents late callbacks', () async {
      final controller = StreamController<Map<String, dynamic>>();
      var cleaned = 0;
      final monitor = CallRingingTerminalMonitor(
        callId: 'call-6',
        fetchStatus: (_) async => 'ringing',
        streamUpdates: (_) => controller.stream,
        onTerminal: (_, __) async => cleaned++,
      )..start();

      monitor.dispose();
      controller.add({'id': 'call-6', 'status': 'ended'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cleaned, 0);

      await controller.close();
    });

    test('7. Realtime error does not crash or leak', () async {
      final controller = StreamController<Map<String, dynamic>>();
      var cleaned = 0;
      final monitor = CallRingingTerminalMonitor(
        callId: 'call-7',
        fetchStatus: (_) async => 'ringing',
        streamUpdates: (_) => controller.stream,
        onTerminal: (_, __) async => cleaned++,
      )..start();

      controller.addError(Exception('realtime disconnect'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(cleaned, 0);

      monitor.dispose();
      await controller.close();
    });
  });

  group('CallManager stale cleanup', () {
    test('terminateCall(reason: manual) when currentSession==null & ended completes safely', () async {
      final manager = CallManager.instance;
      expect(manager.currentSession.value, isNull);
      expect(manager.callStatus.value, CallStatus.ended);

      await manager.terminateCall(
        status: CallStatus.rejected,
        securityContext: 'stale-call-1',
        reason: 'manual',
      );
      expect(manager.callStatus.value, CallStatus.ended);
    });
  });
}
