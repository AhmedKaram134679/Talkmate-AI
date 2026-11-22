import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart'; // Provides XFile
import 'package:path/path.dart' as p;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:talkmate_ai/utils/forensic_logger.dart';
import 'package:uuid/uuid.dart';

/// StorageService: wraps Supabase Storage uploads and returns signed URLs for private bucket access
///
/// CRITICAL FIX: Uses runtime getter for Supabase client instead of early binding.
/// This prevents race conditions during app startup and ensures the client is
/// always fully initialized before being used.
class StorageService {
  StorageService._();
  static final StorageService instance = StorageService._();

  // CRITICAL FIX: Use getter instead of field initialization
  // This prevents early binding before Supabase is fully initialized
  SupabaseClient get _client => Supabase.instance.client;

  static const String _bucket = 'talkmate';

  /// Generates a guaranteed unique Storage Object Path for user profile images.
  /// Format: users/{userId}/profile_{timestamp}_{uniqueId}.jpg
  static String generateProfileImagePath(String userId,
      {String extension = 'jpg'}) {
    final cleanExt = extension.replaceFirst('.', '');
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final uniqueSuffix = const Uuid().v4().replaceAll('-', '').substring(0, 8);
    return 'users/$userId/profile_${timestamp}_$uniqueSuffix.$cleanExt';
  }

  /// Generates a guaranteed unique Storage Object Path for group avatars.
  /// Format: groups/{chatId}/avatar_{timestamp}_{uniqueId}.jpg
  static String generateGroupAvatarPath(String chatId,
      {String extension = 'jpg'}) {
    final cleanExt = extension.replaceFirst('.', '');
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final uniqueSuffix = const Uuid().v4().replaceAll('-', '').substring(0, 8);
    return 'groups/$chatId/avatar_${timestamp}_$uniqueSuffix.$cleanExt';
  }

  /// Helper to create a signed URL with retry, avoiding broken publicUrl fallback on private bucket
  Future<String> _createSignedUrlWithRetry(
    SupabaseClient client,
    String path,
    int expiresInSeconds,
  ) async {
    try {
      return await client.storage
          .from(_bucket)
          .createSignedUrl(path, expiresInSeconds);
    } catch (firstError) {
      debugPrint(
        '⚠️ [StorageService] createSignedUrl initial attempt failed: $firstError. Retrying once...',
      );
      try {
        await Future.delayed(const Duration(milliseconds: 500));
        return await client.storage
            .from(_bucket)
            .createSignedUrl(path, expiresInSeconds);
      } catch (retryError) {
        debugPrint(
            '❌ [StorageService] createSignedUrl retry failed: $retryError');
        throw StorageException(
          'Failed to generate signed URL for path: $path after retry ($retryError)',
        );
      }
    }
  }

