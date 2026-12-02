import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_resource_archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../tool/pack_metaverse_plugin.dart' as packer;

const _manifest = {'type': 'resources', 'id': 'com.example.resources'};
const _assetPath = '目录/角色.webp';
const _asset = [0, 127, 255];

void main() {
  test('打包器从指定目录收录 UTF-8 路径及发布者数据', () async {
    final root = await _temporaryDirectory();
    await _writeText(root, 'plugin.json', jsonEncode(_manifest));
    await _writeText(root, 'publisher.json', '{"signature":"test"}');
    await _writeText(root, 'assets/unused.txt', 'ignored by override');
    final assets = Directory(p.join(root.path, 'source'));
    await _writeText(assets, '.gitkeep', '');
    final asset = File(p.join(assets.path, _assetPath));
    await asset.parent.create(recursive: true);
    await asset.writeAsBytes(_asset);
    final output = File(p.join(root.path, 'test.fluxplugin'));

    await packer.main([root.path, output.path, assets.path]);
    final bytes = await output.readAsBytes();
    expect(MetaverseResourceArchive.hasZipHeader(bytes), isTrue);
    final archive = await MetaverseResourceArchive.parse(bytes);
    expect(archive.manifest, _manifest);
    expect(archive.publisher, {'signature': 'test'});
    expect(archive.digests, {_assetPath: sha256.convert(_asset).toString()});
    expect(archive.revision, sha256.convert(bytes).toString());
    expect(archive.bytes, bytes);
    expect(
      await MetaverseResourceArchive.readAsset(output.path, _assetPath),
      _asset,
    );
    expect(
      await MetaverseResourceArchive.readAsset(output.path, 'missing.webp'),
      isNull,
    );
    expect(
      await MetaverseResourceArchive.readAsset(output.path, '../plugin.json'),
      isNull,
    );
  });

  test('打包器默认从插件的 assets 目录读取，发布者可省略', () async {
    final root = await _temporaryDirectory();
    await _writeText(root, 'plugin.json', jsonEncode(_manifest));
    await _writeText(root, 'assets/nested/data.json', '{}');
    final output = File(p.join(root.path, 'test.fluxplugin'));

    await packer.main([root.path, output.path]);
    final archive = await MetaverseResourceArchive.parse(
      await output.readAsBytes(),
    );
    expect(archive.publisher, isNull);
    expect(archive.digests.keys, ['nested/data.json']);
  });

  test('脚本插件继续生成 JSON 和 base64 素材', () async {
    final root = await _temporaryDirectory();
    const manifest = {'ui': 'ui.rfwtxt', 'script': 'main.js'};
    await _writeText(root, 'plugin.json', jsonEncode(manifest));
    await _writeText(root, 'ui.rfwtxt', 'ui');
    await _writeText(root, 'main.js', 'script');
    await _writeText(root, 'assets/nested/avatar.webp', 'asset');
    final output = File(p.join(root.path, 'test.fluxplugin'));

    await packer.main([root.path, output.path]);
    expect(jsonDecode(await output.readAsString()), {
      'manifest': manifest,
      'files': {'ui.rfwtxt': 'ui', 'main.js': 'script'},
      'assets': {'avatar': base64.encode(utf8.encode('asset'))},
    });
  });

  test('拒绝异常路径、重复条目、压缩条目、目录及符号链接', () async {
    for (final file in [
      _stored('assets/../invalid.webp', _asset),
      _stored('assets//invalid.webp', _asset),
      _stored('assets/C:/invalid.webp', _asset),
      _stored('extra.txt', _asset),
      _stored('assets/$_assetPath', _asset),
      ArchiveFile.bytes('assets/deflated', List.filled(256, 1)),
      ArchiveFile.directory('assets/folder/'),
      ArchiveFile.symlink('assets/link', 'target'),
      _stored('assets/device', _asset)..mode = 0x2000,
    ]) {
      await expectLater(
        MetaverseResourceArchive.parse(
          _zip([_manifestEntry(), _assetEntry(), file]),
        ),
        throwsFormatException,
        reason: file.name,
      );
    }
    expect(MetaverseResourceArchive.isAssetPath(_assetPath), isTrue);
    for (final path in ['a\\b', '/a', 'a/', '.', '..', 'a/./b', 'a\u0000b']) {
      expect(MetaverseResourceArchive.isAssetPath(path), isFalse, reason: path);
    }
  });

  test('拒绝无素材、无清单以及无效的发布者 JSON', () async {
    await expectLater(
      MetaverseResourceArchive.parse(_zip([_manifestEntry()])),
      throwsFormatException,
    );
    await expectLater(
      MetaverseResourceArchive.parse(_zip([_assetEntry()])),
      throwsFormatException,
    );
    for (final content in ['{}', 'null', '[]', '{']) {
      await expectLater(
        MetaverseResourceArchive.parse(
          _zip([
            _manifestEntry(),
            _assetEntry(),
            _stored('publisher.json', utf8.encode(content)),
          ]),
        ),
        throwsFormatException,
      );
    }
  });

  test('拒绝超过素材数量、单文件及 JSON 上限的条目', () async {
    await expectLater(
      MetaverseResourceArchive.parse(
        _zip([
          _manifestEntry(),
          for (var i = 0; i <= MetaverseResourceArchive.maxAssets; i++)
            _stored('assets/$i.bin', []),
        ]),
      ),
      throwsFormatException,
    );
    for (final (path, limit) in [
      ('assets/too-large.bin', MetaverseResourceArchive.maxAssetBytes),
      ('plugin.json', MetaverseResourceArchive.maxJsonBytes),
      ('publisher.json', MetaverseResourceArchive.maxJsonBytes),
    ]) {
      await expectLater(
        MetaverseResourceArchive.parse(
          _zip([
            if (path != 'plugin.json') _manifestEntry(),
            _assetEntry(),
            _stored(path, Uint8List(limit + 1)),
          ]),
        ),
        throwsFormatException,
        reason: path,
      );
    }
  });

  test('拒绝 CRC 错误、尾随数据及本地文件名不匹配', () async {
    final source = _zip([_manifestEntry(), _assetEntry()]);
    final directory = ZipDirectory()..read(InputMemoryStream(source));
    final offset = directory.fileHeaders.last.localHeaderOffset;
    final data = ByteData.sublistView(source, offset);
    final nameLength = data.getUint16(26, Endian.little);
    final extraLength = data.getUint16(28, Endian.little);
    final corrupted = Uint8List.fromList(source);
    corrupted[offset + 30 + nameLength + extraLength] ^= 1;
    final wrongName = Uint8List.fromList(source);
    wrongName[offset + 30] = 0x78;

    for (final bytes in [
      corrupted,
      wrongName,
      Uint8List.fromList([...source, 0]),
    ]) {
      await expectLater(
        MetaverseResourceArchive.parse(bytes),
        throwsFormatException,
      );
    }
    final root = await _temporaryDirectory();
    final output = await File(p.join(root.path, 'invalid.fluxplugin'))
        .writeAsBytes(corrupted);
    expect(
      await MetaverseResourceArchive.readAsset(output.path, _assetPath),
      isNull,
    );
  });
}

Future<Directory> _temporaryDirectory() async {
  final directory = await Directory.systemTemp.createTemp('fluxdo-pack-test-');
  addTearDown(() => directory.delete(recursive: true));
  return directory;
}

Future<void> _writeText(Directory root, String path, String text) async {
  final file = File(p.join(root.path, path));
  await file.parent.create(recursive: true);
  await file.writeAsString(text);
}

ArchiveFile _stored(String name, List<int> bytes) =>
    ArchiveFile.bytes(name, bytes)..compression = CompressionType.none;

ArchiveFile _manifestEntry() =>
    _stored('plugin.json', utf8.encode(jsonEncode(_manifest)));

ArchiveFile _assetEntry() => _stored('assets/$_assetPath', _asset);

Uint8List _zip(List<ArchiveFile> entries) {
  final output = OutputMemoryStream();
  final zip = ZipEncoder()..startEncode(output);
  for (final entry in entries) {
    zip.add(entry);
  }
  zip.endEncode();
  return output.getBytes();
}
