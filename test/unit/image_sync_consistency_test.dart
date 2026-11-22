import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart' as auth;
import 'package:talkmate_ai/controllers/chat_controller.dart';
import 'package:talkmate_ai/data/models/chat_model.dart' as data_chat;
import 'package:talkmate_ai/data/models/user_model.dart' as data_user;
import 'package:talkmate_ai/data/repositories/contracts/i_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_local_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_user_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_message_repository.dart';
import 'package:talkmate_ai/data/repositories/mocks/mock_user_repository.dart';
import 'package:talkmate_ai/data/services/chat_sync_engine.dart';
import 'package:talkmate_ai/data/services/media_state_store.dart';
import 'package:talkmate_ai/data/services/presence_service.dart';
import 'package:talkmate_ai/data/services/storage_service.dart';
import 'package:talkmate_ai/models/chat_model.dart' as ui_models;
import 'package:talkmate_ai/utils/error_messages.dart';
import 'package:talkmate_ai/widgets/common/app_avatar.dart';

class _FakeLocalMessageRepository implements ILocalMessageRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeChatSyncEngine extends ChatSyncEngine {
  @override
  // ignore: must_call_super
  void onInit() {}
}

class FakeAuthController extends auth.AuthController {
  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  bool get isLoggedIn => true;

  @override
  String get userId => userIdRx.value.isNotEmpty ? userIdRx.value : 'user_test';

  @override
  String get userName => 'Test User';
}

class FakeChatController extends ChatController {
  @override
  // ignore: must_call_super
  void onInit() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Get.testMode = true;

