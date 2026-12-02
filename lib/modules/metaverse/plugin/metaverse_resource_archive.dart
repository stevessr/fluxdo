import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';

/// 资源插件的单卷 ZIP，素材始终按包内路径索引。
class MetaverseResourceArchive {
  const MetaverseResourceArchive._({
    required this.manifest,
    required this.publisher,
    required this.digests,
    required this.bytes,
    required this.revision,
  });

  static const maxBytes = 96 * 1024 * 1024;
  static const maxAssetBytes = 8 * 1024 * 1024;
  static const maxAssets = 512;
  static const maxJsonBytes = 32 * 1024;
  static const _manifestName = 'plugin.json';
  static const _publisherName = 'publisher.json';
  static const _assetPrefix = 'assets/';
  static const _utf8Flag = 0x0800;
  static const _descriptorFlag = 0x0008;
  static const _localHeaderSize = 30;
  static const _descriptorSignature = 0x08074b50;
  static final _unsafePathChars = RegExp(r'[\\:\x00-\x1f\x7f]');

  final Map<String, dynamic> manifest;
  final Object? publisher;

  /// 键为相对于 assets/ 的路径，值为文件字节的 SHA-256。
  final Map<String, String> digests;
  final Uint8List bytes;
  final String revision;

  static bool hasZipHeader(List<int> bytes) =>
      bytes.length >= 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4b &&
      bytes[2] == 0x03 &&
      bytes[3] == 0x04;

  /// 校验相对于 assets/ 的 UTF-8 路径，保留目录、大小写及 Unicode 字符。
  static bool isAssetPath(String path) =>
      !_unsafePathChars.hasMatch(path) &&
      path
          .split('/')
          .every((part) => part.isNotEmpty && part != '.' && part != '..') &&
      utf8.encode(path).length <= 0xffff - _assetPrefix.length;

  static Future<MetaverseResourceArchive> parse(Uint8List bytes) async {
    if (bytes.length > maxBytes) {
      throw const FormatException('资源包超过大小上限');
    }
    if (!hasZipHeader(bytes)) throw const FormatException('资源包须为 ZIP');

    // 转移一份快照，解析后的对象随 isolate 退出转回，条目数据直接使用视图。
    final data = TransferableTypedData.fromList([bytes]);
    return Isolate.run(() => _parse(data.materialize().asUint8List()));
  }

  static MetaverseResourceArchive _parse(Uint8List bytes) {
    try {
      final input = InputMemoryStream(bytes);
      final (headers, directoryOffset) = _readIndex(input);
      Map<String, dynamic>? manifest;
      Map<String, dynamic>? publisher;
      final digests = <String, String>{};
      for (var i = 0; i < headers.length; i++) {
        final header = headers[i];
        final end = i + 1 < headers.length
            ? headers[i + 1].localHeaderOffset
            : directoryOffset;
        final content = _readEntry(input, header, end);
        switch (header.filename) {
          case _manifestName:
            manifest = _decodeObject(content, _manifestName);
          case _publisherName:
            publisher = _decodeObject(content, _publisherName);
            if (publisher.isEmpty) {
              throw const FormatException('publisher.json 须为非空 JSON 对象');
            }
          default:
            final path = header.filename.substring(_assetPrefix.length);
            digests[path] = sha256.convert(content).toString();
        }
      }
      return MetaverseResourceArchive._(
        manifest: manifest!,
        publisher: publisher,
        digests: Map.unmodifiable(digests),
        bytes: bytes.asUnmodifiableView(),
        revision: sha256.convert(bytes).toString(),
      );
    } on ArchiveException {
      throw const FormatException('ZIP 结构无效');
    } on RangeError {
      throw const FormatException('ZIP 条目越界');
    }
  }

  /// 读取中央目录及指定素材的数据。路径无效、找不到素材或读取失败时返回 null。
  static Future<Uint8List?> readAsset(String archivePath, String path) async {
    if (!isAssetPath(path)) return null;
    return Isolate.run(() {
      InputFileStream? input;
      try {
        input = InputFileStream(archivePath);
        final (headers, directoryOffset) = _readIndex(input);
        final index = headers.indexWhere(
          (header) => header.filename == '$_assetPrefix$path',
        );
        if (index == -1) return null;
        final end = index + 1 < headers.length
            ? headers[index + 1].localHeaderOffset
            : directoryOffset;
        return _readEntry(input, headers[index], end);
      } on FileSystemException {
        return null;
      } on ArchiveException {
        return null;
      } on FormatException {
        return null;
      } on RangeError {
        return null;
      } finally {
        input?.closeSync();
      }
    });
  }

  static Map<String, dynamic> _decodeObject(Uint8List bytes, String name) {
    Object? value;
    try {
      value = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw FormatException('$name 须为 UTF-8 JSON 对象');
    }
    if (value is! Map<String, dynamic>) {
      throw FormatException('$name 须为 JSON 对象');
    }
    return Map.unmodifiable(value);
  }

