import 'dart:convert';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:rfw/formats.dart';

import 'metaverse_plugin_assets.dart';
import 'metaverse_plugin_icons.dart';
import 'metaverse_plugin_manifest.dart';
import 'metaverse_plugin_network.dart';
import 'metaverse_plugin_store.dart';
import 'metaverse_package_signature.dart';
import 'metaverse_resource_archive.dart';
import 'package:fluxdo_plugin_runtime/fluxdo_plugin_runtime.dart';

/// 下载并校验完毕、等待用户确认的插件包。
@immutable
class MetaversePluginPackage {
  const MetaversePluginPackage({
    required this.manifest,
    required this.source,
    required this.code,
    this.assets = const MetaversePluginAssetSet.empty(),
    this.icons = const MetaversePluginIconSet.empty(),
    this.signature,
  }) : resourceArchive = null;

  const MetaversePluginPackage.resources({
    required this.manifest,
    required this.source,
    required MetaverseResourceArchive this.resourceArchive,
    this.signature,
  }) : code = (ui: '', script: ''),
       assets = const MetaversePluginAssetSet.empty(),
       icons = const MetaversePluginIconSet.empty();

  final MetaversePluginManifest manifest;
  final String source;
  final MetaversePluginCode code;

  /// 脚本包内嵌的图片素材与 SVG 图标随代码保存为同一修订。
  final MetaversePluginAssetSet assets;
  final MetaversePluginIconSet icons;
  final MetaverseResourceArchive? resourceArchive;
  final MetaversePackageSignature? signature;

  String get revision =>
      resourceArchive?.revision ??
      MetaversePluginStore.revisionOf(code, assets: assets, icons: icons);
}

class MetaversePluginInstallException implements Exception {
  const MetaversePluginInstallException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 从清单地址取回插件包并做安装前校验。
///
/// 这里只下载和校验，不落盘：用户在权限确认页同意后才由调用方写入。
class MetaversePluginInstaller {
  MetaversePluginInstaller({
    required this._network,
    this.reservedHosts = const [],
  });

  static const maxManifestBytes = 32 * 1024;
  static const maxUiBytes = 256 * 1024;
  static const maxScriptBytes = 512 * 1024;

  final MetaversePluginNetwork _network;
  final List<String> reservedHosts;

  /// 脚本包的清单、两个代码文件和可选的内嵌素材与图标均计入整包。
  static const maxBundleBytes = 2 * 1024 * 1024;
  Future<MetaversePluginPackage> importBundle(
    Stream<List<int>> stream, {String? source, String? expectedDigest}
  ) async {
    final bytes = BytesBuilder(copy: false);
    final prefix = <int>[];
    var limit = maxBundleBytes;
    await for (final chunk in stream) {
      if (prefix.length < 4) {
        prefix.addAll(chunk.take(4 - prefix.length));
        if (MetaverseResourceArchive.hasZipHeader(prefix)) {
          limit = MetaverseResourceArchive.maxBytes;
        }
      }
      if (chunk.length > limit - bytes.length) {
        throw const MetaversePluginInstallException('插件包过大');
      }
      bytes.add(chunk);
    }
    final raw = bytes.takeBytes();
    if (MetaverseResourceArchive.hasZipHeader(raw)) {
      return _importResourceArchive(raw, source: source, expectedDigest: expectedDigest);
    }
    if (expectedDigest != null && sha256.convert(raw).toString() != expectedDigest) {
      throw const MetaversePluginInstallException('插件包摘要与市场记录不匹配');
    }
    final bundle = jsonDecode(utf8.decode(raw));
    if (bundle is! Map<String, dynamic> ||
        bundle['files'] is! Map<String, dynamic> ||
        utf8.encode(jsonEncode(bundle['manifest'])).length > maxManifestBytes) {
      throw const MetaversePluginInstallException('插件包结构无效');
    }
    final manifest = MetaversePluginManifest.parse(
      bundle['manifest'],
      reservedHosts: reservedHosts,
    );
    if (manifest.isResourcePack) {
      throw const MetaversePluginInstallException('资源插件须使用 ZIP 格式的 .fluxplugin 文件');
    }
    final files = bundle['files'] as Map<String, dynamic>;
    final MetaversePluginAssetSet assets;
    try {
      assets = MetaversePluginAssetSet.parse(bundle['assets']);
    } on FormatException catch (error) {
      throw MetaversePluginInstallException('插件素材无效: ${error.message}');
    }
    final MetaversePluginIconSet icons;
    try {
      icons = MetaversePluginIconSet.parse(bundle['icons']);
    } on FormatException catch (error) {
      throw MetaversePluginInstallException('插件图标无效: ${error.message}');
    }
    final code = _checkedFiles(manifest, files);
    return MetaversePluginPackage(
      manifest: manifest,
      source: source ?? 'file:${manifest.id}',
      code: code,
      assets: assets,
      icons: icons,
      signature: MetaversePackageSignature.verify(bundle),
    );
  }

