import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:talkmate_ai/controllers/auth_controller.dart';
import 'package:talkmate_ai/controllers/language_controller.dart';
import 'package:talkmate_ai/controllers/theme_controller.dart';
import 'package:talkmate_ai/data/models/user_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_user_repository.dart';
import 'package:talkmate_ai/localization/app_localizations.dart';
import 'package:talkmate_ai/screens/profile_screen.dart';

class MockUserRepository implements IUserRepository {
  final Map<String, AppUser> _users = {};

  void setUser(AppUser user) => _users[user.id] = user;

  @override
  Future<AppUser?> getById(String id) async => _users[id];

  @override
  Stream<AppUser?> watchById(String id) => Stream.value(_users[id]);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MockUserRepository mockUserRepo;
  late AuthController authController;

  setUp(() {
    Get.reset();
    mockUserRepo = MockUserRepository();
    Get.put<IUserRepository>(mockUserRepo);
    Get.put<LanguageController>(LanguageController());
    Get.put<ThemeController>(ThemeController());

    authController = AuthController();
    Get.put<AuthController>(authController);
  });

  tearDown(() {
    Get.reset();
  });

  Widget buildTestWidget({String? userId}) {
    return GetMaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      locale: const Locale('en'),
      home: ProfileScreen(userId: userId),
    );
  }

  testWidgets('ProfileScreen renders own profile without GetX Obx improper use error',
      (WidgetTester tester) async {
    authController.setMockUser('me_123', 'Ahmed Karam', 'ahmed@example.com');

    mockUserRepo.setUser(AppUser(
      id: 'me_123',
      email: 'ahmed@example.com',
      displayName: 'Ahmed Karam',
      createdAt: DateTime.now(),
      status: UserStatus.online,
    ));

    await tester.pumpWidget(buildTestWidget());
    await tester.pumpAndSettle();

    expect(find.text('Ahmed Karam'), findsOneWidget);
    expect(find.text('Logout'), findsOneWidget);
  });

  testWidgets('ProfileScreen renders remote user profile without Obx exception',
      (WidgetTester tester) async {
    authController.setMockUser('me_123', 'Ahmed Karam', 'ahmed@example.com');

    mockUserRepo.setUser(AppUser(
      id: 'remote_456',
      email: 'remote@example.com',
      displayName: 'Remote Friend',
      createdAt: DateTime.now(),
      status: UserStatus.online,
    ));

    await tester.pumpWidget(buildTestWidget(userId: 'remote_456'));
    await tester.pumpAndSettle();

    expect(find.text('Remote Friend'), findsOneWidget);
  });
}
