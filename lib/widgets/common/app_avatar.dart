import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:talkmate_ai/data/services/storage_service.dart';

/// Function signature for image URL resolution, allowing dependency injection for testing.
typedef ImageUrlResolver = Future<String> Function(String reference,
    {int expiresInSeconds});

/// AppAvatar: Universal, reliable, cross-platform avatar widget with deterministic
/// cache versioning, asynchronous path resolution for durable Storage Object Paths,
/// graceful error states, initials fallback, and Hero animation support.
class AppAvatar extends StatefulWidget {
  final String? imageUrl;
  final String? initials;
  final double radius;
  final String? heroTag;
  final VoidCallback? onTap;
  final Color? backgroundColor;
  final Color? foregroundColor;
  final IconData defaultIcon;

  /// Optional explicit version or timestamp to distinguish replaced image content
  /// even if the storage path remains identical (e.g. updatedAt timestamp or hash).
  final String? imageVersion;

  /// Optional image URL resolver override (for unit and widget tests)
  final ImageUrlResolver? urlResolver;

  const AppAvatar({
    super.key,
    this.imageUrl,
    this.initials,
    this.radius = 24,
    this.heroTag,
    this.onTap,
    this.backgroundColor,
    this.foregroundColor,
    this.defaultIcon = Icons.person,
    this.imageVersion,
    this.urlResolver,
  });

  /// Deterministically derives a stable cache key combining the canonical object path
  /// and any content version identifier, while ignoring transient signed URL tokens or query params.
  static String deriveCacheKey(String reference, {String? version}) {
    final cleanRef = reference.trim();
    if (cleanRef.isEmpty) return '';

    String canonicalPath;
    if (!cleanRef.startsWith('http://') && !cleanRef.startsWith('https://')) {
      canonicalPath =
          cleanRef.startsWith('/') ? cleanRef.substring(1) : cleanRef;
    } else {
      final uri = Uri.tryParse(cleanRef);
      if (uri != null && uri.path.isNotEmpty) {
        canonicalPath = '${uri.host}${uri.path}';
      } else {
        canonicalPath = cleanRef;
      }
    }

    // Determine effective version: explicit version takes precedence.
    // If explicit version is not provided, check if the path itself embeds a timestamped version
    // (e.g. profile_1700000000.jpg, avatar_1700000000.jpg).
    final effectiveVersion = (version != null && version.trim().isNotEmpty)
        ? version.trim()
        : _extractVersionFromPath(canonicalPath);

    if (effectiveVersion != null && effectiveVersion.isNotEmpty) {
      return '$canonicalPath?v=$effectiveVersion';
    }
    return canonicalPath;
  }

  static String? _extractVersionFromPath(String path) {
    // Matches _1700000000.jpg, _1700000000_abc123.jpg, or any timestamp-prefixed suffix
    final match =
        RegExp(r'[_](\d{10,13})(?:_[a-zA-Z0-9]+)?\.').firstMatch(path);
    return match?.group(1);
  }

  @override
  State<AppAvatar> createState() => _AppAvatarState();
}

class _AppAvatarState extends State<AppAvatar> {
  String? _resolvedUrl;
  String? _lastResolvedRef;
  bool _isResolving = false;
  int _retryCount = 0;
  int _resolutionSeq = 0;
  static const int _maxRetries = 1;

  @override
  void initState() {
    super.initState();
    _resolveUrlIfNeeded();
  }