  /// Upload a file from an [XFile] to a storage [path] and return the signed URL.
  /// Uses byte-level streaming/binary upload across platforms, avoiding hard requirements
  /// on `dart:io File(file.path)` which fails on virtual paths, in-memory XFiles, or cross-platform wrappers.
  Future<(String url, int size)> uploadFile({
    required XFile file,
    required String path,
    void Function(double progress)? onProgress,
    Map<String, dynamic>? logContext,
  }) async {
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) {
      throw ArgumentError('Cannot upload empty file to storage at path: $path');
    }
    final ctx = Map<String, dynamic>.from(logContext ?? {});
    ctx['fileName'] = ctx['fileName'] ?? file.name;
    ctx['fileSize'] = bytes.length;
    return uploadBytes(
      bytes: bytes,
      path: path,
      onProgress: onProgress,
      logContext: ctx,
    );
  }

  /// Upload raw bytes and return URL
  ///
  /// Includes comprehensive error handling and diagnostics to prevent silent failures.
  Future<(String url, int size)> uploadBytes({
    required List<int> bytes,
    required String path,
    void Function(double progress)? onProgress,
    Map<String, dynamic>? logContext,
  }) async {
    final ctx = logContext ?? {};
    final msgId = (ctx['messageId'] ?? '').toString();
    final taskId = (ctx['taskId'] ?? '').toString();
    final originalFileName =
        (ctx['originalFileName'] ?? ctx['fileName'] ?? path.split('/').last)
            .toString();
    final fileExtension =
        p.extension(path).toLowerCase().replaceAll(RegExp(r'[^a-z0-9.]'), '');

    // Log STORAGE_UPLOAD_STARTED
    ForensicLogger.log(
      tag: 'STORAGE_UPLOAD_STARTED',
      messageId: msgId,
      localId: msgId,
      taskId: taskId,
      originalFileName: originalFileName,
      generatedStorageKey: path,
      fileExtension: fileExtension,
      status: 'uploading',
    );

    try {
      // Verify Supabase client is initialized
      final client = _client;

      debugPrint(
          '🚀 [StorageService] UPLOAD_STORAGE_START: path=$path, size=${bytes.length} bytes, taskId=${ctx['taskId']}, messageId=${ctx['messageId']}, fileName=${ctx['fileName']}, fileSize=${bytes.length}, localPath=${ctx['localPath']}, currentStatus=${ctx['currentStatus']}, retryCount=${ctx['retryCount']}');

      // Upload binary data to Supabase with a timeout
      await client.storage
          .from(_bucket)
          .uploadBinary(
            path,
            Uint8List.fromList(bytes),
            fileOptions: FileOptions(
              contentType: _inferContentType(path),
              upsert: true,
            ),
          )
          .timeout(const Duration(minutes: 5));

      // Get short-lived signed URL (default 24h) for secure private bucket access
      final url = await _createSignedUrlWithRetry(client, path, 60 * 60 * 24);
      final size = bytes.length;

      debugPrint(
        '✅ [StorageService] UPLOAD_STORAGE_SUCCESS: path=$path, size=$size, taskId=${ctx['taskId']}, messageId=${ctx['messageId']}',
      );

      // Log STORAGE_UPLOAD_COMPLETED
      ForensicLogger.log(
        tag: 'STORAGE_UPLOAD_COMPLETED',
        messageId: msgId,
        localId: msgId,
        taskId: taskId,
        originalFileName: originalFileName,
        generatedStorageKey: path,
        fileExtension: fileExtension,
        status: 'completed',
        remoteUrl: url,
      );

      // Notify progress 100%
      onProgress?.call(1.0);
      debugPrint(
          '🚀 [StorageService] UPLOAD_STORAGE_PROGRESS: taskId=${ctx['taskId']}, progress=100%');

      return (url, size);
    } catch (e, st) {
      debugPrint(
          '❌ [StorageService] UPLOAD_STORAGE_FAILED: path=$path, error=$e, taskId=${ctx['taskId']}, messageId=${ctx['messageId']}');
      debugPrint('❌ [StorageService] Stacktrace: $st');

      // Log STORAGE_UPLOAD_FAILED
      ForensicLogger.log(
        tag: 'STORAGE_UPLOAD_FAILED',
        messageId: msgId,
        localId: msgId,
        taskId: taskId,
        originalFileName: originalFileName,
        generatedStorageKey: path,
        fileExtension: fileExtension,
        status: 'failed',
        extra: e.toString(),
      );

      rethrow;
    }
  }

  /// Upload a file directly without reading into memory (Better for large files)
  Future<(String url, int size)> uploadFileDirect({
    required File file,
    required String path,
    void Function(double progress)? onProgress,
    Map<String, dynamic>? logContext,
  }) async {
    final ctx = logContext ?? {};
    final msgId = (ctx['messageId'] ?? '').toString();
    final taskId = (ctx['taskId'] ?? '').toString();
    final originalFileName =
        (ctx['originalFileName'] ?? ctx['fileName'] ?? path.split('/').last)
            .toString();
    final fileExtension =
        p.extension(path).toLowerCase().replaceAll(RegExp(r'[^a-z0-9.]'), '');

    // Log STORAGE_UPLOAD_STARTED
    ForensicLogger.log(
      tag: 'STORAGE_UPLOAD_STARTED',
      messageId: msgId,
      localId: msgId,
      taskId: taskId,
      originalFileName: originalFileName,
      generatedStorageKey: path,
      fileExtension: fileExtension,
      status: 'uploading',
    );

    try {
      final client = _client;
      final size = await file.length();

      debugPrint(
          '🚀 [StorageService] UPLOAD_STORAGE_START: path=$path, size=$size bytes, taskId=${ctx['taskId']}, messageId=${ctx['messageId']}, fileName=${ctx['fileName']}, fileSize=$size, localPath=${ctx['localPath']}, currentStatus=${ctx['currentStatus']}, retryCount=${ctx['retryCount']}');

      // Upload file directly to Supabase with a timeout
      await client.storage
          .from(_bucket)
          .upload(
            path,
            file,
            fileOptions: FileOptions(
              contentType: _inferContentType(path),
              upsert: true,
            ),
          )
          .timeout(const Duration(
              minutes: 15)); // Increased timeout for large videos

      // Get short-lived signed URL (default 24h) for secure private bucket access
      final url = await _createSignedUrlWithRetry(client, path, 60 * 60 * 24);

      debugPrint(
        '✅ [StorageService] UPLOAD_STORAGE_SUCCESS: path=$path, size=$size, taskId=${ctx['taskId']}, messageId=${ctx['messageId']}',
      );

      // Log STORAGE_UPLOAD_COMPLETED
      ForensicLogger.log(
        tag: 'STORAGE_UPLOAD_COMPLETED',
        messageId: msgId,
        localId: msgId,
        taskId: taskId,
        originalFileName: originalFileName,
        generatedStorageKey: path,
        fileExtension: fileExtension,
        status: 'completed',
        remoteUrl: url,
      );

      // Notify progress 100%
      onProgress?.call(1.0);
      debugPrint(
          '🚀 [StorageService] UPLOAD_STORAGE_PROGRESS: taskId=${ctx['taskId']}, progress=100%');

      return (url, size);
    } catch (e, st) {
      debugPrint(
          '❌ [StorageService] UPLOAD_STORAGE_FAILED: path=$path, error=$e, taskId=${ctx['taskId']}, messageId=${ctx['messageId']}');
      debugPrint('❌ [StorageService] Stacktrace: $st');

      // Log STORAGE_UPLOAD_FAILED
      ForensicLogger.log(
        tag: 'STORAGE_UPLOAD_FAILED',
        messageId: msgId,
        localId: msgId,
        taskId: taskId,
        originalFileName: originalFileName,
        generatedStorageKey: path,
        fileExtension: fileExtension,
        status: 'failed',
        extra: e.toString(),
      );

      rethrow;
    }
  }

  /// Generate a short-lived signed URL for a file in the private talkmate bucket
  Future<String> getSignedUrl(String path,
      {int expiresInSeconds = 86400}) async {
    return _createSignedUrlWithRetry(_client, path, expiresInSeconds);
  }

  /// Resolves an image reference (which can be a permanent Storage Object Path,
  /// a legacy signed URL, an asset path, or an external HTTP URL) to a valid,
  /// fetchable URL. If [reference] is an object path or expired signed URL for
  /// the private bucket, a fresh signed URL is resolved.
  Future<String> resolveImageUrl(String reference,
      {int expiresInSeconds = 86400}) async {
    final trimmed = reference.trim();
    if (trimmed.isEmpty) return '';

    // If it's a local asset or external non-Supabase URL, return as-is
    if (trimmed.startsWith('assets/')) return trimmed;

    // Check if it's a durable Storage Object Path (e.g. 'users/uid/profile.jpg', 'groups/cid/avatar.jpg')
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      final cleanPath =
          trimmed.startsWith('/') ? trimmed.substring(1) : trimmed;
      try {
        return await getSignedUrl(cleanPath,
            expiresInSeconds: expiresInSeconds);
      } catch (e) {
        debugPrint(
            '⚠️ [StorageService] Failed to resolve signed URL for path $cleanPath: $e');
        return '';
      }
    }

    // It is an HTTP(S) URL. Check if it's a Supabase storage URL that might be expired or signed
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.path.contains('/storage/v1/object/')) {
      // Extract the object path from legacy signed or public URL:
      // Pattern: /storage/v1/object/sign/<bucket>/<object_path> or /storage/v1/object/public/<bucket>/<object_path>
      final segments = uri.pathSegments;
      final objectIdx = segments.indexOf('object');
      if (objectIdx != -1 && segments.length > objectIdx + 2) {
        // segments[objectIdx + 1] is 'sign' or 'public' or 'authenticated'
        // segments[objectIdx + 2] is bucket name (e.g. 'talkmate')
        // segments.sublist(objectIdx + 3) is the storage object path
        final bucket = segments[objectIdx + 2];
        if (bucket == _bucket && segments.length > objectIdx + 3) {
          final extractedPath = segments
              .sublist(objectIdx + 3)
              .map((s) {
                if (!s.contains('%')) return s;
                try {
                  return Uri.decodeComponent(s);
                } catch (_) {
                  return s;
                }
              })
              .where((s) => s.isNotEmpty)
              .join('/');
          if (extractedPath.isNotEmpty) {
            try {
              return await getSignedUrl(extractedPath,
                  expiresInSeconds: expiresInSeconds);
            } catch (e) {
              debugPrint(
                  '⚠️ [StorageService] Fallback to legacy URL for $extractedPath failed: $e');
            }
          }
        }
      }
    }

    return trimmed;
  }

  /// Extracts the canonical storage object path from a reference or URL, if applicable.
  /// If it is already a path, returns it normalized. If it's a URL in our bucket, extracts the path.
  static String extractStoragePath(String reference) {
    final trimmed = reference.trim();
    if (trimmed.isEmpty) return '';
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      final clean = trimmed.startsWith('/') ? trimmed.substring(1) : trimmed;
      return clean.trim();
    }
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.path.contains('/storage/v1/object/')) {
      final segments = uri.pathSegments;
      final objectIdx = segments.indexOf('object');
      if (objectIdx != -1 && segments.length > objectIdx + 3) {
        final bucket = segments[objectIdx + 2];
        if (bucket == _bucket) {
          final remaining = segments
              .sublist(objectIdx + 3)
              .map((s) {
                if (!s.contains('%')) return s;
                try {
                  return Uri.decodeComponent(s);
                } catch (_) {
                  return s;
                }
              })
              .where((s) => s.isNotEmpty)
              .join('/');
          if (remaining.isNotEmpty) {
            return remaining;
          }
        }
      }
    }
    return trimmed;
  }

  String _inferContentType(String path) {
    final p = path.toLowerCase();
    if (p.endsWith('.jpg') || p.endsWith('.jpeg')) return 'image/jpeg';
    if (p.endsWith('.png')) return 'image/png';
    if (p.endsWith('.gif')) return 'image/gif';
    if (p.endsWith('.webp')) return 'image/webp';
    if (p.endsWith('.mp4')) return 'video/mp4';
    if (p.endsWith('.mov')) return 'video/quicktime';
    if (p.endsWith('.mp3')) return 'audio/mpeg';
    if (p.endsWith('.m4a')) return 'audio/mp4';
    if (p.endsWith('.aac')) return 'audio/aac';
    if (p.endsWith('.wav')) return 'audio/wav';
    if (p.endsWith('.pdf')) return 'application/pdf';
    if (p.endsWith('.txt')) return 'text/plain';
    return 'application/octet-stream';
  }
}
