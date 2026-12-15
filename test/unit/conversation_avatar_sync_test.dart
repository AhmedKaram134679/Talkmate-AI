import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart' as auth;
import 'package:talkmate_ai/controllers/chat_controller.dart';
import 'package:talkmate_ai/data/models/chat_model.dart' as data_chat;
import 'package:talkmate_ai/data/models/device_model.dart';
import 'package:talkmate_ai/data/models/user_model.dart' as data_user;
import 'package:talkmate_ai/data/repositories/contracts/i_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_local_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_user_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_message_repository.dart';
import 'package:talkmate_ai/data/services/chat_sync_engine.dart';
import 'package:talkmate_ai/data/services/media_state_store.dart';
import 'package:talkmate_ai/models/chat_model.dart' as ui_chat;

class TestMockUserRepository implements IUserRepository {
  final Map<String, data_user.AppUser> _users = {};
  // ignore: close_sinks
  final Map<String, StreamController<data_user.AppUser?>> _controllers = {};

  void setUser(data_user.AppUser user) {
    _users[user.id] = user;
    if (_controllers.containsKey(user.id)) {
      _controllers[user.id]!.add(user);
    }
  }

  @override
  Future<data_user.AppUser?> getById(String id) async => _users[id];

  @override
  Future<Map<String, data_user.AppUser>> getSafeProfilesMap(
          List<String> userIds) async =>
      {for (final id in userIds) if (_users.containsKey(id)) id: _users[id]!};

  @override
  Stream<data_user.AppUser?> watchById(String id) {
    // ignore: close_sinks
    final controller = _controllers.putIfAbsent(
      id,
      () => StreamController<data_user.AppUser?>.broadcast(),
    );
    if (_users.containsKey(id)) {
      Timer.run(() => controller.add(_users[id]));
    }
    return controller.stream;
  }

  @override
  Future<void> upsertUser(data_user.AppUser user) async {
    _users[user.id] = user;
  }

  @override
  Future<void> updateStatus(String userId, data_user.UserStatus status,
      {DateTime? lastSeen}) async {
    final existing = _users[userId];
    if (existing != null) {
      _users[userId] = existing.copyWith(status: status, lastSeen: lastSeen);
    }
  }

  @override
  Future<List<data_user.AppUser>> searchByNameOrEmail(String query,
      {int limit = 20, List<String>? userIds}) async {
    return _users.values
        .where((u) =>
            (u.displayName?.toLowerCase().contains(query.toLowerCase()) ??
                false) ||
            u.email.toLowerCase().contains(query.toLowerCase()))
        .take(limit)
        .toList();
  }

  @override
  Future<void> updatePrivacy(
    String userId, {
    bool? showLastSeen,
    bool? showProfilePhoto,
    bool? showStatus,
  }) async {}

  @override
  Future<void> updateProfile(
    String userId, {
    String? displayName,
    String? about,
    String? photoUrl,
  }) async {
    final existing = _users[userId];
    if (existing != null) {
      final updated = existing.copyWith(
        displayName: displayName ?? existing.displayName,
        about: about ?? existing.about,
        photoUrl: photoUrl ?? existing.photoUrl,
      );
      setUser(updated);
    }
  }

  @override
  Future<void> addFcmToken(String userId, String token,
      {String? deviceId,
      String? platform,
      DateTime? lastUpdate,
      Map<String, dynamic>? webPushSubscription}) async {}

  @override
  Future<void> updateWebPushSubscription(String userId, String subscriptionJson,
      {String? deviceId}) async {}

  @override
  Future<void> updateDevicePresence(String userId, String deviceId,
      {bool? isOnline, String? appState}) async {}

  @override
  Future<List<DeviceModel>> getUserDevices(String userId) async => [];

  @override
  Future<void> revokeDevice(String userId, String deviceId) async {}

  @override
  Future<void> revokeAllOtherDevices(
      String userId, String currentDeviceId) async {}

  void dispose() {
    for (final c in _controllers.values) {
      c.close();
    }
    _controllers.clear();
  }
}

class _FakeLocalMessageRepository implements ILocalMessageRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeMediaStateStore extends MediaStateStore {
  _FakeMediaStateStore() : super();
}

class _FakeChatSyncEngine extends ChatSyncEngine {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class FakeAuthController extends auth.AuthController {
  final RxBool _isLoggedIn = true.obs;
  final RxString _uid = 'user_me'.obs;

  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  bool get isLoggedIn => _isLoggedIn.value;

  @override
  String get userId => _uid.value;

  @override
  String get userName => 'Me';
}

class FakeChatController extends ChatController {
  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Get.testMode = true;
  SharedPreferences.setMockInitialValues(<String, Object>{});

  late TestMockUserRepository mockUserRepo;
  late MockChatRepository mockChatRepo;
  late MockMessageRepository mockMsgRepo;
  late FakeChatController chatController;

