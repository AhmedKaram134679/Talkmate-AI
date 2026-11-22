import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart' as auth;
import 'package:talkmate_ai/controllers/chat_controller.dart';
import 'package:talkmate_ai/core/constants/api_constants.dart';
import 'package:talkmate_ai/data/models/chat_model.dart' as data_chat_models;
import 'package:talkmate_ai/data/models/media_state_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_local_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_typing_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_message_repository.dart';
import 'package:talkmate_ai/data/services/chat_sync_engine.dart';
import 'package:talkmate_ai/data/services/media_state_store.dart';
import 'package:talkmate_ai/models/chat_model.dart' as ui_chat_models;
import 'package:talkmate_ai/models/message_model.dart' as ui_msg_models;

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

class FakeChatController extends ChatController {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class _FakeLocalMessageRepository implements ILocalMessageRepository {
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

  group('Group B: Conversation Realtime & Chat List Update Tests', () {
    late ChatController controller;

    setUp(() {
      if (!Get.isRegistered<IChatRepository>()) {
        Get.put<IChatRepository>(MockChatRepository.instance);
      }
      if (!Get.isRegistered<IMessageRepository>()) {
        Get.put<IMessageRepository>(MockMessageRepository.instance);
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
        controller =
            Get.put<ChatController>(FakeChatController(), permanent: true);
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
        'B1: ChatModel synthesizes lastMessage from conversation metadata when messages not loaded',
        () {
      final now = DateTime.now();
      final dataChat = data_chat_models.Chat(
        id: 'chat-metadata-1',
        participantIds: ['userA', 'userB'],
        isGroup: false,
        createdAt: now.subtract(const Duration(hours: 1)),
        updatedAt: now,
        lastMessageText: 'New message preview from server',
        lastMessageSenderId: 'userB',
        lastMessageAt: now,
      );

      final mapped = controller.mapChatFromDataForTest(dataChat);

      expect(mapped.id, 'chat-metadata-1');
      expect(mapped.lastMessage, isNotNull);
      expect(mapped.lastMessage!.content, 'New message preview from server');
      expect(mapped.lastMessage!.senderId, 'userB');
      expect(mapped.lastActivity, now);
    });

    test('B2: ChatModel preserves cached messages over synthetic metadata', () {
      final now = DateTime.now();
      const chatId = 'chat-cached-1';

      final realMsg = ui_msg_models.MessageModel(
        id: 'real-msg-1',
        chatId: chatId,
        senderId: 'userA',
        content: 'Authoritative memory message',
        status: ui_msg_models.MessageStatus.sent,
        timestamp: now,
      );

      controller.injectMessagesForTest(chatId, [realMsg]);

      final dataChat = data_chat_models.Chat(
        id: chatId,
        participantIds: ['userA', 'userB'],
        createdAt: now.subtract(const Duration(days: 1)),
        lastMessageText: 'Stale metadata',
        lastMessageAt: now.subtract(const Duration(hours: 2)),
      );

      final mapped = controller.mapChatFromDataForTest(dataChat);

      expect(mapped.lastMessage, isNotNull);
      expect(mapped.lastMessage!.id, 'real-msg-1');
      expect(mapped.lastMessage!.content, 'Authoritative memory message');
    });

    test(
        'B3: Participant changes and user settings (pinned, muted) propagate cleanly',
        () {
      final now = DateTime.now();
      final muteUntil = now.add(const Duration(hours: 8));

      final dataChat = data_chat_models.Chat(
        id: 'chat-settings-1',
        participantIds: ['userA', 'userB', 'userC'],
        isGroup: true,
        groupName: 'Engineering Core',
        isPinned: true,
        isMuted: true,
        muteUntil: muteUntil,
        isArchived: false,
        createdAt: now,
      );

      final mapped = controller.mapChatFromDataForTest(dataChat);

      expect(mapped.type, ui_chat_models.ChatType.group);
      expect(mapped.name, 'Engineering Core');
      expect(mapped.participantIds, containsAll(['userA', 'userB', 'userC']));
      expect(mapped.isPinned, isTrue);
      expect(mapped.isMuted, isTrue);
      expect(mapped.muteUntil, muteUntil);
    });
  });
}
