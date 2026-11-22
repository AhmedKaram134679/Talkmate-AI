import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart' as auth;
import 'package:talkmate_ai/controllers/chat_controller.dart';
import 'package:talkmate_ai/core/constants/api_constants.dart';
import 'package:talkmate_ai/data/models/media_state_model.dart';
import 'package:talkmate_ai/data/models/message_model.dart' as data_models;
import 'package:talkmate_ai/data/repositories/contracts/i_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_local_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_typing_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_message_repository.dart';
import 'package:talkmate_ai/data/services/chat_sync_engine.dart';
import 'package:talkmate_ai/data/services/media_state_store.dart';
import 'package:talkmate_ai/models/message_model.dart' as ui_models;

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

  group('Group A: Message Content Mapping & Regression Tests', () {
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
      if (Get.isRegistered<ChatSyncEngine>()) {
        await Get.delete<ChatSyncEngine>(force: true);
      }
      if (Get.isRegistered<MediaStateStore>()) {
        await Get.delete<MediaStateStore>(force: true);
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
        'A1: Standard Latin text message preserves text content without becoming "File" or "ملف"',
        () {
      final msg = data_models.Message(
        id: 'msg-latin-1',
        chatId: 'chat-1',
        senderId: 'userA',
        type: data_models.MessageType.text,
        text: 'Hello, this is a test text message!',
        status: data_models.MessageStatus.sent,
        createdAt: DateTime.now(),
      );

      final mapped = controller.mapMessageFromDataForTest(msg);
      expect(mapped.content, 'Hello, this is a test text message!');
      expect(mapped.originalFileName, isNull);
      expect(mapped.type, ui_models.MessageType.text);
    });

    test('A2: Arabic text message preserves Arabic content exactly', () {
      final msg = data_models.Message(
        id: 'msg-ar-1',
        chatId: 'chat-1',
        senderId: 'userA',
        type: data_models.MessageType.text,
        text: 'مرحبا، هذه رسالة نصية باللغة العربية وليست ملف',
        status: data_models.MessageStatus.sent,
        createdAt: DateTime.now(),
      );

      final mapped = controller.mapMessageFromDataForTest(msg);
      expect(mapped.content, 'مرحبا، هذه رسالة نصية باللغة العربية وليست ملف');
      expect(mapped.originalFileName, isNull);
      expect(mapped.type, ui_models.MessageType.text);
    });

    test('A3: Multiline text message preserves newlines and whitespace', () {
      const multilineText = 'Line 1\nLine 2\n\nLine 4 with   spaces';
      final msg = data_models.Message(
        id: 'msg-multi-1',
        chatId: 'chat-1',
        senderId: 'userA',
        type: data_models.MessageType.text,
        text: multilineText,
        status: data_models.MessageStatus.sent,
        createdAt: DateTime.now(),
      );

      final mapped = controller.mapMessageFromDataForTest(msg);
      expect(mapped.content, multilineText);
      expect(mapped.type, ui_models.MessageType.text);
    });

    test(
        'A4: Text message with null attachment/media fields never defaults to "ملف"',
        () {
      final msg = data_models.Message(
        id: 'msg-null-media-1',
        chatId: 'chat-1',
        senderId: 'userA',
        type: data_models.MessageType.text,
        text: 'Testing null media attributes',
        mediaUrl: null,
        thumbnailUrl: null,
        localFilePath: null,
        originalFileName: null,
        reactions: null,
        status: data_models.MessageStatus.sent,
        createdAt: DateTime.now(),
      );

      final mapped = controller.mapMessageFromDataForTest(msg);
      expect(mapped.content, 'Testing null media attributes');
      expect(mapped.content, isNot(contains('ملف')));
      expect(mapped.content, isNot(contains('File')));
    });

    test('A5: Image message retains filename/caption and media type', () {
      final msg = data_models.Message(
        id: 'msg-img-1',
        chatId: 'chat-1',
        senderId: 'userA',
        type: data_models.MessageType.image,
        text: 'photo_vacation.jpg',
        mediaUrl:
            'https://example.com/storage/v1/object/public/talkmate/photo_vacation.jpg',
        status: data_models.MessageStatus.sent,
        createdAt: DateTime.now(),
      );

      final mapped = controller.mapMessageFromDataForTest(msg);
      expect(mapped.content, 'photo_vacation.jpg');
      expect(mapped.type, ui_models.MessageType.image);
      expect(mapped.originalFileName, isNotNull);
    });

    test('A6: File message retains original filename and maps to file type',
        () {
      final msg = data_models.Message(
        id: 'msg-file-1',
        chatId: 'chat-1',
        senderId: 'userA',
        type: data_models.MessageType.file,
        originalFileName: 'quarterly_report.pdf',
        mediaUrl:
            'https://example.com/storage/v1/object/public/talkmate/report.pdf',
        status: data_models.MessageStatus.sent,
        createdAt: DateTime.now(),
      );

      final mapped = controller.mapMessageFromDataForTest(msg);
      expect(mapped.type, ui_models.MessageType.file);
      expect(mapped.content, 'quarterly_report.pdf');
      expect(mapped.originalFileName, 'quarterly_report.pdf');
    });

    test(
        'A7: Legacy payload with null text in text message maps safely to empty string',
        () {
      final msg = data_models.Message(
        id: 'msg-legacy-1',
        chatId: 'chat-1',
        senderId: 'userA',
        type: data_models.MessageType.text,
        text: null,
        status: data_models.MessageStatus.sent,
        createdAt: DateTime.now(),
      );

      final mapped = controller.mapMessageFromDataForTest(msg);
      expect(mapped.content, '');
      expect(mapped.type, ui_models.MessageType.text);
    });
  });
}
