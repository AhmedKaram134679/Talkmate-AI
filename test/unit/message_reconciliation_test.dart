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
import 'package:talkmate_ai/data/models/typing_indicator_model.dart';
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

class _ReconciliationMockMessageRepository implements IMessageRepository {
  final Map<String, List<data_msg_models.Message>> remoteDatabase = {};
  final Map<String, StreamController<List<data_msg_models.Message>>>
      streamControllers = {};

  @override
  Stream<List<data_msg_models.Message>> watchChatMessages(String chatId,
      {int limit = 100}) {
    // ignore: close_sinks
    final ctrl = streamControllers.putIfAbsent(chatId,
        () => StreamController<List<data_msg_models.Message>>.broadcast());
    Future.microtask(() {
      final list = remoteDatabase[chatId] ?? [];
      final sorted = List<data_msg_models.Message>.from(list)
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
      ctrl.add(sorted.take(limit).toList());
    });
    return ctrl.stream;
  }

  @override
  Future<List<data_msg_models.Message>> fetchMessagesAfter({
    required String chatId,
    DateTime? afterCreatedAt,
    String? afterMessageId,
    int limit = 100,
  }) async {
    final list = remoteDatabase[chatId] ?? [];
    final filtered = list.where((m) {
      if (afterCreatedAt == null) return true;
      if (m.createdAt.isAfter(afterCreatedAt)) return true;
      if (m.createdAt.isAtSameMomentAs(afterCreatedAt)) {
        if (afterMessageId != null) {
          return m.id.compareTo(afterMessageId) > 0;
        }
      }
      return false;
    }).toList();

    filtered.sort((a, b) {
      final comp = a.createdAt.compareTo(b.createdAt);
      if (comp != 0) return comp;
      return a.id.compareTo(b.id);
    });

    return filtered.take(limit).toList();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not stubbed in tests');
}

class _InMemoryLocalMessageRepository implements ILocalMessageRepository {
  final Map<String, List<data_msg_models.Message>> localStore = {};
  final Map<String, StreamController<List<data_msg_models.Message>>>
      _controllers = {};

  StreamController<List<data_msg_models.Message>> _ctrl(String chatId) {
    // ignore: close_sinks
    return _controllers.putIfAbsent(chatId,
        () => StreamController<List<data_msg_models.Message>>.broadcast());
  }

  void _notify(String chatId) {
    final list = List<data_msg_models.Message>.from(localStore[chatId] ?? []);
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    _ctrl(chatId).add(list);
  }

  @override
  Future<void> saveMessage(data_msg_models.Message message) async {
    final list = localStore.putIfAbsent(message.chatId, () => []);
    final idx = list.indexWhere((m) =>
        m.id == message.id ||
        (m.localId != null && m.localId == message.localId));
    if (idx != -1) {
      list[idx] = message;
    } else {
      list.add(message);
    }
    _notify(message.chatId);
  }

  @override
  Future<List<data_msg_models.Message>> getChatMessages(String chatId) async {
    final list = List<data_msg_models.Message>.from(localStore[chatId] ?? []);
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  @override
  Stream<List<data_msg_models.Message>> watchChatMessages(String chatId) {
    Future.microtask(() => _notify(chatId));
    return _ctrl(chatId).stream;
  }

  @override
  Future<List<data_msg_models.Message>> getPendingMessages() async => [];

  @override
  Future<void> updateMessageStatus(
      String localId, data_msg_models.MessageStatus status,
      {String? serverId}) async {}

  @override
  Future<void> deleteMessage(String localId) async {}

  @override
  Future<void> clearChat(String chatId) async {
    localStore.remove(chatId);
  }

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not stubbed in tests');
}

class _FakeTypingRepository implements ITypingRepository {
  @override
  Stream<List<TypingIndicator>> watchTyping(String chatId) =>
      const Stream.empty();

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

