import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_resource_archive.dart';
import 'package:path/path.dart' as p;

/// 将可通过 HTTPS 发布的插件目录打包，供客户端离线安装。
Future<void> main(List<String> args) async {
  if (args.length < 2 || args.length > 3) {
    _usage();
    return;
  }
  final root = Directory(args.first).absolute.uri;
  final output = File(args[1]);
  final manifestFile = File.fromUri(root.resolve('plugin.json'));
  final manifestBytes = await manifestFile.readAsBytes();
  final manifest =
      jsonDecode(utf8.decode(manifestBytes)) as Map<String, dynamic>;
  if (manifest['type'] == 'resources') {
    final assetsOverride = args.length == 3
        ? Directory(args[2]).absolute
        : null;
    await _packResources(root, output, manifestBytes, assetsOverride);
    stdout.writeln(output.absolute.path);
    return;
  }
  if (args.length != 2) {
    _usage();
    return;
  }
  final files = <String, String>{};
  for (final key in ['ui', 'script']) {
    final path = manifest[key] as String;
    final uri = Uri.parse(path);
    if (uri.hasScheme ||
        uri.hasAuthority ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.pathSegments.any(
          (part) =>
              part == '..' ||
              part == '.' ||
              part.isEmpty ||
              part.contains('/') ||
              part.contains(r'\'),
        ) ||
        path.startsWith('/')) {
      throw FormatException('资源必须位于插件目录内：$key');
    }
    final file = File.fromUri(root.resolveUri(uri));
    final resolved = File(await file.resolveSymbolicLinks()).absolute.uri;
    final canonicalRoot = Directory(
      await Directory.fromUri(root).resolveSymbolicLinks(),
    ).absolute.uri;
    if (!resolved.toString().startsWith(canonicalRoot.toString())) {
      throw FormatException('资源位于插件目录之外：$key');
    }
    files[path] = await file.readAsString();
  }
  // 可选的 assets/ 目录：打包为 base64 素材映射，客户端安装时复检
  // 名称、体积与图片格式。目录名即界面引用的 `asset:<名称>`。
  final assets = <String, String>{};
  final assetsDirectory = Directory.fromUri(root.resolve('assets/'));
  if (assetsDirectory.existsSync()) {
    final canonicalRoot = Directory(
      await Directory.fromUri(root).resolveSymbolicLinks(),
    ).absolute.uri;
    final artFiles =
        assetsDirectory
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in artFiles) {
      final name = file.uri.pathSegments.last.replaceAll(
        RegExp(r'\.[^.]+$'),
        '',
      );
      final resolved = File(await file.resolveSymbolicLinks()).absolute.uri;
      if (!resolved.toString().startsWith(canonicalRoot.toString())) {
        throw FormatException('素材位于插件目录之外：${file.path}');
      }
      assets[name] = base64.encode(await file.readAsBytes());
    }
  }
  await output.parent.create(recursive: true);
  await output.writeAsString(
    jsonEncode({
      'manifest': manifest,
      'files': files,
      if (assets.isNotEmpty) 'assets': assets,
    }),
  );
  stdout.writeln(output.absolute.path);
}

void _usage() {
  stderr.writeln(
    '用法：dart run tool/pack_metaverse_plugin.dart <插件目录> <输出文件> [素材目录（资源插件）]',
  );
  exitCode = 64;
}

Future<void> _packResources(
  Uri root,
  File output,
  Uint8List manifest,
  Directory? assetsOverride,
) async {
  if (manifest.length > MetaverseResourceArchive.maxJsonBytes) {
    throw const FormatException('plugin.json 超过大小上限');
  }
  final publisherFile = File.fromUri(root.resolve('publisher.json'));
  final publisherType = await FileSystemEntity.type(
    publisherFile.path,
    followLinks: false,
  );
  Uint8List? publisher;
  if (publisherType != FileSystemEntityType.notFound) {
    if (publisherType != FileSystemEntityType.file) {
      throw const FormatException('publisher.json 须为普通文件');
    }
    publisher = await _readResourceFile(
      publisherFile,
      MetaverseResourceArchive.maxJsonBytes,
    );
    final value = jsonDecode(utf8.decode(publisher));
    if (value is! Map<String, dynamic> || value.isEmpty) {
      throw const FormatException('publisher.json 须为非空 JSON 对象');
    }
  }

  final assetsRoot =
      assetsOverride ?? Directory.fromUri(root.resolve('assets/'));
  final assetsType = await FileSystemEntity.type(
    assetsRoot.path,
    followLinks: false,
  );
  final assets = <String, File>{};
  if (assetsType == FileSystemEntityType.directory) {
    if (p.isWithin(assetsRoot.path, output.absolute.path)) {
      throw const FormatException('输出文件须位于素材目录之外');
    }
    await for (final entry in assetsRoot.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entry is Directory || p.basename(entry.path) == '.gitkeep') continue;
      if (entry is! File) throw FormatException('素材须为普通文件：${entry.path}');
      final path = p
          .split(p.relative(entry.path, from: assetsRoot.path))
          .join('/');
      if (!MetaverseResourceArchive.isAssetPath(path) ||
          assets.containsKey(path)) {
        throw FormatException('素材路径无效或重复：$path');
      }
      assets[path] = entry;
      if (assets.length > MetaverseResourceArchive.maxAssets) {
        throw const FormatException('素材数量超过上限');
      }
    }
  } else if (assetsOverride != null ||
      assetsType != FileSystemEntityType.notFound) {
    throw FormatException('素材目录无效：${assetsRoot.path}');
  }
  if (assets.isEmpty) throw const FormatException('资源包缺少素材');

  await output.parent.create(recursive: true);
  final staging = await output.parent.createTemp('.fluxplugin-');
  try {
    final stagedFile = File(p.join(staging.path, 'package.zip'));
    final stream = OutputFileStream(stagedFile.path);
    try {
      final encoder = ZipEncoder()
        ..startEncode(stream, modified: DateTime(1980));
      void add(String name, Uint8List data) {
        if (stream.length + data.length > MetaverseResourceArchive.maxBytes) {
          throw const FormatException('资源包超过大小上限');
        }
        encoder.add(
          ArchiveFile.bytes(name, data)..compression = CompressionType.none,
        );
      }

      add('plugin.json', manifest);
      if (publisher != null) add('publisher.json', publisher);
      for (final path in assets.keys.toList()..sort()) {
        final bytes = await _readResourceFile(
          assets[path]!,
          MetaverseResourceArchive.maxAssetBytes,
        );
        add('assets/$path', bytes);
      }
      encoder.endEncode();
    } finally {
      await stream.close();
    }
    if (await stagedFile.length() > MetaverseResourceArchive.maxBytes) {
      throw const FormatException('资源包超过大小上限');
    }
    await stagedFile.rename(output.path);
  } finally {
    await staging.delete(recursive: true);
  }
}

Future<Uint8List> _readResourceFile(File file, int limit) async {
  final input = await file.open();
  try {
    final length = await input.length();
    if (length > limit) throw FormatException('文件超过大小上限：${file.path}');
    final bytes = await input.read(length + 1);
    if (bytes.length != length) {
      throw FormatException('打包期间文件大小已变化：${file.path}');
    }
    return bytes;
  } finally {
    await input.close();
  }
}