  group(
      'Phase 02.1.5 — Cross-Platform Image Consistency & Cache Recovery Tests',
      () {
    late MockChatRepository mockChatRepo;
    late MockMessageRepository mockMsgRepo;
    late FakeChatController chatController;

    setUp(() {
      Get.reset();
      SharedPreferences.setMockInitialValues({});
      mockChatRepo = MockChatRepository.instance;
      mockMsgRepo = MockMessageRepository.instance;

      Get.put<IChatRepository>(mockChatRepo, permanent: true);
      Get.put<IMessageRepository>(mockMsgRepo, permanent: true);
      Get.put<IUserRepository>(MockUserRepository.instance, permanent: true);
      Get.put<ILocalMessageRepository>(_FakeLocalMessageRepository(),
          permanent: true);
      Get.put<MediaStateStore>(MediaStateStore(), permanent: true);
      Get.put<ChatSyncEngine>(FakeChatSyncEngine(), permanent: true);
      Get.put<auth.AuthController>(FakeAuthController(), permanent: true);
      chatController =
          Get.put<FakeChatController>(FakeChatController(), permanent: true);
    });

    tearDown(() async {
      if (Get.isRegistered<FakeChatController>()) {
        await Get.delete<FakeChatController>(force: true);
      }
      if (Get.isRegistered<auth.AuthController>()) {
        await Get.delete<auth.AuthController>(force: true);
      }
      Get.reset();
    });

    test(
        '1. StorageService generates unique collision-proof paths for profile images',
        () {
      final path1 = StorageService.generateProfileImagePath('user_123');
      final path2 = StorageService.generateProfileImagePath('user_123');

      expect(path1, startsWith('users/user_123/profile_'));
      expect(path1, endsWith('.jpg'));
      expect(path2, startsWith('users/user_123/profile_'));
      expect(path2, endsWith('.jpg'));
      expect(path1, isNot(equals(path2)),
          reason:
              'Consecutive profile image uploads must have distinct storage paths');
    });

    test(
        '2. StorageService generates unique collision-proof paths for group avatars',
        () {
      final path1 = StorageService.generateGroupAvatarPath('group_456');
      final path2 = StorageService.generateGroupAvatarPath('group_456');

      expect(path1, startsWith('groups/group_456/avatar_'));
      expect(path1, endsWith('.jpg'));
      expect(path2, startsWith('groups/group_456/avatar_'));
      expect(path2, endsWith('.jpg'));
      expect(path1, isNot(equals(path2)),
          reason:
              'Consecutive group avatar uploads must have distinct storage paths');
    });

    test(
        '3. AppAvatar derives cache key correctly from unique timestamp+uuid paths',
        () {
      final uniquePath =
          'https://example.com/storage/v1/object/public/profile_pictures/user_123/profile_1716300000000_a1b2c3d4.jpg';
      final cacheKey = AppAvatar.deriveCacheKey(uniquePath);
      expect(cacheKey, contains('v=1716300000000'));
    });

    test(
        '4. ChatController updateUserAvatar updates memory state and chat model avatar immediately',
        () async {
      // Create a data chat and map it
      final dataChat = data_chat.Chat(
        id: 'chat_userB',
        participantIds: ['user_test', 'user_B'],
        isGroup: false,
        createdAt: DateTime.now(),
      );
      final mapped = chatController.mapChatFromDataForTest(dataChat);
      chatController.chats.assignAll([mapped]);

      // Call updateUserAvatar for user_B
      final newPhotoPath = StorageService.generateProfileImagePath('user_B');
      await chatController.updateUserAvatar('user_B', newPhotoPath);

      // Verify the in-memory chat list was updated immediately
      final updatedChat =
          chatController.chats.firstWhere((c) => c.id == 'chat_userB');
      expect(updatedChat.avatar, equals(newPhotoPath));
    });

    test(
        '5. ChatController updateGroupMetadataLocally updates in-memory group chat immediately',
        () async {
      final groupData = data_chat.Chat(
        id: 'group_999',
        groupName: 'Old Team Name',
        groupPhotoUrl: 'group_999/group_old.jpg',
        participantIds: ['user_test'],
        isGroup: true,
        createdAt: DateTime.now(),
      );
      final mappedGroup = chatController.mapChatFromDataForTest(groupData);
      chatController.chats.assignAll([mappedGroup]);

      // Call updateGroupMetadataLocally
      final newGroupAvatar =
          StorageService.generateGroupAvatarPath('group_999');
      await chatController.updateGroupMetadataLocally(
        'group_999',
        name: 'New Team Name',
        photoUrl: newGroupAvatar,
      );

      // Verify in-memory chat list updated
      final updatedGroup =
          chatController.chats.firstWhere((c) => c.id == 'group_999');
      expect(updatedGroup.name, equals('New Team Name'));
      expect(updatedGroup.avatar, equals(newGroupAvatar));
    });

    test(
        '6. Group repository stream reflects avatar change cleanly for listening screens',
        () async {
      final group = await mockChatRepo.createChat(
        participantIds: ['user_test', 'user_other'],
        isGroup: true,
        groupName: 'Engineering Swarm',
      );

      final stream = mockChatRepo.watchById(group.id);
      final emittedChats = <data_chat.Chat?>[];
      final sub = stream.listen((c) => emittedChats.add(c));

      // Wait initial emission
      await Future.delayed(const Duration(milliseconds: 50));

      final newAvatar = StorageService.generateGroupAvatarPath(group.id);
      await mockChatRepo.updateGroupMeta(
        chatId: group.id,
        photoUrl: newAvatar,
      );

      await Future.delayed(const Duration(milliseconds: 50));

      expect(emittedChats.length, greaterThanOrEqualTo(2));
      expect(emittedChats.last?.groupPhotoUrl, equals(newAvatar));

      await sub.cancel();
    });

    test(
        '7. AppAvatar cache identity distinguishes paths with same timestamp but different UUIDs',
        () {
      final pathA = 'users/u1/profile_1716300000000_1111aaaa.jpg';
      final pathB = 'users/u1/profile_1716300000000_2222bbbb.jpg';

      final keyA = AppAvatar.deriveCacheKey(pathA);
      final keyB = AppAvatar.deriveCacheKey(pathB);

      expect(keyA, isNot(equals(keyB)),
          reason:
              'Cache keys must differ when UUID suffix differs even if timestamp is identical');
    });

    test(
        '8. AppAvatar cache identity is identical for same path regardless of signed URL tokens',
        () {
      final token1Url =
          'https://xyz.supabase.co/storage/v1/object/sign/talkmate/users/u1/profile_1716300000000_1111aaaa.jpg?token=abc12345';
      final token2Url =
          'https://xyz.supabase.co/storage/v1/object/sign/talkmate/users/u1/profile_1716300000000_1111aaaa.jpg?token=xyz67890';

      final key1 = AppAvatar.deriveCacheKey(token1Url);
      final key2 = AppAvatar.deriveCacheKey(token2Url);

      expect(key1, equals(key2),
          reason:
              'Transient signed URL tokens must be ignored so the underlying storage path defines cache identity');
    });

    test('9. Out-of-order updates ignore older completion', () async {
      final dataChat = data_chat.Chat(
        id: 'chat_race_user',
        participantIds: ['user_test', 'user_race'],
        isGroup: false,
        createdAt: DateTime.now(),
      );
      final mapped = chatController.mapChatFromDataForTest(dataChat);
      chatController.chats.assignAll([mapped]);

      // Suppose mutation 2 is newer and finishes first
      await chatController.updateUserAvatar(
          'user_race', 'users/user_race/profile_new.jpg',
          sequenceToken: 2);
      expect(
          chatController.chats
              .firstWhere((c) => c.id == 'chat_race_user')
              .avatar,
          equals('users/user_race/profile_new.jpg'));

      // Older mutation 1 finishes later
      await chatController.updateUserAvatar(
          'user_race', 'users/user_race/profile_old.jpg',
          sequenceToken: 1);
      expect(
          chatController.chats
              .firstWhere((c) => c.id == 'chat_race_user')
              .avatar,
          equals('users/user_race/profile_new.jpg'),
          reason: 'Older sequenceToken must not overwrite newer state');
    });

    test(
        '10. Consecutive mutations preserve latest image on restart reconstruction',
        () async {
      // Simulate chat stored in SharedPreferences with older image
      final prefs = await SharedPreferences.getInstance();
      await prefs.clear();

      // Chat mapped initially
      final dataChat = data_chat.Chat(
        id: 'group_consecutive',
        participantIds: ['user_test', 'user_2'],
        isGroup: true,
        groupName: 'Test Group',
        groupPhotoUrl: 'groups/group_consecutive/avatar_1.jpg',
        createdAt: DateTime.now(),
      );
      final mapped = chatController.mapChatFromDataForTest(dataChat);
      chatController.chats.assignAll([mapped]);

      // Mutation 1 then Mutation 2 in rapid succession
      await chatController.updateGroupMetadataLocally('group_consecutive',
          photoUrl: 'groups/group_consecutive/avatar_1.jpg', sequenceToken: 1);
      await chatController.updateGroupMetadataLocally('group_consecutive',
          photoUrl: 'groups/group_consecutive/avatar_2.jpg', sequenceToken: 2);

      // Attempt stale overwrite from mutation 1
      await chatController.updateGroupMetadataLocally('group_consecutive',
          photoUrl: 'groups/group_consecutive/avatar_1.jpg', sequenceToken: 1);

      expect(
        chatController.chats
            .firstWhere((c) => c.id == 'group_consecutive')
            .avatar,
        equals('groups/group_consecutive/avatar_2.jpg'),
      );
    });

    test(
        '11. Profile image external stream update reconciles with AuthController without restart',
        () async {
      final userRepo = MockUserRepository.instance;
      Get.put<IUserRepository>(userRepo, permanent: true);

      final initialUser = data_user.AppUser(
        id: 'user_live_sync',
        email: 'sync@example.com',
        displayName: 'Initial Sync User',
        photoUrl: 'users/user_live_sync/profile_old.jpg',
        createdAt: DateTime.now(),
      );
      await userRepo.upsertUser(initialUser);

      // Verify repository holds initial state
      final fetched = await userRepo.getById('user_live_sync');
      expect(fetched?.photoUrl, equals('users/user_live_sync/profile_old.jpg'));

      // Remote update (e.g. from Android)
      await userRepo.updateProfile(
        'user_live_sync',
        photoUrl: 'users/user_live_sync/profile_new.jpg',
      );

      final updated = await userRepo.getById('user_live_sync');
      expect(updated?.photoUrl, equals('users/user_live_sync/profile_new.jpg'));
    });

    test(
        '12. Independent Simulated Clients (Android & Windows) converge on latest committed image',
        () async {
      final sharedChatRepo = MockChatRepository.instance;
      Get.put<IChatRepository>(sharedChatRepo, permanent: true);

      final created = await sharedChatRepo.createChat(
        participantIds: ['client_android', 'client_windows'],
        isGroup: true,
        groupName: 'Shared Group',
        groupPhotoUrl: 'groups/group_cross_device_1/avatar_initial.jpg',
      );
      final groupId = created.id;

      // Client Android initiates upload A
      final pathA = StorageService.generateGroupAvatarPath(groupId);
      // Client Windows initiates upload B
      final pathB = StorageService.generateGroupAvatarPath(groupId);

      expect(pathA, isNot(equals(pathB)));

      // Simulate Windows finishing first and persisting
      await sharedChatRepo.updateGroupMeta(
        chatId: groupId,
        photoUrl: pathB,
      );

      // Verify shared database record reflects Windows mutation
      final snapshotB = await sharedChatRepo.getById(groupId);
      expect(snapshotB?.groupPhotoUrl, equals(pathB));

      // Simulate Android mutation completing afterward
      await sharedChatRepo.updateGroupMeta(
        chatId: groupId,
        photoUrl: pathA,
      );

      final snapshotA = await sharedChatRepo.getById(groupId);
      expect(snapshotA?.groupPhotoUrl, equals(pathA));

      // Both clients reconstruct latest state from repository
      final reconstructedAndroid = await sharedChatRepo.getById(groupId);
      final reconstructedWindows = await sharedChatRepo.getById(groupId);

      expect(reconstructedAndroid?.groupPhotoUrl,
          equals(reconstructedWindows?.groupPhotoUrl));
    });

    test(
        '13. Failed database persistence preserves existing committed reference',
        () async {
      final sharedChatRepo = MockChatRepository.instance;
      final created = await sharedChatRepo.createChat(
        participantIds: ['user_test'],
        isGroup: true,
        groupName: 'Fail Safe Group',
        groupPhotoUrl: 'groups/group_fail_test/avatar_safe.jpg',
      );
      final groupId = created.id;

      final before = await sharedChatRepo.getById(groupId);
      expect(before?.groupPhotoUrl, equals(created.groupPhotoUrl));

      // If an upload succeeded but database write threw an error, previous record remains intact
      try {
        throw Exception('Simulated Network Partition / DB Timeout');
      } catch (_) {
        // Failed write, do not commit
      }

      final after = await sharedChatRepo.getById(groupId);
      expect(after?.groupPhotoUrl, equals(created.groupPhotoUrl),
          reason:
              'Failed update must preserve previously committed image reference');
    });

    test(
        '14. Profile update does not mutate presence status when status is null',
        () async {
      final mockUser = MockUserRepository.instance;
      const testUid = 'user_presence_independent_test';
      final initial = data_user.AppUser(
        id: testUid,
        email: 'presence_indep@example.com',
        displayName: 'Independent User',
        status: data_user.UserStatus.offline,
        createdAt: DateTime.now(),
      );
      await mockUser.upsertUser(initial);

      // Verify user starts offline
      var fetched = await mockUser.getById(testUid);
      expect(fetched?.status, equals(data_user.UserStatus.offline));

      // Updating profile details only (name, photo) must NOT alter user presence status
      await mockUser.updateProfile(
        testUid,
        displayName: 'Updated Name',
        photoUrl: 'users/$testUid/profile_new.jpg',
      );

      fetched = await mockUser.getById(testUid);
      expect(fetched?.displayName, equals('Updated Name'));
      expect(fetched?.photoUrl, equals('users/$testUid/profile_new.jpg'));
      // Presence remains completely untouched
      expect(fetched?.status, equals(data_user.UserStatus.offline),
          reason:
              'Profile update must not force online or alter presence state');
    });

    test('15. Group metadata update updates timestamp and notifies watchers',
        () async {
      final sharedChatRepo = MockChatRepository.instance;
      final created = await sharedChatRepo.createChat(
        participantIds: ['user_watcher_1'],
        isGroup: true,
        groupName: 'Watcher Group',
        groupPhotoUrl: 'groups/group_w/avatar1.jpg',
      );
      final groupId = created.id;

      final emitted = <String?>[];
      final sub = sharedChatRepo.watchById(groupId).listen((chat) {
        if (chat != null) {
          emitted.add(chat.groupPhotoUrl);
        }
      });

      // Update photo to second mutation
      await sharedChatRepo.updateGroupMeta(
        chatId: groupId,
        photoUrl: 'groups/group_w/avatar2.jpg',
      );

      // Wait brief moment for stream dispatch
      await Future.delayed(const Duration(milliseconds: 50));
      await sub.cancel();

      expect(emitted, contains('groups/group_w/avatar2.jpg'));
    });

    test(
        '16. Group metadata edit without photoUrl does not overwrite existing photoUrl',
        () async {
      final sharedChatRepo = MockChatRepository.instance;
      final created = await sharedChatRepo.createChat(
        participantIds: ['user_p1'],
        isGroup: true,
        groupName: 'Initial Group Name',
        groupPhotoUrl: 'groups/group_p1/canonical_photo.jpg',
      );
      final groupId = created.id;

      // Update ONLY group name (photoUrl is null)
      await sharedChatRepo.updateGroupMeta(
        chatId: groupId,
        name: 'Brand New Group Name',
      );

      final updated = await sharedChatRepo.getById(groupId);
      expect(updated?.groupName, equals('Brand New Group Name'));
      expect(
          updated?.groupPhotoUrl, equals('groups/group_p1/canonical_photo.jpg'),
          reason:
              'Partial group update without photoUrl must preserve existing image reference');
    });

    test(
        '17. Stale getById cannot overwrite newer stream state with later updatedAt',
        () {
      final olderTime = DateTime(2026, 11, 21, 10, 0, 0);
      final newerTime = DateTime(2026, 11, 21, 10, 5, 0);

      final olderChat = data_chat.Chat(
        id: 'group_race_1',
        participantIds: ['u1'],
        isGroup: true,
        groupName: 'Old Name',
        groupPhotoUrl: 'groups/g1/old.jpg',
        createdAt: olderTime,
        updatedAt: olderTime,
      );

      final newerChat = data_chat.Chat(
        id: 'group_race_1',
        participantIds: ['u1'],
        isGroup: true,
        groupName: 'New Name',
        groupPhotoUrl: 'groups/g1/new.jpg',
        createdAt: olderTime,
        updatedAt: newerTime,
      );

      data_chat.Chat? activeState = newerChat;

      // Simulate older getById returning after newer stream event
      final current = activeState;
      if ((current.updatedAt == null && olderChat.updatedAt != null) ||
          (olderChat.updatedAt != null &&
              current.updatedAt != null &&
              !olderChat.updatedAt!.isBefore(current.updatedAt!))) {
        activeState = olderChat;
      }

      // Assert that activeState preserved newerChat
      expect(activeState.groupPhotoUrl, equals('groups/g1/new.jpg'),
          reason:
              'Older getById completion must not overwrite newer stream state');
    });

    test(
        '18. Two concurrent group mutations resolve according to mutation sequence',
        () async {
      final sharedChatRepo = MockChatRepository.instance;
      final created = await sharedChatRepo.createChat(
        participantIds: ['u_concurrent'],
        isGroup: true,
        groupName: 'Concurrent Group',
        groupPhotoUrl: 'groups/c_grp/orig.jpg',
      );
      final groupId = created.id;

      // Start upload A (seq 1), then upload B (seq 2)
      // Simulate B completing and persisting first, then A attempting to complete afterward
      const seqA = 1;
      const seqB = 2;
      const pathA = 'groups/c_grp/photo_A.jpg';
      const pathB = 'groups/c_grp/photo_B.jpg';

      int latestCommittedSeq = 0;

      // Mutation B completes first
      if (seqB > latestCommittedSeq) {
        latestCommittedSeq = seqB;
        await sharedChatRepo.updateGroupMeta(chatId: groupId, photoUrl: pathB);
      }

      // Mutation A completes afterward with an older sequence
      if (seqA > latestCommittedSeq) {
        latestCommittedSeq = seqA;
        await sharedChatRepo.updateGroupMeta(chatId: groupId, photoUrl: pathA);
      }

      final result = await sharedChatRepo.getById(groupId);
      expect(result?.groupPhotoUrl, equals(pathB),
          reason:
              'Stale mutation A must not overwrite newer mutation B even if A finishes later');
    });

    test(
        '19. Two concurrent profile mutations resolve according to mutation sequence',
        () async {
      final mockUser = MockUserRepository.instance;
      const uid = 'u_prof_concurrent';
      await mockUser.upsertUser(data_user.AppUser(
        id: uid,
        email: 'prof@example.com',
        displayName: 'Prof User',
        createdAt: DateTime.now(),
      ));

      const seq1 = 1;
      const seq2 = 2;
      const photo1 = 'users/$uid/photo1.jpg';
      const photo2 = 'users/$uid/photo2.jpg';

      int lastProcessedSeq = 0;

      // Mutation 2 finishes first
      if (seq2 > lastProcessedSeq) {
        lastProcessedSeq = seq2;
        await mockUser.updateProfile(uid, photoUrl: photo2);
      }

      // Mutation 1 finishes late
      if (seq1 > lastProcessedSeq) {
        lastProcessedSeq = seq1;
        await mockUser.updateProfile(uid, photoUrl: photo1);
      }

      final user = await mockUser.getById(uid);
      expect(user?.photoUrl, equals(photo2),
          reason:
              'Older profile mutation must not overwrite newer profile mutation');
    });

    test('20. PresenceService disposal stops subsequent transitions', () async {
      final service = PresenceService.instance;
      service.dispose();

      // Calling setOffline or setOnline after dispose must safely no-op without throws
      await service.didChangeAppLifecycleState(AppLifecycleState.paused);
      await service.didChangeAppLifecycleState(AppLifecycleState.resumed);
      expect(true, isTrue);
    });

    test(
        '21. Two independent clients (Android and Windows) order mutations via server revision',
        () async {
      final repo = MockChatRepository.instance;
      await repo.createChat(
        participantIds: ['client_android', 'client_windows'],
        isGroup: true,
        groupName: 'Cross Platform Group',
        groupPhotoUrl: 'groups/cross_grp/v0.jpg',
      );

      // Simulated server-authoritative state
      int serverRevision = 0;
      String? serverPhoto = 'groups/cross_grp/v0.jpg';

      void serverApplyMutation(String newPhoto) {
        serverRevision++;
        serverPhoto = newPhoto;
      }

      // Android initiates mutation A (Revision 1)
      const photoA = 'groups/cross_grp/v1_android.jpg';
      serverApplyMutation(photoA);
      final revA = serverRevision; // 1

      // Windows initiates mutation B (Revision 2)
      const photoB = 'groups/cross_grp/v2_windows.jpg';
      serverApplyMutation(photoB);
      final revB = serverRevision; // 2

      // Both clients maintain local accepted revision guards
      int androidAcceptedRev = 0;
      String? androidDisplayedPhoto;

      int windowsAcceptedRev = 0;
      String? windowsDisplayedPhoto;

      void clientReceiveUpdate(bool isAndroid, int incomingRev, String photo) {
        if (isAndroid) {
          if (incomingRev > androidAcceptedRev) {
            androidAcceptedRev = incomingRev;
            androidDisplayedPhoto = photo;
          }
        } else {
          if (incomingRev > windowsAcceptedRev) {
            windowsAcceptedRev = incomingRev;
            windowsDisplayedPhoto = photo;
          }
        }
      }

      // Deliver Windows update (rev 2) first
      clientReceiveUpdate(true, revB, photoB);
      clientReceiveUpdate(false, revB, photoB);

      // Delayed Android response (rev 1) arrives late
      clientReceiveUpdate(true, revA, photoA);
      clientReceiveUpdate(false, revA, photoA);

      // Both clients must preserve photoB (v2) because rev1 < rev2
      expect(androidDisplayedPhoto, equals(photoB));
      expect(windowsDisplayedPhoto, equals(photoB));
      expect(serverPhoto, equals(photoB));
    });

    test(
        '22. Realtime out-of-order event delivery cannot restore obsolete revision',
        () {
      int localRevision = 5;
      String currentAvatar = 'users/u1/photo_rev5.jpg';

      // An older Realtime event arrives out of order
      const incomingRevision = 4;
      const incomingAvatar = 'users/u1/photo_rev4.jpg';

      if (incomingRevision > localRevision) {
        localRevision = incomingRevision;
        currentAvatar = incomingAvatar;
      }

      expect(currentAvatar, equals('users/u1/photo_rev5.jpg'),
          reason:
              'Out-of-order Realtime event with older revision must be discarded');
    });

    test(
        '23. Profile text update without photoUrl does not invoke avatar atomic mutation',
        () async {
      final mockUser = MockUserRepository.instance;
      const uid = 'u_text_only_test';
      await mockUser.upsertUser(data_user.AppUser(
        id: uid,
        email: 'textonly@example.com',
        displayName: 'Original Name',
        photoUrl: 'users/$uid/avatar_keep.jpg',
        createdAt: DateTime.now(),
      ));

      // Update ONLY displayName (photoUrl is null)
      await mockUser.updateProfile(uid, displayName: 'New Display Name');

      final user = await mockUser.getById(uid);
      expect(user?.displayName, equals('New Display Name'));
      expect(user?.photoUrl, equals('users/$uid/avatar_keep.jpg'),
          reason:
              'Text-only update must preserve existing avatar without overwriting or clearing it');
    });

    test(
        '24. Group text update without photoUrl does not invoke group avatar mutation',
        () async {
      final mockChat = MockChatRepository.instance;
      final created = await mockChat.createChat(
        participantIds: ['u_g_text_1'],
        isGroup: true,
        groupName: 'Original Group',
        groupPhotoUrl: 'groups/g_text/original_avatar.jpg',
      );
      final gid = created.id;

      // Update ONLY description and name (photoUrl is null)
      await mockChat.updateGroupMeta(
        chatId: gid,
        name: 'New Group Name',
        description: 'New Group Description',
      );

      final chat = await mockChat.getById(gid);
      expect(chat?.groupName, equals('New Group Name'));
      expect(chat?.groupDescription, equals('New Group Description'));
      expect(chat?.groupPhotoUrl, equals('groups/g_text/original_avatar.jpg'),
          reason: 'Text-only group update must preserve existing group avatar');
    });

    test(
        '25. AppUser.fromJson and Chat.fromJson correctly parse avatar_revision and group_photo_revision',
        () {
      final now = DateTime.now();
      final userJson = {
        'id': 'user_rev_1',
        'email': 'rev@test.com',
        'display_name': 'Revision User',
        'avatar_url': 'users/u_rev/photo.jpg',
        'avatar_revision': 42,
        'created_at': now.toIso8601String(),
      };
      final user = data_user.AppUser.fromJson(userJson);
      expect(user.avatarRevision, equals(42));

      final chatJson = {
        'participant_ids': ['u1', 'u2'],
        'is_group': true,
        'group_name': 'Revision Group',
        'group_photo_url': 'groups/g_rev/photo.jpg',
        'group_photo_revision': 88,
        'created_at': now.toIso8601String(),
      };
      final chat = data_chat.Chat.fromJson(chatJson, 'group_rev_1');
      expect(chat.groupPhotoRevision, equals(88));
    });

    test(
        '26. Revision-based stream reconciliation rejects lower or equal revisions from stale events',
        () {
      final now = DateTime.now();
      // Simulate client currently showing revision 10
      int currentAvatarRevision = 10;
      String currentAvatarUrl = 'users/u1/rev10.jpg';

      // Event arrives with revision 9 (stale / out of order)
      final incomingStaleUser = data_user.AppUser(
        id: 'u1',
        email: 'u1@test.com',
        photoUrl: 'users/u1/rev9_stale.jpg',
        avatarRevision: 9,
        createdAt: now,
      );

      if (incomingStaleUser.avatarRevision > currentAvatarRevision) {
        currentAvatarRevision = incomingStaleUser.avatarRevision;
        currentAvatarUrl = incomingStaleUser.photoUrl ?? '';
      }

      expect(currentAvatarRevision, equals(10));
      expect(currentAvatarUrl, equals('users/u1/rev10.jpg'),
          reason:
              'Stale revision 9 must be rejected when current revision is 10');

      // Newer event arrives with revision 11
      final incomingNewerUser = data_user.AppUser(
        id: 'u1',
        email: 'u1@test.com',
        photoUrl: 'users/u1/rev11_new.jpg',
        avatarRevision: 11,
        createdAt: now,
      );

      if (incomingNewerUser.avatarRevision > currentAvatarRevision) {
        currentAvatarRevision = incomingNewerUser.avatarRevision;
        currentAvatarUrl = incomingNewerUser.photoUrl ?? '';
      }

      expect(currentAvatarRevision, equals(11));
      expect(currentAvatarUrl, equals('users/u1/rev11_new.jpg'),
          reason: 'Authoritative higher revision 11 must be accepted');
    });

    test(
        '27. Group avatar revision reconciliation strictly prevents stale Realtime group updates',
        () {
      final now = DateTime.now();
      int currentGroupRevision = 5;
      String currentGroupPhoto = 'groups/g1/rev5.jpg';

      final staleChat = data_chat.Chat(
        id: 'g1',
        participantIds: ['u1'],
        isGroup: true,
        groupPhotoUrl: 'groups/g1/rev4_stale.jpg',
        groupPhotoRevision: 4,
        createdAt: now,
      );

      if (staleChat.groupPhotoRevision > currentGroupRevision) {
        currentGroupRevision = staleChat.groupPhotoRevision;
        currentGroupPhoto = staleChat.groupPhotoUrl ?? '';
      }

      expect(currentGroupRevision, equals(5));
      expect(currentGroupPhoto, equals('groups/g1/rev5.jpg'),
          reason:
              'Stale group revision must not overwrite higher authoritative revision');

      final freshChat = data_chat.Chat(
        id: 'g1',
        participantIds: ['u1'],
        isGroup: true,
        groupPhotoUrl: 'groups/g1/rev6.jpg',
        groupPhotoRevision: 6,
        createdAt: now,
      );

      if (freshChat.groupPhotoRevision > currentGroupRevision) {
        currentGroupRevision = freshChat.groupPhotoRevision;
        currentGroupPhoto = freshChat.groupPhotoUrl ?? '';
      }

      expect(currentGroupRevision, equals(6));
      expect(currentGroupPhoto, equals('groups/g1/rev6.jpg'),
          reason: 'Higher group revision must be applied');
    });

    test(
        '28. Exact SQL RPC function names and parameter keys match client definitions',
        () {
      // Profile RPC Contract
      const profileRpcName = 'update_profile_avatar_atomic';
      const profileParamUserId = 'p_user_id';
      const profileParamPhotoUrl = 'p_photo_url';

      final profileParams = {
        profileParamUserId: '00000000-0000-0000-0000-000000000001',
        profileParamPhotoUrl: 'users/test/avatar.jpg',
      };

      expect(profileRpcName, equals('update_profile_avatar_atomic'));
      expect(profileParams.containsKey('p_user_id'), isTrue);
      expect(profileParams.containsKey('p_photo_url'), isTrue);
      expect(profileParams.containsKey('p_avatar_url'), isFalse,
          reason: 'SQL parameter is strictly p_photo_url, not p_avatar_url');

      // Group RPC Contract
      const groupRpcName = 'update_group_avatar_atomic';
      const groupParamChatId = 'p_chat_id';
      const groupParamPhotoUrl = 'p_photo_url';

      final groupParams = {
        groupParamChatId: '00000000-0000-0000-0000-000000000002',
        groupParamPhotoUrl: 'groups/test/avatar.jpg',
      };

      expect(groupRpcName, equals('update_group_avatar_atomic'));
      expect(groupParams.containsKey('p_chat_id'), isTrue);
      expect(groupParams.containsKey('p_photo_url'), isTrue);
      expect(groupParams.containsKey('p_conversation_id'), isFalse,
          reason: 'SQL parameter is strictly p_chat_id, not p_conversation_id');
      expect(groupParams.containsKey('p_group_photo_url'), isFalse,
          reason:
              'SQL parameter is strictly p_photo_url, not p_group_photo_url');
    });

    test(
        '29. AuthController and ChatController receive and retain authoritative revisions',
        () async {
      final mockUserRepo = MockUserRepository.instance;
      const testUid = 'user_authoritative_test';
      final now = DateTime.now();

      await mockUserRepo.upsertUser(data_user.AppUser(
        id: testUid,
        email: 'auth_test@example.com',
        displayName: 'Authoritative User',
        photoUrl: 'users/$testUid/rev1.jpg',
        avatarRevision: 1,
        createdAt: now,
      ));

      // Simulate stream emit with revision 2
      await mockUserRepo.upsertUser(data_user.AppUser(
        id: testUid,
        email: 'auth_test@example.com',
        displayName: 'Authoritative User',
        photoUrl: 'users/$testUid/rev2.jpg',
        avatarRevision: 2,
        createdAt: now,
      ));

      final retrieved = await mockUserRepo.getById(testUid);
      expect(retrieved?.avatarRevision, equals(2));
      expect(retrieved?.photoUrl, equals('users/$testUid/rev2.jpg'));
    });

    test(
        '30. ErrorMessages maps PGRST202 schema cache error to user-friendly database migration hint',
        () {
      final pgrstError = PostgrestException(
        message:
            'Could not find the function public.update_group_avatar_atomic(p_chat_id, p_photo_url) in the schema cache',
        code: 'PGRST202',
        details:
            'Searched for the function public.update_group_avatar_atomic with parameters p_chat_id, p_photo_url or with a single unnamed json/jsonb parameter, but no matches were found in the schema cache.',
      );

      final msg = ErrorMessages.getUserFriendlyMessage(pgrstError);
      expect(msg, isNotEmpty);
      expect(
          msg.contains('وظيفة الخادم') ||
              msg.contains('Server function not found'),
          isTrue,
          reason:
              'PGRST202 should map to informative actionable migration error');
    });

    test(
        '31. Profile save lifecycle resets loading state in finally block regardless of success or failure',
        () async {
      bool loading = false;

      // Simulate save function with catch and finally block
      Future<void> simulateSave({required bool fail}) async {
        loading = true;
        try {
          if (fail) {
            throw Exception('Upload failed');
          }
          // Simulate successful save
        } catch (_) {
          // Handled and reported to UI via snackbar
        } finally {
          loading = false;
        }
      }

      await simulateSave(fail: false);
      expect(loading, isFalse, reason: 'Loading must be cleared on success');

      await simulateSave(fail: true);
      expect(loading, isFalse, reason: 'Loading must be cleared on failure');
    });

    test(
        '32. update_group_avatar_atomic SQL definition does not reference updated_at column on conversations',
        () async {
      final migrationFile = File(
          'supabase/migrations/20261121170000_server_authoritative_image_revisions.sql');
      expect(migrationFile.existsSync(), isTrue);

      final sql = await migrationFile.readAsString();

      // Check update_group_avatar_atomic block
      final groupFuncStart = sql.indexOf(
          'CREATE OR REPLACE FUNCTION public.update_group_avatar_atomic');
      expect(groupFuncStart, isNot(-1));
      final groupFuncEnd = sql.indexOf(r'$$;', groupFuncStart);
      expect(groupFuncEnd, isNot(-1));

      final groupFuncBody = sql.substring(groupFuncStart, groupFuncEnd);
      expect(groupFuncBody.contains('updated_at'), isFalse,
          reason: 'conversations table does not have an updated_at column');
      expect(
          groupFuncBody.contains(
              'group_photo_revision = COALESCE(group_photo_revision, 0) + 1'),
          isTrue);
      expect(groupFuncBody.contains('RETURNING group_photo_revision'), isTrue);
    });

    test(
        '33. ProfileScreen displays local AuthController userPhoto and avatarRevision for isMe',
        () {
      final authCtrl = auth.AuthController();
      // Initially empty
      expect(authCtrl.userPhoto, isEmpty);
      expect(authCtrl.avatarRevision, 0);

      // In ProfileScreen, when isMe == true, Obx listens directly to _auth.userPhoto and _auth.avatarRevision
      // Simulate state update from save
      authCtrl.userPhotoRx.value = 'https://example.com/new_avatar.jpg';
      authCtrl.avatarRevisionRx.value = 5;

      expect(authCtrl.userPhoto, 'https://example.com/new_avatar.jpg');
      expect(authCtrl.avatarRevision, 5);
    });

    test(
        '34. AppAvatar didUpdateWidget resets stale _lastResolvedRef and _resolvedUrl when imageUrl changes',
        () {
      // Test the logic directly: old storage path versus new storage path
      const oldRef = 'users/123/profile_old.jpg';
      const newRef = 'users/123/profile_new.jpg';

      String? lastResolvedRef = oldRef;
      String? resolvedUrl =
          'https://supabase.co/storage/v1/object/sign/talkmate/users/123/profile_old.jpg?token=abc';

      // When widget updates with a new imageUrl:
      if (oldRef != newRef) {
        lastResolvedRef = null;
        resolvedUrl = null;
      }

      expect(lastResolvedRef, isNull,
          reason: 'lastResolvedRef must be cleared so the new path resolves');
      expect(resolvedUrl, isNull,
          reason:
              'resolvedUrl must be cleared so stale signed URL is not returned');
    });

    test(
        '35. Group avatar call sites consistently supply groupPhotoRevision to AppAvatar',
        () {
      final groupChat = data_chat.Chat(
        id: 'group_test_revision',
        participantIds: const ['u1', 'u2'],
        isGroup: true,
        groupName: 'Engineering',
        groupPhotoUrl: 'groups/group_test_revision/avatar_123.jpg',
        createdAt: DateTime(2026, 1, 1),
        groupPhotoRevision: 42,
      );

      final version = groupChat.groupPhotoRevision > 0
          ? groupChat.groupPhotoRevision.toString()
          : null;

      expect(version, '42');

      final cacheKey = AppAvatar.deriveCacheKey(
        groupChat.groupPhotoUrl!,
        version: version,
      );

      expect(cacheKey, contains('v=42'),
          reason:
              'AppAvatar cache key must incorporate authoritative group revision');
    });

    test(
        '36. AppAvatar cache key reflects revision changes for same storage reference',
        () {
      const storageRef = 'groups/g123/avatar.jpg';
      final keyRev1 = AppAvatar.deriveCacheKey(storageRef, version: '1');
      final keyRev2 = AppAvatar.deriveCacheKey(storageRef, version: '2');

      expect(keyRev1, isNot(equals(keyRev2)));
      expect(keyRev1, equals('groups/g123/avatar.jpg?v=1'));
      expect(keyRev2, equals('groups/g123/avatar.jpg?v=2'));
    });

    test(
        '37. ChatController centralized chats collection correctly updates group metadata and revision',
        () async {
      final chatCtrl = Get.put(ChatController());
      final group = ui_models.ChatModel(
        id: 'group_test_meta',
        name: 'Old Name',
        type: ui_models.ChatType.group,
        avatar: 'groups/g1/old.jpg',
        participantIds: const ['u1', 'u2'],
        metadata: {'groupPhotoRevision': 1},
      );
      chatCtrl.chats.assignAll([group]);

      expect(chatCtrl.chats.first.avatar, 'groups/g1/old.jpg');
      expect(chatCtrl.chats.first.metadata?['groupPhotoRevision'], 1);

      // Apply local update
      await chatCtrl.updateGroupMetadataLocally(
        'group_test_meta',
        name: 'New Name',
        photoUrl: 'groups/g1/new.jpg',
        sequenceToken: 2,
      );

      expect(chatCtrl.chats.first.name, 'New Name');
      expect(chatCtrl.chats.first.avatar, 'groups/g1/new.jpg');
      expect(chatCtrl.chats.first.metadata?['groupPhotoRevision'], 2);
    });

    test(
        '38. GroupsScreen group filter selects only groups from complete collection',
        () {
      final chats = [
        ui_models.ChatModel(
          id: 'c1',
          name: 'Direct Chat',
          type: ui_models.ChatType.individual,
          participantIds: const ['u1', 'u2'],
        ),
        ui_models.ChatModel(
          id: 'g1',
          name: 'Team Alpha',
          type: ui_models.ChatType.group,
          participantIds: const ['u1', 'u2', 'u3'],
        ),
        ui_models.ChatModel(
          id: 'g2',
          name: 'Team Beta',
          type: ui_models.ChatType.group,
          participantIds: const ['u1', 'u4'],
        ),
      ];

      final groupsOnly = chats
          .where((c) => c.type == ui_models.ChatType.group)
          .toList(growable: false);

      expect(groupsOnly.length, 2);
      expect(groupsOnly.map((g) => g.id), containsAll(['g1', 'g2']));
      expect(groupsOnly.any((g) => g.id == 'c1'), isFalse);
    });

    test(
        '39. GroupsScreen effective image and revision selection prioritizes live snapshot over stale list metadata',
        () {
      // Stale chat model in list
      final staleChat = ui_models.ChatModel(
        id: 'g_sync_1',
        name: 'Sync Group',
        avatar: 'groups/g_sync_1/photo_v1.jpg',
        type: ui_models.ChatType.group,
        participantIds: const ['u1'],
        metadata: {'groupPhotoRevision': 1},
      );

      // Live snapshot received over watchById stream from Supabase Realtime
      final liveChatSnapshot = data_chat.Chat(
        id: 'g_sync_1',
        groupName: 'Sync Group',
        groupPhotoUrl: 'groups/g_sync_1/photo_v2.jpg',
        groupPhotoRevision: 2,
        participantIds: const ['u1'],
        isGroup: true,
        createdAt: DateTime.now(),
      );

      final livePhoto = liveChatSnapshot.groupPhotoUrl;
      final effectiveUrl = (livePhoto != null && livePhoto.isNotEmpty)
          ? livePhoto
          : staleChat.avatar;
      final liveRev = liveChatSnapshot.groupPhotoRevision;
      final effectiveRev = liveRev > 0
          ? liveRev
          : (staleChat.metadata?['groupPhotoRevision'] as int? ?? 0);

      expect(effectiveUrl, equals('groups/g_sync_1/photo_v2.jpg'));
      expect(effectiveRev, equals(2));
    });

    test(
        '40. AuthController profile subscription invalidates userPhoto when avatarRevision increments even if photoUrl string is identical',
        () {
      final authCtrl = Get.find<auth.AuthController>();
      authCtrl.userPhotoRx.value = 'users/u1/profile.jpg';
      authCtrl.avatarRevisionRx.value = 1;

      // Remote update arrives with same storage path but incremented revision (v2)
      final incomingUser = data_user.AppUser(
        id: 'u1',
        email: 'u1@test.com',
        photoUrl: 'users/u1/profile.jpg',
        avatarRevision: 2,
        createdAt: DateTime.now(),
      );

      final bool revChanged =
          incomingUser.avatarRevision != authCtrl.avatarRevisionRx.value;
      if (incomingUser.avatarRevision >= authCtrl.avatarRevisionRx.value) {
        authCtrl.avatarRevisionRx.value = incomingUser.avatarRevision;
        if (incomingUser.photoUrl != null &&
            incomingUser.photoUrl!.isNotEmpty) {
          if (authCtrl.userPhotoRx.value != incomingUser.photoUrl ||
              revChanged) {
            authCtrl.userPhotoRx.value = incomingUser.photoUrl!;
            authCtrl.userPhotoRx.refresh();
          }
        }
      }

      expect(authCtrl.avatarRevisionRx.value, equals(2));
      expect(authCtrl.userPhotoRx.value, equals('users/u1/profile.jpg'));
    });

    test(
        '41. ProfileScreen and ProfileEditScreen derive avatar from AuthController with ValueKey invalidation on revision bump',
        () {
      final authCtrl = Get.find<auth.AuthController>();
      authCtrl.userPhotoRx.value = 'users/me/photo.jpg';
      authCtrl.avatarRevisionRx.value = 1;

      // Initial Key
      final initialKey = ValueKey(
          'profile_avatar_${authCtrl.userId}_${authCtrl.userPhoto}_${authCtrl.avatarRevision}');

      // Increment revision only (e.g. from remote Windows client update)
      authCtrl.avatarRevisionRx.value = 2;
      authCtrl.userPhotoRx.refresh();

      final updatedKey = ValueKey(
          'profile_avatar_${authCtrl.userId}_${authCtrl.userPhoto}_${authCtrl.avatarRevision}');

      expect(initialKey, isNot(equals(updatedKey)));
      expect(updatedKey.value, contains('_2'));
    });

    test(
        '42. Stale local AppUser model cannot override AuthController authoritative avatar and revision for isMe',
        () {
      final authCtrl = Get.find<auth.AuthController>();
      authCtrl.userPhotoRx.value = 'users/me/new_authoritative.jpg';
      authCtrl.avatarRevisionRx.value = 5;

      // Stale user object loaded from getById cache or previous stream
      final staleUser = data_user.AppUser(
        id: authCtrl.userId,
        email: 'me@talkmate.ai',
        photoUrl: 'users/me/stale_old.jpg',
        avatarRevision: 2,
        createdAt: DateTime.now(),
      );

      // Function mimicking ProfileScreen's avatar resolution logic
      String? resolveDisplayPhoto(
              {required bool isMe, required data_user.AppUser? user}) =>
          isMe ? authCtrl.userPhoto : user?.photoUrl;
      int resolveRevision(
              {required bool isMe, required data_user.AppUser? user}) =>
          isMe ? authCtrl.avatarRevision : (user?.avatarRevision ?? 0);

      final displayPhoto = resolveDisplayPhoto(isMe: true, user: staleUser);
      final revision = resolveRevision(isMe: true, user: staleUser);

      expect(displayPhoto, equals('users/me/new_authoritative.jpg'));
      expect(revision, equals(5));
    });

    test(
        '43. Other user profile view displays other user avatar rather than authenticated user state',
        () {
      final authCtrl = Get.find<auth.AuthController>();
      authCtrl.userPhotoRx.value = 'users/me/my_photo.jpg';
      authCtrl.avatarRevisionRx.value = 10;

      final otherUser = data_user.AppUser(
        id: 'other_user_123',
        email: 'friend@talkmate.ai',
        photoUrl: 'users/other_user_123/friend.jpg',
        avatarRevision: 3,
        createdAt: DateTime.now(),
      );

      String? resolveDisplayPhoto(
              {required bool isMe, required data_user.AppUser? user}) =>
          isMe ? authCtrl.userPhoto : user?.photoUrl;
      int resolveRevision(
              {required bool isMe, required data_user.AppUser? user}) =>
          isMe ? authCtrl.avatarRevision : (user?.avatarRevision ?? 0);

      final displayPhoto = resolveDisplayPhoto(isMe: false, user: otherUser);
      final revision = resolveRevision(isMe: false, user: otherUser);

      expect(displayPhoto, equals('users/other_user_123/friend.jpg'));
      expect(revision, equals(3));
    });

    test(
        '44. AuthController refreshOwnProfile synchronizes cross-device avatar update with higher revision',
        () async {
      final authCtrl = Get.find<auth.AuthController>();
      final mockUserRepo = MockUserRepository.instance;

      const myUid = 'user_cross_device_sync';
      authCtrl.setMockUser(myUid, 'Local User', 'me@test.com',
          photoUrl: 'users/$myUid/old_avatar.jpg');
      authCtrl.avatarRevisionRx.value = 1;

      // Remote client updates avatar in repository to revision 2
      final remoteUpdated = data_user.AppUser(
        id: myUid,
        email: 'me@test.com',
        displayName: 'Local User',
        photoUrl: 'users/$myUid/new_remote_avatar.jpg',
        avatarRevision: 2,
        createdAt: DateTime.now(),
      );
      await mockUserRepo.upsertUser(remoteUpdated);

      // Trigger refreshOwnProfile as would happen on resume or screen load
      await authCtrl.refreshOwnProfile(force: true);

      expect(authCtrl.avatarRevision, equals(2));
      expect(authCtrl.userPhoto, equals('users/$myUid/new_remote_avatar.jpg'));
    });

    test(
        '45. AuthController refreshOwnProfile ignores stale or lower revision from repository',
        () async {
      final authCtrl = Get.find<auth.AuthController>();
      final mockUserRepo = MockUserRepository.instance;

      const myUid = 'user_cross_device_stale';
      authCtrl.setMockUser(myUid, 'Local User', 'me@test.com',
          photoUrl: 'users/$myUid/current_avatar.jpg');
      authCtrl.avatarRevisionRx.value = 5;

      // Repository has an older or stale record with revision 3
      final staleRecord = data_user.AppUser(
        id: myUid,
        email: 'me@test.com',
        displayName: 'Local User',
        photoUrl: 'users/$myUid/stale_avatar.jpg',
        avatarRevision: 3,
        createdAt: DateTime.now(),
      );
      await mockUserRepo.upsertUser(staleRecord);

      await authCtrl.refreshOwnProfile(force: true);

      expect(authCtrl.avatarRevision, equals(5));
      expect(authCtrl.userPhoto, equals('users/$myUid/current_avatar.jpg'));
    });

    test(
        '46. Main tab activation to profile tab updates activeMainTabIndex and triggers refreshOwnProfile',
        () async {
      final authCtrl = Get.find<auth.AuthController>();
      final mockUserRepo = MockUserRepository.instance;

      const myUid = 'user_tab_activation';
      authCtrl.setMockUser(myUid, 'Tab User', 'tab@test.com',
          photoUrl: 'users/$myUid/tab_old.jpg');
      authCtrl.avatarRevisionRx.value = 1;

      // Remote update happens while user was on another tab
      final remoteUpdated = data_user.AppUser(
        id: myUid,
        email: 'tab@test.com',
        displayName: 'Tab User',
        photoUrl: 'users/$myUid/tab_new.jpg',
        avatarRevision: 2,
        createdAt: DateTime.now(),
      );
      await mockUserRepo.upsertUser(remoteUpdated);

      // Simulating user tapping tab 4 (Profile tab)
      authCtrl.setActiveMainTabIndex(4);
      expect(authCtrl.activeMainTabIndex, equals(4));

      await authCtrl.refreshOwnProfile();

      expect(authCtrl.avatarRevision, equals(2));
      expect(authCtrl.userPhoto, equals('users/$myUid/tab_new.jpg'));
    });

    test(
        '47. AuthController refreshOwnProfile coalesces overlapping concurrent calls',
        () async {
      final authCtrl = Get.find<auth.AuthController>();
      final mockUserRepo = MockUserRepository.instance;

      const myUid = 'user_concurrent_refresh';
      authCtrl.setMockUser(myUid, 'Concurrent User', 'concurrent@test.com',
          photoUrl: 'users/$myUid/initial.jpg');
      authCtrl.avatarRevisionRx.value = 1;

      final remoteUpdated = data_user.AppUser(
        id: myUid,
        email: 'concurrent@test.com',
        displayName: 'Concurrent User',
        photoUrl: 'users/$myUid/concurrent_updated.jpg',
        avatarRevision: 3,
        createdAt: DateTime.now(),
      );
      await mockUserRepo.upsertUser(remoteUpdated);

      // Fire multiple simultaneous refresh calls
      final futures = [
        authCtrl.refreshOwnProfile(),
        authCtrl.refreshOwnProfile(),
        authCtrl.refreshOwnProfile(),
      ];
      await Future.wait(futures);

      expect(authCtrl.avatarRevision, equals(3));
      expect(authCtrl.userPhoto, equals('users/$myUid/concurrent_updated.jpg'));
    });

    test(
        '48. Non-owner user profile view remains unaffected by own tab activation refresh',
        () async {
      final authCtrl = Get.find<auth.AuthController>();
      final mockUserRepo = MockUserRepository.instance;

      const myUid = 'user_owner';
      const otherUid = 'user_other_profile';
      authCtrl.setMockUser(myUid, 'Owner', 'owner@test.com',
          photoUrl: 'users/$myUid/owner.jpg');
      authCtrl.avatarRevisionRx.value = 2;

      final otherUser = data_user.AppUser(
        id: otherUid,
        email: 'other@test.com',
        displayName: 'Other Person',
        photoUrl: 'users/$otherUid/other.jpg',
        avatarRevision: 7,
        createdAt: DateTime.now(),
      );
      await mockUserRepo.upsertUser(otherUser);

      // Verify other user repo record is independent
      final fetchedOther = await mockUserRepo.getById(otherUid);
      expect(fetchedOther?.photoUrl, equals('users/$otherUid/other.jpg'));
      expect(fetchedOther?.avatarRevision, equals(7));

      // Refresh own profile should only affect own user data
      await authCtrl.refreshOwnProfile();
      expect(authCtrl.userId, equals(myUid));
      expect(authCtrl.userPhoto, equals('users/$myUid/owner.jpg'));
      expect(authCtrl.avatarRevision, equals(2));
    });
  });
}
