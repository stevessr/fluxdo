import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 移动端和 Apple 文件授权由平台读取，桌面普通路径使用受安装器限流的流。
class MetaversePluginFileReader {
  static const channel = MethodChannel('com.fluxdo/plugin_files');

  static Stream<List<int>> read(Uri uri, {String? token}) async* {
    final isApple =
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS;
    final usePlatform = uri.scheme == 'content' || isApple;
    if (!usePlatform) {
      yield* File.fromUri(uri).openRead();
      return;
    }

    final Object arguments = isApple && token != null && token.isNotEmpty
        ? <String, String>{'uri': uri.toString(), 'token': token}
        : uri.toString();

    final String? path;
    try {
      path = await channel.invokeMethod<String>('copyFileToCache', arguments);
    } on MissingPluginException {
      // 兼容尚未支持文件暂存的 runner，旧接口仍限制在 2 MiB。
      final bytes = await channel.invokeMethod<Uint8List>(
        'readFile',
        arguments,
      );
      if (bytes == null) throw const FormatException('无法读取插件文件');
      yield bytes;
      return;
    }
    if (path == null || path.isEmpty) throw const FormatException('无法读取插件文件');

    final file = File(path);
    try {
      await for (final chunk in file.openRead()) {
        yield chunk;
      }
    } finally {
      try {
        await file.delete();
      } on PathNotFoundException {
        // 系统可能已清理缓存。
      }
    }
  }
}