  @override
  void didUpdateWidget(covariant AppAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageUrl != widget.imageUrl ||
        oldWidget.imageVersion != widget.imageVersion) {
      _retryCount = 0;
      // Invalidate resolved URL and last reference whenever image reference OR version changes
      _resolvedUrl = null;
      _lastResolvedRef = null;
      _resolveUrlIfNeeded();
    }
  }

  @override
  void dispose() {
    _resolutionSeq++;
    super.dispose();
  }

  void _resolveUrlIfNeeded() {
    final ref = widget.imageUrl?.trim() ?? '';
    if (ref.isEmpty) {
      setState(() {
        _resolvedUrl = null;
        _lastResolvedRef = null;
      });
      return;
    }

    // If it's a local asset or already a full HTTP URL with a valid token, use immediately
    if (ref.startsWith('assets/')) {
      setState(() {
        _resolvedUrl = ref;
        _lastResolvedRef = ref;
      });
      return;
    }

    if (ref.startsWith('http://') || ref.startsWith('https://')) {
      setState(() {
        _resolvedUrl = ref;
        _lastResolvedRef = ref;
      });
      return;
    }

    // It's a permanent Storage Object Path (e.g. 'users/uid/profile.jpg', 'groups/cid/avatar.jpg')
    if (_lastResolvedRef == ref && _resolvedUrl != null) return;

    _lastResolvedRef = ref;
    _isResolving = true;
    final currentSeq = ++_resolutionSeq;

    final resolver =
        widget.urlResolver ?? StorageService.instance.resolveImageUrl;
    resolver(ref).then((resolved) {
      if (mounted && currentSeq == _resolutionSeq && _lastResolvedRef == ref) {
        setState(() {
          _resolvedUrl = resolved;
          _isResolving = false;
        });
      }
    }).catchError((_) {
      if (mounted && currentSeq == _resolutionSeq) {
        setState(() {
          _isResolving = false;
        });
      }
    });
  }

  void _handleImageLoadError(String failedUrl) {
    if (_retryCount >= _maxRetries) return;
    _retryCount++;

    final originalRef = widget.imageUrl?.trim() ?? '';
    if (originalRef.isEmpty) return;

    // Only retry storage references (relative paths or Supabase storage URLs)
    final canonicalPath = StorageService.extractStoragePath(originalRef);
    final isStorageRef = !originalRef.startsWith('http://') &&
            !originalRef.startsWith('https://') ||
        canonicalPath != originalRef;

    if (!isStorageRef) {
      // Direct external URL or asset failure; do not attempt storage renewal
      return;
    }

    // Evict failed URL and cache key from CachedNetworkImage cache
    try {
      final cacheKey = AppAvatar.deriveCacheKey(
        widget.imageUrl ?? failedUrl,
        version: widget.imageVersion,
      );
      CachedNetworkImage.evictFromCache(failedUrl, cacheKey: cacheKey);
    } catch (_) {}

    // Capture the current target reference and sequence token to prevent stale callback overwrite
    final targetRef = originalRef;
    final currentSeq = ++_resolutionSeq;

    // Re-resolve URL fresh from storage service or injected resolver
    final resolver =
        widget.urlResolver ?? StorageService.instance.resolveImageUrl;
    resolver(canonicalPath).then((freshUrl) {
      if (mounted &&
          currentSeq == _resolutionSeq &&
          _lastResolvedRef == targetRef &&
          freshUrl.isNotEmpty &&
          freshUrl != failedUrl) {
        setState(() {
          _resolvedUrl = freshUrl;
        });
      }
    }).catchError((_) {});
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bgColor = widget.backgroundColor ??
        theme.colorScheme.primaryContainer.withValues(alpha: 0.8);
    final fgColor =
        widget.foregroundColor ?? theme.colorScheme.onPrimaryContainer;

    Widget avatar = CircleAvatar(
      radius: widget.radius,
      backgroundColor: bgColor,
      child: _buildChild(context, fgColor),
    );

    if (widget.heroTag != null && widget.heroTag!.isNotEmpty) {
      avatar = Hero(
        tag: widget.heroTag!,
        child: avatar,
      );
    }

    if (widget.onTap != null) {
      avatar = GestureDetector(
        onTap: widget.onTap,
        child: avatar,
      );
    }

    return avatar;
  }

  Widget _buildChild(BuildContext context, Color fgColor) {
    if (_isResolving && _resolvedUrl == null) {
      return Center(
        child: SizedBox(
          width: widget.radius * 0.8,
          height: widget.radius * 0.8,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            valueColor: AlwaysStoppedAnimation<Color>(fgColor),
          ),
        ),
      );
    }

    final targetUrl = _resolvedUrl?.trim();
    if (targetUrl != null && targetUrl.isNotEmpty) {
      // Local asset
      if (targetUrl.startsWith('assets/')) {
        return ClipOval(
          child: Image.asset(
            targetUrl,
            width: widget.radius * 2,
            height: widget.radius * 2,
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => _buildFallback(fgColor),
          ),
        );
      }

      // Network / Signed URL
      if (targetUrl.startsWith('http://') || targetUrl.startsWith('https://')) {
        // Deterministic cache key derived from storage path + content version
        final cacheKey = AppAvatar.deriveCacheKey(
          widget.imageUrl ?? targetUrl,
          version: widget.imageVersion,
        );

        return ClipOval(
          child: CachedNetworkImage(
            imageUrl: targetUrl,
            cacheKey: cacheKey,
            width: widget.radius * 2,
            height: widget.radius * 2,
            fit: BoxFit.cover,
            placeholder: (context, url) => Center(
              child: SizedBox(
                width: widget.radius * 0.8,
                height: widget.radius * 0.8,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  valueColor: AlwaysStoppedAnimation<Color>(fgColor),
                ),
              ),
            ),
            errorWidget: (context, url, error) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                _handleImageLoadError(url);
              });
              return _buildFallback(fgColor);
            },
          ),
        );
      }
    }

    return _buildFallback(fgColor);
  }

  Widget _buildFallback(Color fgColor) {
    final cleanInitials = widget.initials?.trim();
    if (cleanInitials != null && cleanInitials.isNotEmpty) {
      final text = cleanInitials.characters.take(2).toString().toUpperCase();
      return Text(
        text,
        style: TextStyle(
          color: fgColor,
          fontSize: widget.radius * 0.75,
          fontWeight: FontWeight.bold,
        ),
      );
    }

    return Icon(
      widget.defaultIcon,
      size: widget.radius * 1.1,
      color: fgColor,
    );
  }
}