  Future<MetaversePluginPackage> _importResourceArchive(
    Uint8List bytes, {
    String? source,
    String? expectedDigest,
  }) async {
    try {
      final archive = await MetaverseResourceArchive.parse(bytes);
      if (expectedDigest != null && archive.revision != expectedDigest) {
        throw const MetaversePluginInstallException('插件包摘要与市场记录不匹配');
      }
      final manifest = MetaversePluginManifest.parse(archive.manifest);
      if (!manifest.isResourcePack) {
        throw const MetaversePluginInstallException('ZIP 插件包须声明资源类型');
      }
      return MetaversePluginPackage.resources(
        manifest: manifest,
        source: source ?? 'file:${manifest.id}',
        resourceArchive: archive,
        signature: MetaversePackageSignature.verifyResources(
          archive.manifest, archive.digests, archive.publisher,
        ),
      );
    } on MetaverseManifestException catch (error) {
      throw MetaversePluginInstallException('清单不合法（$error）');
    } on FormatException catch (error) {
      throw MetaversePluginInstallException('资源插件无效（${error.message}）');
    }
  }

  MetaversePluginCode _checkedFiles(
    MetaversePluginManifest manifest,
    Map<String, dynamic> files,
  ) {
    final ui = files[manifest.uiPath], script = files[manifest.scriptPath];
    if (ui is! String ||
        script is! String ||
        utf8.encode(ui).length > maxUiBytes ||
        utf8.encode(script).length > maxScriptBytes) {
      throw const MetaversePluginInstallException('插件资源缺失或过大');
    }
    validateUi(manifest, ui);
    return (ui: ui, script: script);
  }

  /// 远程清单分发脚本，.fluxplugin 地址分发完整插件包。
  Future<MetaversePluginPackage> fetch(String manifestUrl) async {
    final source = Uri.tryParse(manifestUrl.trim());
    if (source == null || source.scheme != 'https' || source.host.isEmpty) {
      throw const MetaversePluginInstallException('清单地址须为 https 链接');
    }
    try {
      if (source.path.toLowerCase().endsWith('.fluxplugin')) {
        final response = await _network.downloadResource(
          source, maxBytes: MetaverseResourceArchive.maxBytes,
        );
        if (response.status != 200) {
          throw MetaversePluginInstallException('下载失败（HTTP ${response.status}）');
        }
        return await importBundle(Stream.value(response.bytes), source: source.toString());
      }
      final Object? json;
      try {
        json = jsonDecode(
          await _network.download(source, maxBytes: maxManifestBytes),
        );
      } on FormatException {
        throw const MetaversePluginInstallException('清单不是合法的 JSON');
      }
      final manifest = MetaversePluginManifest.parse(
        json,
        reservedHosts: reservedHosts,
      );

      if (manifest.isResourcePack) {
        throw const MetaversePluginInstallException('请提供完整的资源插件包地址');
      }
      // 代码文件必须与清单同源：清单路径已限制为相对路径，resolve 不会跨域。
      final ui = await _network.download(
        source.resolve(manifest.uiPath),
        maxBytes: maxUiBytes,
      );
      final script = await _network.download(
        source.resolve(manifest.scriptPath),
        maxBytes: maxScriptBytes,
      );
      validateUi(manifest, ui);
      return MetaversePluginPackage(
        manifest: manifest,
        source: source.toString(),
        code: (ui: ui, script: script),
      );
    } on MetaverseManifestException catch (error) {
      throw MetaversePluginInstallException('清单不合法（$error）');
    } on MetaversePluginCallException catch (error) {
      throw MetaversePluginInstallException(error.message);
    } on FormatException {
      throw const MetaversePluginInstallException('插件文件不是合法的 UTF-8 文本');
    }
  }

  /// 解析界面描述，并确认清单引用的组件都已定义。
  static RemoteWidgetLibrary validateUi(
    MetaversePluginManifest manifest,
    String ui,
  ) {
    if (manifest.isResourcePack) {
      throw const MetaversePluginInstallException('资源插件没有运行界面');
    }
    final RemoteWidgetLibrary library;
    try {
      library = parseLibraryFile(ui.replaceAll('\r\n', '\n'));
    } on ParserException catch (error) {
      throw MetaversePluginInstallException('界面描述解析失败: $error');
    }
    for (final import in library.imports) {
      if (import.name.parts.join('.') != 'fluxdo') {
        throw MetaversePluginInstallException(
          '界面描述只能 import fluxdo，不能 import ${import.name.parts.join('.')}',
        );
      }
    }
    final defined = {for (final widget in library.widgets) widget.name};
    final required = {
      ?manifest.cardWidget,
      for (final page in manifest.pages) page.widget,
      for (final page in manifest.pages) ...[?page.appBarTitle, ?page.appBarActions],
    };
    final missing = required.difference(defined);
    if (missing.isNotEmpty) {
      throw MetaversePluginInstallException('界面描述缺少组件 ${missing.join('、')}');
    }
    return library;
  }
}
