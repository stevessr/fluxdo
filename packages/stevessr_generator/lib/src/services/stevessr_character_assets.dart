import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../models/stevessr_render_params.dart';
import 'avatar_delta_codec.dart';

/// StevesSR 角色素材加载入口。
///
/// 默认读取包内 assets；宿主可在启动时注入 [byteResolver]（例如 Android
/// 上的离线资源包），命中后不再经过 rootBundle。路径始终以包内资产约定
/// 表示，由宿主负责映射到自己的存储。
abstract final class StevessrCharacterAssets {
  static const root = 'packages/stevessr_generator/assets/images/avater/';

  /// 注入的替代读取器：入参为包内资产路径（相对 [root]），返回字节；
  /// 返回 null 表示未命中，回退 rootBundle。仅供宿主进程内注入。
  static Future<Uint8List?> Function(String path)? byteResolver;

  static final _cache = <String, Future<Uint8List>>{};
  static final _manifests = <String, Future<Map<String, dynamic>>>{};

  static bool usesDelta(
    StevessrCharacter character,
    StevessrExpression emotion,
  ) =>
      character.usesExpressionDeltas &&
      character.resolveExpression(emotion) != StevessrExpression.neutral;

  static Future<Uint8List> load(
    StevessrCharacter character,
    StevessrExpression emotion,
  ) async {
    final base = '$root${character.assetPath(emotion: emotion)}';
    if (!usesDelta(character, emotion)) {
      // 非 delta 主图也走统一缓存：注入解析器（资源包）时同样生效。
      final key = character.type.directory;
      if (_cache.length >= 8 && !_cache.containsKey(key)) {
        _cache.remove(_cache.keys.first);
      }
      return _cache.putIfAbsent(
        key,
        () async {
          final bytes = await readOptional(
            character.assetPath(emotion: emotion),
          );
          if (bytes == null) return _loadAsset(base);
          return bytes;
        },
      );
    }
    final resolved = character.resolveExpression(emotion);
    final key = '${character.type.directory}/${character.name}/${resolved.key}';
    if (_cache.length >= 8 && !_cache.containsKey(key)) {
      _cache.remove(_cache.keys.first);
    }
    final pending = _cache.putIfAbsent(
      key,
      () => _restore(character, resolved, base),
    );
    try {
      return await pending;
    } catch (_) {
      if (identical(_cache[key], pending)) _cache.remove(key);
      rethrow;
    }
  }

  /// 直读一份相对 [root] 的素材；注入的解析器优先，未命中回退包内资产。
  static Future<Uint8List?> readOptional(String relativePath) async {
    final path = '$root$relativePath';
    final resolver = byteResolver;
    if (resolver != null) {
      try {
        final bytes = await resolver(path);
        if (bytes != null) return bytes;
      } catch (_) {
        // 解析器失败视为未命中。
      }
    }
    try {
      return await _loadAsset(path);
    } catch (_) {
      return null;
    }
  }

  static Future<Uint8List> _loadAsset(String path) async {
    final data = await rootBundle.load(path);
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  static Future<Uint8List> _restore(
    StevessrCharacter character,
    StevessrExpression emotion,
    String base,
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
      _manifests.remove(directory);
      rethrow;
    }
    final name = character.name.isEmpty ? 'original' : character.name;
    final entry =
        manifest['characters'][name]['expressions'][emotion.key]
            as Map<String, dynamic>;
    return compute(restoreAvatarDelta, <String, Object>{
      'base': await _loadAsset(base),
      'patch': await _loadAsset('$root$directory/${entry['asset']}'),
      'x': entry['x'] as int,
      'y': entry['y'] as int,
    });
  }

  /// 差分清单：优先走注入的解析器（资源包），失败回退包内资产。
  static Future<Map<String, dynamic>> _loadManifest(String directory) async {
    final path = '$root$directory/manifest.json';
    final resolver = byteResolver;
    if (resolver != null) {
      try {
        final bytes = await resolver(path);
        if (bytes != null) {
          return jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
        }
      } catch (_) {
        // 未命中或损坏清单：回退包内资产。
      }
    }
    final text = await rootBundle.loadString(path);
    return jsonDecode(text) as Map<String, dynamic>;
  }
}