  static (List<ZipFileHeader>, int) _readIndex(InputStream input) {
    final length = input.totalLength;
    if (length > maxBytes ||
        length < ZipDirectory.eocdSize ||
        input.readUint32() != ZipFile.zipSignature) {
      throw const FormatException('资源包 ZIP 格式或大小无效');
    }
    final directory = ZipDirectory();
    final headers = directory
        .headers(input, verify: true)
        .take(maxAssets + 3)
        .toList();
    final directoryOffset = directory.centralDirectoryOffset;
    if (headers.isEmpty ||
        headers.length > maxAssets + 2 ||
        directoryOffset < _localHeaderSize ||
        directory.numberOfThisDisk != 0 ||
        directory.diskWithTheStartOfTheCentralDirectory != 0 ||
        directory.totalCentralDirectoryEntriesOnThisDisk != headers.length ||
        directory.totalCentralDirectoryEntries != headers.length ||
        directoryOffset + directory.centralDirectorySize !=
            directory.filePosition ||
        directory.filePosition +
                ZipDirectory.eocdSize +
                directory.zipFileComment.length !=
            length) {
      throw const FormatException('ZIP 中央目录无效');
    }

    final central = input.subset(
      position: directoryOffset,
      length: directory.centralDirectorySize,
    );
    final names = <String>{};
    final offsets = <int>{};
    var assetCount = 0;
    for (final header in headers) {
      final name = header.filename;
      final isMetadata = name == _manifestName || name == _publisherName;
      if (!isMetadata &&
          (!name.startsWith(_assetPrefix) ||
              !isAssetPath(name.substring(_assetPrefix.length)))) {
        throw FormatException('ZIP 条目路径无效：$name');
      }
      if (!names.add(name) || !offsets.add(header.localHeaderOffset)) {
        throw FormatException('ZIP 条目重复：$name');
      }
      if (!isMetadata && ++assetCount > maxAssets) {
        throw const FormatException('素材数量超过上限');
      }
      final mode = (header.externalFileAttributes >> 16) & 0xf000;
      if ((mode != 0 && mode != 0x8000) ||
          header.externalFileAttributes & 0x18 != 0 ||
          header.diskNumberStart != 0 ||
          header.localHeaderOffset < 0 ||
          header.localHeaderOffset > directoryOffset - _localHeaderSize ||
          header.generalPurposeBitFlag & ~(_utf8Flag | _descriptorFlag) != 0 ||
          header.compressionMethod != ZipFile.zipCompressionStore) {
        throw FormatException('ZIP 条目须为未压缩的普通文件：$name');
      }
      final size = header.uncompressedSize;
      if (size < 0 ||
          size > (isMetadata ? maxJsonBytes : maxAssetBytes) ||
          header.compressedSize != size) {
        throw FormatException('ZIP 条目大小无效：$name');
      }

      // 对比原始文件名，拒绝非 UTF-8 名称及替换原名的 Unicode 扩展记录。
      central.skip(28);
      final nameLength = central.readUint16();
      final extraLength = central.readUint16();
      final commentLength = central.readUint16();
      central.skip(12);
      _checkName(central, nameLength, name);
      central.skip(extraLength + commentLength);
    }
    if (!central.isEOS ||
        !names.contains(_manifestName) ||
        !offsets.contains(0)) {
      throw const FormatException('ZIP 目录或清单无效');
    }
    if (assetCount == 0) throw const FormatException('资源包缺少素材');
    headers.sort((a, b) => a.localHeaderOffset.compareTo(b.localHeaderOffset));
    return (headers, directoryOffset);
  }

  static Uint8List _readEntry(
    InputStream input,
    ZipFileHeader header,
    int end,
  ) {
    final name = header.filename;
    final offset = header.localHeaderOffset;
    if (end - offset < _localHeaderSize) {
      throw FormatException('ZIP 条目重叠：$name');
    }
    final local = input.subset(position: offset, length: end - offset);
    if (local.readUint32() != ZipFile.zipSignature) {
      throw FormatException('ZIP 条目头无效：$name');
    }
    local.skip(2);
    final flags = local.readUint16();
    final hasDescriptor = flags & _descriptorFlag != 0;
    final method = local.readUint16();
    local.skip(4);
    final crc = local.readUint32();
    final compressedSize = local.readUint32();
    final size = local.readUint32();
    final nameLength = local.readUint16();
    final extraLength = local.readUint16();
    bool matches(int actual, int declared) =>
        actual == declared || hasDescriptor && actual == 0;
    if (flags != header.generalPurposeBitFlag ||
        method != ZipFile.zipCompressionStore ||
        !matches(crc, header.crc32) ||
        !matches(compressedSize, header.compressedSize) ||
        !matches(size, header.uncompressedSize) ||
        nameLength + extraLength + header.compressedSize > local.length) {
      throw FormatException('ZIP 条目头与中央目录不符：$name');
    }
    _checkName(local, nameLength, name);
    local.skip(extraLength + header.compressedSize);
    if (hasDescriptor) {
      if (local.length == 16 && local.readUint32() != _descriptorSignature ||
          local.length != 12 ||
          local.readUint32() != header.crc32 ||
          local.readUint32() != header.compressedSize ||
          local.readUint32() != header.uncompressedSize) {
        throw FormatException('ZIP 条目数据描述符无效：$name');
      }
    }
    if (!local.isEOS) throw FormatException('ZIP 存在额外条目或数据：$name');

    // 已核对两处头信息，ZipFile 此时只读取 STORED 数据，不触发解压或链接处理。
    final file = header.file!;
    if (file.flags != flags ||
        file.compressionMethod != CompressionType.none ||
        file.unsupportedMethod != null ||
        file.crc32 != header.crc32) {
      throw FormatException('ZIP 条目头与中央目录不符：$name');
    }
    final bytes = file.getStream(decompress: false).toUint8List();
    if (bytes.length != header.uncompressedSize ||
        getCrc32(bytes) != header.crc32) {
      throw FormatException('ZIP 条目 CRC 或大小不匹配：$name');
    }
    return bytes;
  }

  static void _checkName(InputStream input, int length, String name) {
    final raw = input.readBytes(length).toUint8List();
    if (!const ListEquality<int>().equals(raw, utf8.encode(name))) {
      throw FormatException('ZIP 条目名称无效：$name');
    }
  }
}
