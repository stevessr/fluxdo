import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

/// 插件包自带素材：随 .fluxplugin 的 base64 二进制资源，安装后与代码同版本
/// 保存，界面经 `asset:<名称>` 引用，不经过网络权限。
///
/// 校验在安装时一次完成：名称、数量、单文件与总量上限、解码合法性与
/// 内容嗅探（防止把文本伪装成图片）；运行时只读内存字节，不做任何 IO。
class MetaversePluginAssetSet {
  const MetaversePluginAssetSet.empty() : _entries = const {};

  const MetaversePluginAssetSet._(this._entries);

  static const maxAssets = 32;
  static const maxAssetBytes = 512 * 1024;
  static const maxTotalBytes = 2 * 1024 * 1024;
  static final _namePattern = RegExp(r'^[a-z0-9][a-z0-9_.-]{0,63}$');

  /// 界面引用前缀：Image/Avatar 的 url 写作 `asset:<名称>`。
  static const urlScheme = 'asset:';

  static bool isValidName(String name) => _namePattern.hasMatch(name);

  final Map<String, Uint8List> _entries;

  bool get isEmpty => _entries.isEmpty;
  bool get isNotEmpty => _entries.isNotEmpty;
  int get length => _entries.length;
  Iterable<String> get names => _entries.keys;

  Uint8List? resolve(String? name) =>
      name == null ? null : _entries[name];

  /// 已安装索引里的紧凑展示：仅名称与字节数。
  Map<String, int> get sizes =>
      {for (final entry in _entries.entries) entry.key: entry.value.length};

  static Uint8List _decode(Object? raw) {
    if (raw is! String || raw.isEmpty) {
      throw const FormatException('素材数据须为非空 base64 字符串');
    }
    Uint8List bytes;
    try {
      bytes = base64.decode(base64.normalize(raw));
    } on FormatException {
      throw const FormatException('素材 base64 无法解码');
    }
    if (bytes.isEmpty || bytes.length > maxAssetBytes) {
      throw const FormatException('素材为空或超过单文件上限');
    }
    return bytes;
  }

  /// 内容嗅探：只接受位图或矢量图，文本与可执行内容一律拒绝。
  static void _validateContent(String name, Uint8List bytes) {
    final looksLikeImage = (bytes.length >= 12 &&
            const [
              [0x89, 0x50, 0x4E, 0x47], // PNG
              [0xFF, 0xD8, 0xFF], // JPEG
            ].any((magic) => _startsWith(bytes, magic))) ||
        _startsWith(bytes, const [0x52, 0x49, 0x46, 0x46]) &&
            bytes.length >= 16 && // WEBP (RIFF)
            _startsWith(bytes.sublist(8), const [0x57, 0x45, 0x42, 0x50]) ||
        _startsWithAscii(bytes, '<svg') ||
        _startsWithAscii(bytes, '<?xml');
    if (!looksLikeImage) {
      throw FormatException('素材 $name 不是可显示的图片');
    }
  }

  static bool _startsWith(List<int> bytes, List<int> magic) {
    if (bytes.length < magic.length) return false;
    for (var i = 0; i < magic.length; i++) {
      if (bytes[i] != magic[i]) return false;
    }
    return true;
  }

  static bool _startsWithAscii(Uint8List bytes, String prefix) =>
      _startsWith(bytes, prefix.codeUnits);

  factory MetaversePluginAssetSet.parse(Object? raw) {
    if (raw == null) return const MetaversePluginAssetSet.empty();
    if (raw is! Map) throw const FormatException('素材集合须为对象');
    if (raw.isEmpty) return const MetaversePluginAssetSet.empty();
    if (raw.length > maxAssets) {
      throw const FormatException('素材数量超过上限');
    }
    var total = 0;
    final entries = <String, Uint8List>{};
    for (final entry in raw.entries) {
      final name = entry.key;
      if (name is! String || !isValidName(name)) {
        throw FormatException('素材名称无效: $name');
      }
      final bytes = _decode(entry.value);
      _validateContent(name, bytes);
      total += bytes.length;
      if (total > maxTotalBytes) {
        throw const FormatException('素材总量超过上限');
      }
      entries[name] = bytes;
    }
    return MetaversePluginAssetSet._(Map.unmodifiable(entries));
  }

  factory MetaversePluginAssetSet.fromBytes(Map<String, Uint8List> entries) {
    if (entries.length > maxAssets) {
      throw const FormatException('素材数量超过上限');
    }
    var total = 0;
    for (final entry in entries.entries) {
      if (!isValidName(entry.key)) {
        throw FormatException('素材名称无效: ${entry.key}');
      }
      _validateContent(entry.key, entry.value);
      total += entry.value.length;
      if (total > maxTotalBytes) {
        throw const FormatException('素材总量超过上限');
      }
    }
    return MetaversePluginAssetSet._(Map.unmodifiable(entries));
  }

  Map<String, Object?> toJson() => {
    for (final entry in _entries.entries) entry.key: base64.encode(entry.value),
  };

  static MetaversePluginAssetSet fromJson(Object? raw) {
    if (raw == null) return const MetaversePluginAssetSet.empty();
    if (raw is! Map) throw const FormatException('已保存素材格式无效');
    final entries = <String, Uint8List>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || !isValidName(entry.key as String)) {
        throw const FormatException('已保存素材名称无效');
      }
      final value = entry.value;
      if (value is! String) throw const FormatException('已保存素材数据无效');
      entries[entry.key as String] = _decode(value);
    }
    return MetaversePluginAssetSet._(Map.unmodifiable(entries));
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! MetaversePluginAssetSet || other.length != length) {
      return false;
    }
    for (final entry in _entries.entries) {
      final counterpart = other._entries[entry.key];
      if (counterpart == null ||
          !const ListEquality<int>().equals(entry.value, counterpart)) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode {
    final keys = _entries.keys.toList()..sort();
    return Object.hashAll([
      for (final key in keys) Object.hash(key, Object.hashAll(_entries[key]!)),
    ]);
  }
}
