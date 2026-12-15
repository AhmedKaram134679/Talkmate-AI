import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/data/repositories/supabase/supabase_friend_request_repository.dart';

void main() {
  group('SupabaseFriendRequestRepository respond_friend_request RPC', () {
    test('accept invokes respond_friend_request exactly once with accepted', () async {
      final calls = <Map<String, dynamic>>[];
      final repo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async {
          calls.add({'fn': fn, 'params': params});
          return 'accepted';
        },
      );

      await repo.accept('req-uuid-1234');

      expect(calls.length, 1);
      expect(calls.first['fn'], 'respond_friend_request');
      expect(calls.first['params'], {
        'p_request_id': 'req-uuid-1234',
        'p_action': 'accepted',
      });
    });

    test('decline invokes respond_friend_request exactly once with rejected', () async {
      final calls = <Map<String, dynamic>>[];
      final repo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async {
          calls.add({'fn': fn, 'params': params});
          return 'rejected';
        },
      );

      await repo.decline('req-uuid-5678');

      expect(calls.length, 1);
      expect(calls.first['fn'], 'respond_friend_request');
      expect(calls.first['params'], {
        'p_request_id': 'req-uuid-5678',
        'p_action': 'rejected',
      });
    });

    test('propagates PostgrestException 42501 for unauthorized caller', () async {
      final repo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async {
          throw const PostgrestException(
            message: 'Not authorized to respond to this friend request',
            code: '42501',
          );
        },
      );

      await expectLater(
        () => repo.accept('req-unauth'),
        throwsA(isA<PostgrestException>().having((e) => e.code, 'code', '42501')),
      );
    });

    test('propagates PostgrestException 22023 for terminal state', () async {
      final repo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async {
          throw const PostgrestException(
            message: 'Friend request is already finalized',
            code: '22023',
          );
        },
      );

      await expectLater(
        () => repo.decline('req-finalized'),
        throwsA(isA<PostgrestException>().having((e) => e.code, 'code', '22023')),
      );
    });

    test('propagates TimeoutException safely without blind retry', () async {
      var attempts = 0;
      final repo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async {
          attempts++;
          throw TimeoutException('Network timeout');
        },
      );

      await expectLater(() => repo.accept('req-timeout'), throwsA(isA<TimeoutException>()));
      expect(attempts, 1);
    });

    test('throws StateError on unexpected RPC response value or type', () async {
      final repo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async => 42,
      );

      await expectLater(() => repo.accept('req-bad-type'), throwsA(isA<StateError>()));
    });

    test('cancel invokes cancel_friend_request exactly once with p_request_id', () async {
      final calls = <Map<String, dynamic>>[];
      final repo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async {
          calls.add({'fn': fn, 'params': params});
          return 'canceled';
        },
      );

      await repo.cancel('req-cancel-1');

      expect(calls.length, 1);
      expect(calls.first['fn'], 'cancel_friend_request');
      expect(calls.first['params'], {'p_request_id': 'req-cancel-1'});
    });

    test('cancel propagates PostgrestException 42501 and 22023', () async {
      final unauthRepo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async {
          throw const PostgrestException(message: 'Not sender', code: '42501');
        },
      );
      await expectLater(
        () => unauthRepo.cancel('req-cancel-unauth'),
        throwsA(isA<PostgrestException>().having((e) => e.code, 'code', '42501')),
      );

      final termRepo = SupabaseFriendRequestRepository(
        rpcCaller: (fn, {params}) async {
          throw const PostgrestException(message: 'Already finalized', code: '22023');
        },
      );
      await expectLater(
        () => termRepo.cancel('req-cancel-term'),
        throwsA(isA<PostgrestException>().having((e) => e.code, 'code', '22023')),
      );
    });

    test('no production direct friend_requests UPDATE or friends INSERT/UPDATE remain', () {
      final frSrc = File('lib/data/repositories/supabase/supabase_friend_request_repository.dart')
          .readAsStringSync();
      final fSrc = File('lib/data/repositories/supabase/supabase_friendship_repository.dart')
          .readAsStringSync();
      final screenSrc = File('lib/screens/friend_requests_screen.dart').readAsStringSync();

      expect(frSrc.contains(".from('friend_requests').update("), isFalse);
      expect(fSrc.contains(".from('friends').insert("), isFalse);
      expect(fSrc.contains(".from('friends').update("), isFalse);
      expect(screenSrc.contains('_friendRepo.createFriendship('), isFalse);
    });
  });
}
