import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/data/models/friend_request_model.dart';
import 'package:talkmate_ai/data/repositories/contracts/i_friend_request_repository.dart';

typedef FriendRequestRpcCaller = Future<dynamic> Function(
  String functionName, {
  Map<String, dynamic>? params,
});

class SupabaseFriendRequestRepository implements IFriendRequestRepository {
  SupabaseFriendRequestRepository({
    SupabaseClient? client,
    FriendRequestRpcCaller? rpcCaller,
  })  : _clientOverride = client,
        _rpcCaller = rpcCaller;

  final SupabaseClient? _clientOverride;
  final FriendRequestRpcCaller? _rpcCaller;

  SupabaseClient get _client => _clientOverride ?? Supabase.instance.client;

  Future<dynamic> _callRpc(
    String functionName, {
    required Map<String, dynamic> params,
  }) {
    final rpc = _rpcCaller;
    if (rpc != null) {
      return rpc(functionName, params: params);
    }
    return _client.rpc(functionName, params: params);
  }

  @override
  Future<void> sendRequest(
      {required String fromUserId, required String toUserId}) async {
    await _client.from('friend_requests').insert({
      'sender_id': fromUserId,
      'receiver_id': toUserId,
      'status': FriendRequestStatus.pending.name,
    });
  }

  @override
  Stream<List<FriendRequestModel>> watchIncoming(String userId) {
    return _client
        .from('friend_requests')
        .stream(primaryKey: ['id'])
        .eq('receiver_id', userId)
        .map((list) {
          if (list.isNotEmpty) {
            debugPrint('Incoming friend requests raw: $list');
          }
          return list
              .map((item) =>
                  FriendRequestModel.fromJson(item, item['id'].toString()))
              .toList();
        });
  }

  @override
  Stream<List<FriendRequestModel>> watchOutgoing(String userId) {
    return _client
        .from('friend_requests')
        .stream(primaryKey: ['id'])
        .eq('sender_id', userId)
        .map((list) => list
            .map((item) =>
                FriendRequestModel.fromJson(item, item['id'].toString()))
            .toList());
  }

  @override
  Future<void> accept(String requestId) async {
    final result = await _callRpc(
      'respond_friend_request',
      params: <String, dynamic>{
        'p_request_id': requestId,
        'p_action': 'accepted',
      },
    );
    if (result is! String || result != 'accepted') {
      throw StateError(
        'Unexpected respond_friend_request response for accept: $result',
      );
    }
  }

  @override
  Future<void> decline(String requestId) async {
    final result = await _callRpc(
      'respond_friend_request',
      params: <String, dynamic>{
        'p_request_id': requestId,
        'p_action': 'rejected',
      },
    );
    if (result is! String || result != 'rejected') {
      throw StateError(
        'Unexpected respond_friend_request response for decline: $result',
      );
    }
  }

  @override
  Future<void> cancel(String requestId) async {
    final result = await _callRpc(
      'cancel_friend_request',
      params: <String, dynamic>{
        'p_request_id': requestId,
      },
    );
    if (result is! String || result != 'canceled') {
      throw StateError(
        'Unexpected cancel_friend_request response for cancel: $result',
      );
    }
  }
}
