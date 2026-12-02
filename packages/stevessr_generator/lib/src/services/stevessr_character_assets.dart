import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/stevessr_render_params.dart';
import 'avatar_delta_codec.dart';

/// 使用同一素材来源读取角色主图、差分和清单。
final class StevessrCharacterAssets {
  StevessrCharacterAssets({Future<Uint8List> Function(String)? assetLoader})
      : _assetLoader = assetLoader ?? _loadBundledAsset;

  static const root = 'packages/stevessr_generator_artwork/images/avater/';
  static const _cacheCapacity = 8;

  /// 未指定素材来源时，独立画布和导出使用内置 artwork 包。
  static final bundled = StevessrCharacterAssets();

  final Future<Uint8List> Function(String) _assetLoader;
  final _cache = <(String, StevessrExpression), Future<Uint8List>>{};
  final _manifests = <String, Future<Map<String, dynamic>>>{};

  static bool usesDelta(
    StevessrCharacter character,
    StevessrExpression emotion,
  ) =>
      character.usesExpressionDeltas &&
      character.resolveExpression(emotion) != StevessrExpression.neutral;

  /// 从 artwork 包读取角色素材。
  static Future<Uint8List> load(
    StevessrCharacter character,
    StevessrExpression emotion,
  ) =>
      bundled.loadCharacter(character, emotion);

  /// 读原图或还原指定表情，重复请求共享同一个加载结果。
  Future<Uint8List> loadCharacter(
    StevessrCharacter character,
    StevessrExpression emotion,
  ) {
    final path = character.assetPath();
    final expression = usesDelta(character, emotion)
        ? character.resolveExpression(emotion)
        : StevessrExpression.neutral;
    final key = (path, expression);
    final cached = _cache[key];
    if (cached != null) return cached;
    if (_cache.length >= _cacheCapacity) _cache.remove(_cache.keys.first);

    late final Future<Uint8List> pending;
    pending = Future<Uint8List>.sync(
      () => expression == StevessrExpression.neutral
          ? _assetLoader(path)
          : _restore(character, expression),
    ).onError<Object>((error, stackTrace) {
      if (identical(_cache[key], pending)) _cache.remove(key);
      Error.throwWithStackTrace(error, stackTrace);
    });
    _cache[key] = pending;
    return pending;
  }

  /// 从 artwork 包直读相对 [root] 的素材，缺失时返回 null。
  static Future<Uint8List?> readOptional(String relativePath) async {
    try {
      return await _loadBundledAsset(relativePath);
    } catch (_) {
      return null;
    }
  }

  static Future<Uint8List> _loadBundledAsset(String relativePath) async {
    final data = await rootBundle.load('$root$relativePath');
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  Future<Uint8List> _restore(
    StevessrCharacter character,
    StevessrExpression expression,
  ) async {
    final directory = character.type.directory;
    final manifestFuture = _manifests.putIfAbsent(
      directory,
      () => _loadManifest(directory),
    );
    late final Map<String, dynamic> manifest;
    try {
      manifest = await manifestFuture;
    } catch (_) {
      if (identical(_manifests[directory], manifestFuture)) {
        _manifests.remove(directory);
      }
      rethrow;
    }
    final name = character.name.isEmpty ? 'original' : character.name;
    final entry = manifest['characters'][name]['expressions'][expression.key]
        as Map<String, dynamic>;
    return compute(restoreAvatarDelta, <String, Object>{
      'base': await loadCharacter(character, StevessrExpression.neutral),
      'patch': await _assetLoader('$directory/${entry['asset']}'),
      'x': entry['x'] as int,
      'y': entry['y'] as int,
    });
  }

  Future<Map<String, dynamic>> _loadManifest(String directory) async {
    final bytes = await _assetLoader('$directory/manifest.json');
    return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  }
}
