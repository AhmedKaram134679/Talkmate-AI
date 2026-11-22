import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart' as auth;
import 'package:talkmate_ai/controllers/chat_controller.dart';
import 'package:talkmate_ai/core/constants/api_constants.dart';
import 'package:talkmate_ai/data/models/media_state_model.dart';
import 'package:talkmate_ai/data/models/message_model.dart' as data_msg_models;
import 'package:talkmate_ai/data/repositories/contracts/i_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_local_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_typing_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_chat_repository.dart';
import 'package:talkmate_ai/data/services/chat_sync_engine.dart';
import 'package:talkmate_ai/data/services/media_state_store.dart';

class _FakeMediaStateStore extends MediaStateStore {
  final Map<String, MediaState> _inMemory = {};

  @override
  MediaState? getState(String messageId) => _inMemory[messageId];

  @override
  Future<void> updateState(MediaState state) async {
    _inMemory[state.messageId] = state;
  }
}

class FakeAuthController extends auth.AuthController {
  final RxBool _isLoggedIn = true.obs;
  final RxString _uid = 'userA'.obs;

  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  String get userId => _uid.value;

  @override
  RxString get userIdRx => _uid;

  @override
  RxBool get isLoggedInRx => _isLoggedIn;
}

class _TrackingMessageRepository implements IMessageRepository {
  final Map<String, StreamController<List<data_msg_models.Message>>>
      controllers = {};
  final Set<String> subscribedChats = {};

  @override
  Stream<List<data_msg_models.Message>> watchChatMessages(String chatId,
      {int limit = 100}) {
    subscribedChats.add(chatId);
    // ignore: close_sinks
    final ctrl = StreamController<List<data_msg_models.Message>>.broadcast(
      onCancel: () {
        subscribedChats.remove(chatId);
      },
    );
    controllers[chatId] = ctrl;
    return ctrl.stream;
  }

  void closeControllers() {
    for (final c in controllers.values) {
      c.close();
    }
    controllers.clear();
  }

  @override
  Future<List<data_msg_models.Message>> fetchMessagesAfter({
    required String chatId,
    DateTime? afterCreatedAt,
    String? afterMessageId,
    int limit = 100,
  }) async =>
      [];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not stubbed in tests');
}

class _FakeLocalMessageRepository implements ILocalMessageRepository {
  @override
  Stream<List<data_msg_models.Message>> watchChatMessages(String chatId) {
    return const Stream.empty();
  }

  @override
  Future<List<data_msg_models.Message>> getChatMessages(String chatId) async =>
      [];

  @override
  Future<void> saveMessage(data_msg_models.Message message) async {}

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not stubbed in tests');
}

class _FakeTypingRepository implements ITypingRepository {
  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not stubbed in tests');
}

class _FakeChatSyncEngine extends ChatSyncEngine {
  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Get.testMode = true;
  SharedPreferences.setMockInitialValues(<String, Object>{});

  setUpAll(() async {
    try {
      Supabase.instance.client;
    } catch (_) {
      await Supabase.initialize(
        url: ApiConstants.supabaseUrl,
        anonKey: ApiConstants.supabasePublishableKey,
      );
    }
  });

  group('Group C: Message Stream Lifecycle, Subscriptions & Reconnection Tests',
      () {
    late ChatController controller;
    late _TrackingMessageRepository mockMsgRepo;

    setUp(() {
      mockMsgRepo = _TrackingMessageRepository();

      if (!Get.isRegistered<IChatRepository>()) {
        Get.put<IChatRepository>(MockChatRepository.instance);
      }
      if (!Get.isRegistered<IMessageRepository>()) {
        Get.put<IMessageRepository>(mockMsgRepo);
      }
      if (!Get.isRegistered<ILocalMessageRepository>()) {
        Get.put<ILocalMessageRepository>(_FakeLocalMessageRepository());
      }
      if (!Get.isRegistered<ITypingRepository>()) {
        Get.put<ITypingRepository>(_FakeTypingRepository());
      }
      if (!Get.isRegistered<ChatSyncEngine>()) {
        Get.put<ChatSyncEngine>(_FakeChatSyncEngine());
      }
      if (!Get.isRegistered<MediaStateStore>()) {
        Get.put<MediaStateStore>(_FakeMediaStateStore());
      }
      if (!Get.isRegistered<auth.AuthController>()) {
        Get.put<auth.AuthController>(FakeAuthController(), permanent: true);
      }
      if (!Get.isRegistered<ChatController>()) {
        controller = Get.put<ChatController>(ChatController(), permanent: true);
      } else {
        controller = Get.find<ChatController>();
      }
    });

    tearDown(() async {
      mockMsgRepo.closeControllers();
      if (Get.isRegistered<ChatController>()) {
        await Get.delete<ChatController>(force: true);
      }
      if (Get.isRegistered<auth.AuthController>()) {
        await Get.delete<auth.AuthController>(force: true);
      }
      if (Get.isRegistered<MediaStateStore>()) {
        await Get.delete<MediaStateStore>(force: true);
      }
      if (Get.isRegistered<ChatSyncEngine>()) {
        await Get.delete<ChatSyncEngine>(force: true);
      }
      if (Get.isRegistered<ITypingRepository>()) {
        await Get.delete<ITypingRepository>(force: true);
      }
      if (Get.isRegistered<ILocalMessageRepository>()) {
        await Get.delete<ILocalMessageRepository>(force: true);
      }
      if (Get.isRegistered<IMessageRepository>()) {
        await Get.delete<IMessageRepository>(force: true);
      }
      if (Get.isRegistered<IChatRepository>()) {
        await Get.delete<IChatRepository>(force: true);
      }
    });

    test('C1: setActiveChat attaches messages stream for the requested chat',
        () async {
      const chatId = 'active-chat-1';
      controller.setActiveChat(chatId);

      // Wait microtask execution in setActiveChat
      await Future.delayed(const Duration(milliseconds: 50));

      expect(controller.activeChatId, chatId);
      expect(controller.hasMessagesSubscription(chatId), isTrue);
    });

    test(
        'C2: Subscription cancellation releases message stream listener cleanly',
        () async {
      const chatId = 'chat-cancel-1';
      controller.setActiveChat(chatId);
      await Future.delayed(const Duration(milliseconds: 50));

      expect(controller.hasMessagesSubscription(chatId), isTrue);

      controller.cancelMessagesSubscriptionForTest(chatId);
      expect(controller.hasMessagesSubscription(chatId), isFalse);
    });

    test(
        'C3: Controller disposal cancels all active message subscriptions and timers without leaks',
        () async {
      controller.setActiveChat('chat-dispose-1');
      await Future.delayed(const Duration(milliseconds: 50));

      expect(controller.hasMessagesSubscription('chat-dispose-1'), isTrue);

      controller.onClose();

      expect(controller.hasMessagesSubscription('chat-dispose-1'), isFalse);
    });
  });
}
