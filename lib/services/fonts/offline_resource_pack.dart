import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Optional Android resource-only companion. Its assets are accessed through
/// the existing plugin channel; other platforms keep their original behavior.
class OfflineResourcePack {
  OfflineResourcePack._();
  static final instance = OfflineResourcePack._();
  static const _channel =
      MethodChannel('com.github.lingyan000.fluxdo/external_plugins');

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static final _name = RegExp(r'^[a-z0-9_+-]+(?::t[1-6])?$');
  static const _sets = {
    'noto', 'twemoji', 'fluentui', 'openmoji', 'unicode',
    'noto_3d', 'noto_animated',
  };

  /// StevesSR 生成器角色素材目录；宿主按同样清单校验路径。
  static const avatarSets = {
    'stevessr', 'touhou', 'llm', 'blue_archive', 'witch_judgment',
  };
  static final _avatarName = RegExp(r'^[A-Za-z0-9_+\-\u4e00-\u9fff]+$');

  /// 资源包内素材路径；不合法返回 null，调用方回退应用内置资产。
  static String? avatarPath(String set, String assetName) {
    if (!avatarSets.contains(set) || !_avatarName.hasMatch(assetName)) {
      return null;
    }
    return 'avatars/$set/$assetName.webp';
  }

  /// 生成器差分清单路径；目录不存在返回 null。
  static String? avatarManifestPath(String directory) =>
      avatarSets.contains(directory)
          ? 'avatars/$directory/manifest.json'
          : null;

  /// 资源包是否提供生成器素材：探测包内清单。
  Future<bool> hasAvatars() async =>
      await _readPackAssetBytes('avatars/manifest.json') != null;

  Future<Uint8List?> _readPackAssetBytes(String path) async {
    try {
      final result = await _channel
          .invokeMapMethod<String, dynamic>('readPackAvatar', {'path': path});
      if (result?['installed'] != true) return null;
      final bytes = result?['bytes'];
      return bytes is Uint8List && bytes.isNotEmpty ? bytes : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  static String? emojiPath(String name, String set) {
    if (!_sets.contains(set) || !_name.hasMatch(name)) return null;
    final ext = set == 'noto_animated' ? 'webp' : 'png';
    return 'emoji/$set/${name.replaceFirst(':t', '/')}.$ext';
  }

  // Coalesce duplicate glyph reads and cap retained encoded assets. Expiry
  // allows freshly installed/upgraded packs to become visible without a restart.
  final _images = <String, (DateTime, Future<PackEmojiAsset>)>{};

  Future<PackEmojiAsset> emoji(String path) {
    if (!supported) return Future.value(const PackEmojiAsset(false));
    final previous = _images.remove(path);
    if (previous != null &&
        DateTime.now().difference(previous.$1) < const Duration(seconds: 30)) {
      _images[path] = previous;
      return previous.$2;
    }
    final future = _readEmoji(path);
    _images[path] = (DateTime.now(), future);
    if (_images.length > 64) _images.remove(_images.keys.first);
    return future;
  }

  Future<PackEmojiAsset> _readEmoji(String path) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'readPackEmoji', {'path': path},
      );
      final bytes = result?['bytes'];
      return PackEmojiAsset(result?['installed'] == true,
          bytes is Uint8List && bytes.isNotEmpty ? bytes : null);
    } on PlatformException {
      return const PackEmojiAsset(false);
    } on MissingPluginException {
      return const PackEmojiAsset(false);
    }
  }

  /// 生成器素材读取与缓存：并发去重、限量保留，失败路径 30 秒后可重试，
  /// 升级资源包后无需重启即可见。
  final _avatars = <String, Future<Uint8List?>>{};

  Future<Uint8List?> readAvatar(String path) {
    final pending = _avatars[path];
    if (pending != null) return pending;
    final future = _readPackAssetBytes(path);
    _avatars[path] = future;
    if (_avatars.length > 96) _avatars.remove(_avatars.keys.first);
    unawaited(future.catchError((_) => null).whenComplete(() {
      Timer(const Duration(seconds: 30), () => _avatars.remove(path));
    }));
    return future;
  }

  Future<File?> copyFont(String path) async {
    if (!supported) return null;
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'copyPackFont', {'path': path},
      );
      final local = result?['path'];
      return local is String ? File(local) : null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}

class PackEmojiAsset {
  const PackEmojiAsset(this.installed, [this.bytes]);
  final bool installed;
  final Uint8List? bytes;
}