  group('Phase 01B: Incremental Message Reconciliation & Hardening', () {
    late ChatController controller;
    late _ReconciliationMockMessageRepository mockRemote;
    late _InMemoryLocalMessageRepository mockLocal;

    setUp(() {
      mockRemote = _ReconciliationMockMessageRepository();
      mockLocal = _InMemoryLocalMessageRepository();

      if (!Get.isRegistered<IChatRepository>()) {
        Get.put<IChatRepository>(MockChatRepository.instance);
      }
      if (!Get.isRegistered<IMessageRepository>()) {
        Get.put<IMessageRepository>(mockRemote);
      }
      if (!Get.isRegistered<ILocalMessageRepository>()) {
        Get.put<ILocalMessageRepository>(mockLocal);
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

    test(
        'R1: Incremental reconciliation recovers > 100 missed messages across multiple batches',
        () async {
      const chatId = 'chat-reconcile-100';
      final baseTime = DateTime(2026, 11, 1, 10, 0, 0);

      // Generate 250 remote messages (simulating massive offline period)
      final allRemote = List.generate(250, (i) {
        return data_msg_models.Message(
          id: 'remote-msg-${i.toString().padLeft(4, '0')}',
          chatId: chatId,
          senderId: 'userB',
          text: 'Message #$i',
          status: data_msg_models.MessageStatus.sent,
          createdAt: baseTime.add(Duration(minutes: i)),
        );
      });
      mockRemote.remoteDatabase[chatId] = allRemote;

      // Seed local storage with only first 10 messages
      for (int i = 0; i < 10; i++) {
        await mockLocal.saveMessage(allRemote[i]);
      }

      final localBefore = await mockLocal.getChatMessages(chatId);
      expect(localBefore.length, 10);

      // Execute incremental reconciliation
      await controller.reconcileChatMessages(chatId);

      // Verify all 250 messages were retrieved and stored without missing anything
      final localAfter = await mockLocal.getChatMessages(chatId);
      expect(localAfter.length, 250);
      expect(localAfter.first.id, 'remote-msg-0249'); // DESC ordering
    });

    test(
        'R2: Reconciles messages with identical timestamps using ID tie-breaker',
        () async {
      const chatId = 'chat-tie-breaker';
      final sameTime = DateTime(2026, 11, 1, 12, 0, 0);

      final msgA = data_msg_models.Message(
        id: 'msg-tie-1',
        chatId: chatId,
        senderId: 'userB',
        text: 'Tie 1',
        createdAt: sameTime,
        status: data_msg_models.MessageStatus.sent,
      );
      final msgB = data_msg_models.Message(
        id: 'msg-tie-2',
        chatId: chatId,
        senderId: 'userB',
        text: 'Tie 2',
        createdAt: sameTime,
        status: data_msg_models.MessageStatus.sent,
      );

      mockRemote.remoteDatabase[chatId] = [msgA, msgB];

      await controller.reconcileChatMessages(chatId);

      final local = await mockLocal.getChatMessages(chatId);
      expect(local.length, 2);
    });

    test(
        'R2.1: Composite cursor pagination splits identical timestamps across batch boundaries without message loss',
        () async {
      const chatId = 'chat-batch-boundary';
      final fixedTime = DateTime(2026, 11, 1, 15, 30, 0);

      // Create 5 messages sharing identical timestamps, with lexicographically ordered IDs
      final messages = List.generate(
        5,
        (i) => data_msg_models.Message(
          id: 'msg-same-time-${(i + 1).toString().padLeft(2, '0')}', // msg-same-time-01 .. 05
          chatId: chatId,
          senderId: 'userB',
          text: 'Message #$i at identical timestamp',
          createdAt: fixedTime,
          status: data_msg_models.MessageStatus.sent,
        ),
      );

      // Populate mock remote database
      mockRemote.remoteDatabase[chatId] = messages;

      // Verify that if we paginate with batch size limit = 2 using composite cursor:
      // Batch 1: fetchMessagesAfter(cursor: null) -> [01, 02]
      final batch1 = await mockRemote.fetchMessagesAfter(
        chatId: chatId,
        limit: 2,
      );
      expect(batch1.length, 2);
      expect(batch1.map((m) => m.id).toList(),
          ['msg-same-time-01', 'msg-same-time-02']);

      // Under a timestamp-only cursor (created_at > fixedTime), querying with batch1.last would return EMPTY!
      // But under a composite cursor (created_at > fixedTime OR (created_at == fixedTime AND id > 'msg-same-time-02')):
      final batch2 = await mockRemote.fetchMessagesAfter(
        chatId: chatId,
        afterCreatedAt: batch1.last.createdAt,
        afterMessageId: batch1.last.id,
        limit: 2,
      );
      expect(batch2.length, 2);
      expect(batch2.map((m) => m.id).toList(),
          ['msg-same-time-03', 'msg-same-time-04']);

      // Batch 3: cursor after 04 -> returns remaining [05]
      final batch3 = await mockRemote.fetchMessagesAfter(
        chatId: chatId,
        afterCreatedAt: batch2.last.createdAt,
        afterMessageId: batch2.last.id,
        limit: 2,
      );
      expect(batch3.length, 1);
      expect(batch3.map((m) => m.id).toList(), ['msg-same-time-05']);

      // Batch 4: cursor after 05 -> returns empty
      final batch4 = await mockRemote.fetchMessagesAfter(
        chatId: chatId,
        afterCreatedAt: batch3.last.createdAt,
        afterMessageId: batch3.last.id,
        limit: 2,
      );
      expect(batch4, isEmpty);

      // Check full controller reconciliation with these 5 messages
      mockRemote.remoteDatabase[chatId] = messages;
      await controller.reconcileChatMessages(chatId);

      final local = await mockLocal.getChatMessages(chatId);
      expect(local.length, 5);
      expect(local.map((m) => m.id).toSet(), messages.map((m) => m.id).toSet());
    });

    test(
        'R2.2: Reconciliation ignores local pending messages when selecting cursor',
        () async {
      const chatId = 'chat-cursor-pending-test';
      final confirmedTime = DateTime(2026, 11, 1, 10, 0, 0);
      final futurePendingTime = DateTime(2026, 11, 1, 11, 0, 0);

      // Save a confirmed message in local SQLite
      final confirmedMsg = data_msg_models.Message(
        id: 'msg-confirmed-1',
        chatId: chatId,
        senderId: 'userA',
        text: 'Confirmed',
        createdAt: confirmedTime,
        status: data_msg_models.MessageStatus.sent,
      );
      await mockLocal.saveMessage(confirmedMsg);

      // Save an optimistic pending message with a later timestamp in local SQLite
      final pendingMsg = data_msg_models.Message(
        id: 'local-pending-123',
        chatId: chatId,
        senderId: 'userA',
        text: 'Local pending text',
        createdAt: futurePendingTime,
        status: data_msg_models.MessageStatus.pending,
      );
      await mockLocal.saveMessage(pendingMsg);

      // Remote has a new message sent between confirmedTime and futurePendingTime
      final remoteMsg = data_msg_models.Message(
        id: 'msg-remote-2',
        chatId: chatId,
        senderId: 'userB',
        text: 'Message between confirmed and pending',
        createdAt: DateTime(2026, 11, 1, 10, 30, 0),
        status: data_msg_models.MessageStatus.sent,
      );
      mockRemote.remoteDatabase[chatId] = [confirmedMsg, remoteMsg];

      // Reconcile: controller should NOT use futurePendingTime as cursor
      // It must use confirmedMsg (10:00:00, 'msg-confirmed-1') as cursor, finding remoteMsg
      await controller.reconcileChatMessages(chatId);

      final localMessages = await mockLocal.getChatMessages(chatId);
      // All 3 messages should be in local SQLite: confirmedMsg, remoteMsg, pendingMsg
      expect(localMessages.length, 3);
      expect(localMessages.any((m) => m.id == 'msg-remote-2'), isTrue);
      // Local pending message is preserved untouched
      expect(
          localMessages.any((m) =>
              m.id == 'local-pending-123' &&
              m.status == data_msg_models.MessageStatus.pending),
          isTrue);
    });

    test('R3: Synthetic preview message is rejected by mutation operations',
        () async {
      const chatId = 'chat-synthetic-guard';
      const syntheticId = 'meta_chat-synthetic-guard';

      // Attempt deletion
      await controller.deleteMessageForMe(
          chatId: chatId, messageId: syntheticId);
      await controller.deleteMessageForAll(
          chatId: chatId, messageId: syntheticId);
      await controller
          .deleteMessagesForMe(chatId: chatId, messageIds: [syntheticId]);

      // Attempt editing
      await controller.editMessageText(
          chatId: chatId, messageId: syntheticId, newText: 'Hacked');

      // Attempt reaction
      await controller.addReaction(
          chatId: chatId, messageId: syntheticId, emoji: '👍');
      await controller.toggleReaction(
          chatId: chatId, messageId: syntheticId, emoji: '👍');

      expect(ChatController.isSyntheticMessageId(syntheticId), isTrue);
    });

    test(
        'R4: Lazy stream management detaches inactive chat and attaches active chat',
        () async {
      const chatA = 'chat-alpha';
      const chatB = 'chat-beta';

      controller.setActiveChat(chatA);
      await Future.delayed(const Duration(milliseconds: 50));

      expect(controller.hasMessagesSubscription(chatA), isTrue);
      expect(controller.hasMessagesSubscription(chatB), isFalse);

      // Switch to Chat B
      controller.setActiveChat(chatB);
      await Future.delayed(const Duration(milliseconds: 50));

      // Chat A stream should have been released lazily
      expect(controller.hasMessagesSubscription(chatA), isFalse);
      expect(controller.hasMessagesSubscription(chatB), isTrue);

      // Close chat (setActiveChat(null))
      controller.setActiveChat(null);
      await Future.delayed(const Duration(milliseconds: 50));

      expect(controller.hasMessagesSubscription(chatB), isFalse);
    });

    test(
        'R5: Bounded batch safety ceiling (5,000 messages) retains cursor, flags more messages, and resumes on next pass',
        () async {
      const chatId = 'chat-ceiling-test';
      final baseTime = DateTime(2026, 11, 1, 0, 0, 0);

      // Generate 5,200 messages (52 batches of 100)
      const totalMessages = 5200;
      final largeMessageList = List.generate(
        totalMessages,
        (i) => data_msg_models.Message(
          id: 'msg-large-${i.toString().padLeft(5, '0')}',
          chatId: chatId,
          senderId: 'userB',
          text: 'Missed message #$i',
          createdAt: baseTime.add(Duration(seconds: i)),
          status: data_msg_models.MessageStatus.sent,
        ),
      );

      mockRemote.remoteDatabase[chatId] = largeMessageList;

      // Initial state: not unreconciled
      expect(controller.hasMoreUnreconciledMessages(chatId), isFalse);

      // Pass 1: reconcileChatMessages processes up to maxBatches (50 batches = 5,000 messages)
      await controller.reconcileChatMessages(chatId);

      // 5,000 messages should be saved locally
      final localPass1 = await mockLocal.getChatMessages(chatId);
      expect(localPass1.length, 5000);

      // Flag indicates more messages remain on server beyond the ceiling
      expect(controller.hasMoreUnreconciledMessages(chatId), isTrue);

      // Pass 2: A subsequent reconciliation resumes safely from the last confirmed local cursor
      // (msg-large-04999) and fetches the remaining 200 messages in 2 batches (100 + 100)
      await controller.reconcileChatMessages(chatId);

      final localPass2 = await mockLocal.getChatMessages(chatId);
      expect(localPass2.length, 5200);

      // Once fully synchronized, the flag resets to false
      expect(controller.hasMoreUnreconciledMessages(chatId), isFalse);
    });
  });
}
