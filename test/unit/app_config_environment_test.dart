import 'package:flutter_test/flutter_test.dart';
import 'package:talkmate_ai/config/app_config.dart';
import 'package:talkmate_ai/core/constants/api_constants.dart';

void main() {
  group('OP-04.21.2.2.1 Staging Environment Isolation Tests', () {
    test('1. Correct Staging URL and key passes validation', () {
      final ref = AppConfig.validateSupabaseEnvironment(
        env: 'staging',
        url: 'https://mktevkqgbgvvznzkjxqg.supabase.co',
        anonKey: 'test-staging-publishable-key',
      );
      expect(ref, equals('mktevkqgbgvvznzkjxqg'));
    });

    test('2. Missing Staging URL is rejected fail-closed', () {
      expect(
        () => AppConfig.validateSupabaseEnvironment(
          env: 'staging',
          url: '',
          anonKey: 'test-staging-publishable-key',
        ),
        throwsStateError,
      );
    });

    test('3. Missing Staging key is rejected fail-closed', () {
      expect(
        () => AppConfig.validateSupabaseEnvironment(
          env: 'staging',
          url: 'https://mktevkqgbgvvznzkjxqg.supabase.co',
          anonKey: '',
        ),
        throwsStateError,
      );
    });

    test('4. Incorrect project reference in Staging is rejected', () {
      expect(
        () => AppConfig.validateSupabaseEnvironment(
          env: 'staging',
          url: 'https://icdbbfsjbslzctshxytd.supabase.co',
          anonKey: 'test-key',
        ),
        throwsStateError,
      );
    });

    test('5. Malformed Supabase URL is rejected', () {
      expect(
        () => AppConfig.validateSupabaseEnvironment(
          env: 'staging',
          url: 'http://mktevkqgbgvvznzkjxqg.example.com',
          anonKey: 'test-key',
        ),
        throwsStateError,
      );
    });

    test('6 & 7. Non-Staging default configuration preserved', () {
      final ref = AppConfig.validateSupabaseEnvironment(
        env: 'default',
        url: 'https://icdbbfsjbslzctshxytd.supabase.co',
        anonKey: 'default-key',
      );
      expect(ref, equals('icdbbfsjbslzctshxytd'));
    });

    test('8. ApiConstants and AppConfig share identical validated config', () {
      expect(ApiConstants.supabaseUrl, equals(AppConfig.supabaseUrl));
      expect(ApiConstants.supabasePublishableKey,
          equals(AppConfig.supabasePublishableKey));
    });
  });
}
