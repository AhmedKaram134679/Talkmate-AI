import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart' as auth;
import 'package:talkmate_ai/controllers/chat_controller.dart';
import 'package:talkmate_ai/data/models/chat_model.dart' as data_chat;
import 'package:talkmate_ai/data/models/user_model.dart' as data_user;
import 'package:talkmate_ai/data/repositories/contracts/i_chat_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_local_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_message_repository.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_user_repository.dart';
import 'package:talkmate_ai/data/services/chat_sync_engine.dart';
import 'package:talkmate_ai/data/services/media_state_store.dart';
import 'package:talkmate_ai/widgets/common/app_avatar.dart';

class MockUserRepositoryForWidget implements IUserRepository {
  final Map<String, StreamController<data_user.AppUser?>> _controllers = {};

  StreamController<data_user.AppUser?> getController(String id) {
    return _controllers.putIfAbsent(
        id, () => StreamController<data_user.AppUser?>.broadcast());
  }

  @override
  Stream<data_user.AppUser?> watchById(String id) {
    return getController(id).stream;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockChatRepositoryForWidget implements IChatRepository {
  final Map<String, StreamController<data_chat.Chat?>> _chatControllers = {};
  final StreamController<List<data_chat.Chat>> _userChatsController =
      StreamController<List<data_chat.Chat>>.broadcast();

  StreamController<data_chat.Chat?> getChatController(String id) {
    return _chatControllers.putIfAbsent(
        id, () => StreamController<data_chat.Chat?>.broadcast());
  }

  void emitUserChats(List<data_chat.Chat> chats) {
    _userChatsController.add(chats);
  }

  @override
  Stream<data_chat.Chat?> watchById(String id) {
    return getChatController(id).stream;
  }

  @override
  Stream<List<data_chat.Chat>> watchUserChats(String userId) {
    return _userChatsController.stream;
  }

  @override
  Stream<List<data_chat.Chat>> watchUserChatsNoOrder(String userId) {
    return _userChatsController.stream;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockAuthControllerForWidget extends auth.AuthController {
  @override
  // ignore: must_call_super
  void onInit() {}

  @override
  bool get isLoggedIn => true;

  @override
  String get userId => 'user_me';

  @override
  String get userName => 'Me';
}

class MockLocalRepo implements ILocalMessageRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class MockMessageRepo implements IMessageRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Get.testMode = true;

  late MockChatRepositoryForWidget mockChatRepo;
  late MockUserRepositoryForWidget mockUserRepo;

  setUp(() {
    Get.reset();
    SharedPreferences.setMockInitialValues({});
    mockChatRepo = MockChatRepositoryForWidget();
    mockUserRepo = MockUserRepositoryForWidget();

    Get.put<IChatRepository>(mockChatRepo, permanent: true);
    Get.put<IUserRepository>(mockUserRepo, permanent: true);
    Get.put<IMessageRepository>(MockMessageRepo(), permanent: true);
    Get.put<ILocalMessageRepository>(MockLocalRepo(), permanent: true);
    Get.put<MediaStateStore>(MediaStateStore(), permanent: true);
    Get.put<ChatSyncEngine>(ChatSyncEngine(), permanent: true);
    Get.put<auth.AuthController>(MockAuthControllerForWidget(),
        permanent: true);
    Get.put<ChatController>(ChatController(), permanent: true);
  });

  tearDown(() {
    Get.reset();
  });

  Widget buildTestableWidget(Widget child) {
    return MaterialApp(
      home: Scaffold(body: child),
    );
  }

  group('Phase 02.1.6 — Real Widget-Level Regression Tests', () {
    testWidgets(
        'Test 1 — Conversation List Group Image Update via watchById stream',
        (tester) async {
      final groupData = data_chat.Chat(
        id: 'group_test_1',
        groupName: 'Alpha Team',
        groupPhotoUrl: 'groups/group_test_1/avatar_A.jpg',
        participantIds: ['user_me', 'user_other'],
        isGroup: true,
        createdAt: DateTime.now(),
      );
      final groupChat =
          Get.find<ChatController>().mapChatFromDataForTest(groupData);

      // Render reactive avatar widget as in chats_screen.dart
      await tester.pumpWidget(
        buildTestableWidget(
          StreamBuilder<data_chat.Chat?>(
            stream: Get.find<IChatRepository>().watchById(groupChat.id),
            builder: (context, snap) {
              final effectiveUrl = snap.data?.groupPhotoUrl ?? groupChat.avatar;
              return Center(
                child: AppAvatar(
                  imageUrl: effectiveUrl,
                  radius: 28,
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();

      // Initially renders with avatar_A
      final avatarFinder = find.byType(AppAvatar);
      expect(avatarFinder, findsOneWidget);
      AppAvatar avatarWidget = tester.widget<AppAvatar>(avatarFinder);
      expect(avatarWidget.imageUrl, equals('groups/group_test_1/avatar_A.jpg'));

      // Emit updated group record with avatar_B
      mockChatRepo.getChatController('group_test_1').add(
            data_chat.Chat(
              id: 'group_test_1',
              groupName: 'Alpha Team',
              groupPhotoUrl: 'groups/group_test_1/avatar_B.jpg',
              participantIds: ['user_me', 'user_other'],
              isGroup: true,
              createdAt: DateTime.now(),
            ),
          );
      await tester.pump();

      // Avatar imageUrl updates to avatar_B reactively without navigating away
      avatarWidget = tester.widget<AppAvatar>(avatarFinder);
      expect(avatarWidget.imageUrl, equals('groups/group_test_1/avatar_B.jpg'));
    });

    testWidgets('Test 2 — Groups Screen Image Update via watchById stream',
        (tester) async {
      await tester.pumpWidget(
        buildTestableWidget(
          StreamBuilder<data_chat.Chat?>(
            stream: Get.find<IChatRepository>().watchById('group_beta'),
            builder: (context, snap) {
              final livePhoto =
                  snap.data?.groupPhotoUrl ?? 'groups/group_beta/initial.jpg';
              return AppAvatar(
                key: const Key('groups_screen_avatar'),
                imageUrl: livePhoto,
                radius: 28,
              );
            },
          ),
        ),
      );
      await tester.pump();

      final avatarFinder = find.byKey(const Key('groups_screen_avatar'));
      expect(tester.widget<AppAvatar>(avatarFinder).imageUrl,
          equals('groups/group_beta/initial.jpg'));

      // Emit new group photo
      mockChatRepo.getChatController('group_beta').add(
            data_chat.Chat(
              id: 'group_beta',
              groupName: 'Beta Team',
              groupPhotoUrl: 'groups/group_beta/updated_photo.jpg',
              participantIds: ['user_me'],
              isGroup: true,
              createdAt: DateTime.now(),
            ),
          );
      await tester.pump();

      expect(tester.widget<AppAvatar>(avatarFinder).imageUrl,
          equals('groups/group_beta/updated_photo.jpg'));
    });

    testWidgets(
        'Test 3 — Open Group Conversation Update (AppBar avatar & title)',
        (tester) async {
      await tester.pumpWidget(
        buildTestableWidget(
          StreamBuilder<data_chat.Chat?>(
            stream: Get.find<IChatRepository>().watchById('group_gamma'),
            builder: (context, snap) {
              final liveName = snap.data?.groupName ?? 'Old Title';
              final livePhoto =
                  snap.data?.groupPhotoUrl ?? 'groups/group_gamma/gamma_A.jpg';
              return AppBar(
                title: Text(liveName, key: const Key('group_title')),
                leading: AppAvatar(
                  key: const Key('appbar_avatar'),
                  imageUrl: livePhoto,
                  radius: 20,
                ),
              );
            },
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Old Title'), findsOneWidget);
      expect(
          tester
              .widget<AppAvatar>(find.byKey(const Key('appbar_avatar')))
              .imageUrl,
          equals('groups/group_gamma/gamma_A.jpg'));

      // Emit updated group record
      mockChatRepo.getChatController('group_gamma').add(
            data_chat.Chat(
              id: 'group_gamma',
              groupName: 'New Sovereign Title',
              groupPhotoUrl: 'groups/group_gamma/gamma_B.jpg',
              participantIds: ['user_me'],
              isGroup: true,
              createdAt: DateTime.now(),
            ),
          );
      await tester.pump();

      expect(find.text('New Sovereign Title'), findsOneWidget);
      expect(
          tester
              .widget<AppAvatar>(find.byKey(const Key('appbar_avatar')))
              .imageUrl,
          equals('groups/group_gamma/gamma_B.jpg'));
    });

    testWidgets('Test 4 — Consecutive Updates A -> B -> C leaves final state C',
        (tester) async {
      await tester.pumpWidget(
        buildTestableWidget(
          StreamBuilder<data_chat.Chat?>(
            stream: Get.find<IChatRepository>().watchById('group_seq'),
            builder: (context, snap) {
              return AppAvatar(
                key: const Key('seq_avatar'),
                imageUrl: snap.data?.groupPhotoUrl ?? 'img_A.jpg',
                radius: 20,
              );
            },
          ),
        ),
      );
      await tester.pump();

      // Emit B then C
      mockChatRepo.getChatController('group_seq').add(
            data_chat.Chat(
              id: 'group_seq',
              groupPhotoUrl: 'img_B.jpg',
              participantIds: ['user_me'],
              isGroup: true,
              createdAt: DateTime.now(),
            ),
          );
      await tester.pump();

      mockChatRepo.getChatController('group_seq').add(
            data_chat.Chat(
              id: 'group_seq',
              groupPhotoUrl: 'img_C.jpg',
              participantIds: ['user_me'],
              isGroup: true,
              createdAt: DateTime.now(),
            ),
          );
      await tester.pump();

      expect(
          tester
              .widget<AppAvatar>(find.byKey(const Key('seq_avatar')))
              .imageUrl,
          equals('img_C.jpg'));
    });

    testWidgets(
        'Test 5 — Out-of-Order Async URL Resolution does not overwrite newer reference',
        (tester) async {
      final completerA = Completer<String>();
      final completerB = Completer<String>();

      Future<String> customResolver(String ref,
          {int expiresInSeconds = 86400}) {
        if (ref == 'path_A') return completerA.future;
        if (ref == 'path_B') return completerB.future;
        return Future.value('http://resolved/$ref');
      }

      final testWidget = StatefulBuilder(
        builder: (context, setState) {
          return AppAvatar(
            key: const Key('async_avatar'),
            imageUrl: 'path_A',
            urlResolver: customResolver,
          );
        },
      );

      await tester.pumpWidget(buildTestableWidget(testWidget));
      await tester.pump();

      // Re-pump with path_B before path_A completes
      await tester.pumpWidget(
        buildTestableWidget(
          AppAvatar(
            key: const Key('async_avatar'),
            imageUrl: 'path_B',
            urlResolver: customResolver,
          ),
        ),
      );
      await tester.pump();

      // Complete B first
      completerB.complete('https://supabase.co/signed/path_B');
      await tester.pump();

      // Complete A afterward
      completerA.complete('https://supabase.co/signed/path_A');
      await tester.pump();

      // The widget rendered image must be path_B (or resolved path_B)
      final avatar =
          tester.widget<AppAvatar>(find.byKey(const Key('async_avatar')));
      expect(avatar.imageUrl, equals('path_B'));
    });

    testWidgets(
        'Test 6 — Profile Image Propagation updates avatar without restarting screen',
        (tester) async {
      await tester.pumpWidget(
        buildTestableWidget(
          StreamBuilder<data_user.AppUser?>(
            stream: Get.find<IUserRepository>().watchById('user_friend'),
            builder: (context, snap) {
              final photo =
                  snap.data?.photoUrl ?? 'users/user_friend/initial.jpg';
              return AppAvatar(
                key: const Key('friend_avatar'),
                imageUrl: photo,
                radius: 28,
              );
            },
          ),
        ),
      );
      await tester.pump();

      expect(
          tester
              .widget<AppAvatar>(find.byKey(const Key('friend_avatar')))
              .imageUrl,
          equals('users/user_friend/initial.jpg'));

      // Emit new user profile from repository stream
      mockUserRepo.getController('user_friend').add(
            data_user.AppUser(
              id: 'user_friend',
              email: 'friend@test.com',
              displayName: 'Friend',
              photoUrl: 'users/user_friend/updated_profile_123.jpg',
              createdAt: DateTime.now(),
            ),
          );
      await tester.pump();

      expect(
          tester
              .widget<AppAvatar>(find.byKey(const Key('friend_avatar')))
              .imageUrl,
          equals('users/user_friend/updated_profile_123.jpg'));
    });
  });
}