  setUp(() {
    Get.reset();
    mockUserRepo = TestMockUserRepository();
    mockChatRepo = MockChatRepository.instance;
    mockMsgRepo = MockMessageRepository.instance;

    Get.put<IUserRepository>(mockUserRepo, permanent: true);
    Get.put<IChatRepository>(mockChatRepo, permanent: true);
    Get.put<IMessageRepository>(mockMsgRepo, permanent: true);
    Get.put<ILocalMessageRepository>(_FakeLocalMessageRepository(),
        permanent: true);
    Get.put<MediaStateStore>(_FakeMediaStateStore(), permanent: true);
    Get.put<ChatSyncEngine>(_FakeChatSyncEngine(), permanent: true);
    Get.put<auth.AuthController>(FakeAuthController(), permanent: true);
    chatController =
        Get.put<FakeChatController>(FakeChatController(), permanent: true);
  });

  tearDown(() async {
    mockUserRepo.dispose();
    if (Get.isRegistered<FakeChatController>()) {
      await Get.delete<FakeChatController>(force: true);
    }
    if (Get.isRegistered<auth.AuthController>()) {
      await Get.delete<auth.AuthController>(force: true);
    }
    Get.reset();
  });

  group('Phase 02.1.4 — Conversation List Avatar Synchronization Tests', () {
    test('1. Individual chat resolves other user avatar via cached user info',
        () async {
      final otherUser = data_user.AppUser(
        id: 'user_other',
        email: 'other@talkmate.ai',
        displayName: 'Account A',
        photoUrl: 'avatars/account_a.jpg',
        createdAt: DateTime.now(),
      );
      mockUserRepo.setUser(otherUser);

      final conversation = data_chat.Chat(
        id: 'conv_ind_1',
        participantIds: ['user_me', 'user_other'],
        isGroup: false,
        createdAt: DateTime.now(),
      );

      // Initially, mapping triggers user resolution and maps name/avatar
      final initialMapped = chatController.mapChatFromDataForTest(conversation);
      expect(initialMapped.type, ui_chat.ChatType.individual);

      // Await user info fetch and apply
      await Future<void>.delayed(const Duration(milliseconds: 100));

      // After user resolution, mapping receives cached photoUrl and displayName
      final resolvedMapped =
          chatController.mapChatFromDataForTest(conversation);
      expect(resolvedMapped.avatar, equals('avatars/account_a.jpg'));
      expect(resolvedMapped.name, equals('Account A'));
    });

    test(
        '2. Reactive watchById streams updated profile photo for individual chat avatar',
        () async {
      final user = data_user.AppUser(
        id: 'user_remote',
        email: 'remote@talkmate.ai',
        displayName: 'Remote User',
        photoUrl: 'avatars/initial.jpg',
        createdAt: DateTime.now(),
      );
      mockUserRepo.setUser(user);

      final emittedAvatars = <String?>[];
      final sub = mockUserRepo.watchById('user_remote').listen((u) {
        emittedAvatars.add(u?.photoUrl);
      });

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(emittedAvatars.last, equals('avatars/initial.jpg'));

      // Account A updates their photo from another device (Android)
      await mockUserRepo.updateProfile(
        'user_remote',
        photoUrl: 'avatars/updated_profile_photo.jpg',
      );

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(emittedAvatars.last, equals('avatars/updated_profile_photo.jpg'));

      await sub.cancel();
    });

    test(
        '3. Group chat avatar synchronization propagates updated groupPhotoUrl',
        () async {
      final group = await mockChatRepo.createChat(
        participantIds: ['user_me', 'user_other'],
        isGroup: true,
        groupName: 'Engineering Swarm',
      );

      expect(group.groupPhotoUrl, isNull);

      // Direct mapping verifies groupPhotoUrl is mapped to avatar
      final initialMapped = chatController.mapChatFromDataForTest(group);
      expect(initialMapped.avatar, isNull);

      final emittedGroupPhotos = <String?>[];
      final sub = mockChatRepo.watchById(group.id).listen((c) {
        emittedGroupPhotos.add(c?.groupPhotoUrl);
      });

      await Future<void>.delayed(const Duration(milliseconds: 50));

      // Update group photo
      await mockChatRepo.updateGroupMeta(
        chatId: group.id,
        photoUrl: 'groups/new_group_banner.png',
      );

      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(emittedGroupPhotos.last, equals('groups/new_group_banner.png'));

      final updatedGroup = await mockChatRepo.getById(group.id);
      expect(
          updatedGroup?.groupPhotoUrl, equals('groups/new_group_banner.png'));

      final updatedMapped =
          chatController.mapChatFromDataForTest(updatedGroup!);
      expect(updatedMapped.avatar, equals('groups/new_group_banner.png'));

      await sub.cancel();
    });
  });
}
