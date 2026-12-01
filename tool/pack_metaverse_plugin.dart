import 'dart:convert';
import 'dart:io';

/// 将可通过 HTTPS 发布的插件目录打包，供客户端离线安装。
Future<void> main(List<String> args) async {
  if (args.length != 2) {
    stderr.writeln('用法：dart run tool/pack_metaverse_plugin.dart <插件目录> <输出文件>');
    exitCode = 64;
    return;
  }
  final root = Directory(args.first).absolute.uri;
  final manifest = jsonDecode(
    await File.fromUri(root.resolve('plugin.json')).readAsString(),
  ) as Map<String, dynamic>;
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
      final name = file.uri.pathSegments.last.replaceAll(RegExp(r'\.[^.]+$'), '');
      final resolved = File(await file.resolveSymbolicLinks()).absolute.uri;
      if (!resolved.toString().startsWith(canonicalRoot.toString())) {
        throw FormatException('素材位于插件目录之外：${file.path}');
      }
      assets[name] = base64.encode(await file.readAsBytes());
    }
  }
  final output = File(args.last);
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
