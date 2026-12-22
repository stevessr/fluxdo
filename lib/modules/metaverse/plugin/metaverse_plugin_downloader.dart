import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../models/download_item.dart';
import '../../../providers/download_provider.dart';
import '../../../services/download_service.dart';
import 'metaverse_plugin_installer.dart';
import 'metaverse_plugin_network.dart';
import 'metaverse_resource_archive.dart';
import 'providers/metaverse_plugin_providers.dart';

/// 把插件包下载委托给下载列表：条目可见、可取消、失败后可续传。
class MetaversePluginDownloader {
  MetaversePluginDownloader({
    required this.network,
    required this.reservedHosts,
    required this.downloads,
  });

  final MetaversePluginNetwork network;
  final List<String> reservedHosts;
  final DownloadNotifier downloads;

  MetaversePluginInstaller _installer() =>
      MetaversePluginInstaller(network: network, reservedHosts: reservedHosts);

  /// 从清单或完整插件包地址安装；.fluxplugin 走下载列表并可断点续传。
  Future<MetaversePluginPackage> fetch(
    String manifestUrl, {
    String? expectedDigest,
  }) async {
    final uri = Uri.tryParse(manifestUrl.trim());
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      throw const MetaversePluginInstallException('清单地址须为 https 链接');
    }
    if (!uri.path.toLowerCase().endsWith('.fluxplugin')) {
      return _installer().fetch(manifestUrl);
    }
    final result = await downloadBundle(
      uri: uri,
      source: uri.toString(),
      fileName: packageFileName(uri.toString(), fallback: 'plugin.fluxplugin'),
      maxBytes: MetaverseResourceArchive.maxBytes,
      expectedDigest: expectedDigest,
    );
    return result.package;
  }

  /// 下载并校验一个插件包，同时返回原始字节供自动更新库持久化。
  Future<({MetaversePluginPackage package, Uint8List bytes})> downloadBundle({
    required Uri uri,
    required String source,
    required String fileName,
    required int maxBytes,
    String? expectedDigest,
    bool Function(MetaversePluginPackage package)? accept,
    String rejectMessage = '插件包与市场记录不匹配',
  }) async {
    final item = await downloads.downloadResumable(
      url: uri.toString(),
      fileName: fileName,
      transport: DownloadTransport.plugin,
      expectedSha256: expectedDigest,
      maxBytes: maxBytes,
    );
    if (item == null || item.status != DownloadItemStatus.completed) {
      throw const MetaversePluginInstallException('插件下载失败');
    }
    final file = File(item.savePath);
    if (!await file.exists()) {
      downloads.removeById(item.id);
      throw const MetaversePluginInstallException('插件文件不存在');
    }
    try {
      final package = await _installer().importBundle(
        file.openRead(),
        source: source,
        expectedDigest: expectedDigest,
      );
      if (accept != null && !accept(package)) {
        downloads.removeById(item.id);
        throw MetaversePluginInstallException(rejectMessage);
      }
      final bytes = package.resourceArchive?.bytes ?? await file.readAsBytes();
      return (package: package, bytes: bytes);
    } on Object {
      // 留下无法安装的包会让后续重试反复命中同一坏文件。
      downloads.removeById(item.id);
      rethrow;
    }
  }

  static String packageFileName(String url, {required String fallback}) {
    try {
      final uri = Uri.parse(url);
      final last = uri.pathSegments.isEmpty
          ? ''
          : Uri.decodeComponent(uri.pathSegments.last);
      if (last.toLowerCase().endsWith('.fluxplugin')) {
        final safe = DownloadService.sanitizeFileName(last);
        if (safe != null) return safe;
      }
    } catch (_) {}
    final safe = DownloadService.sanitizeFileName(fallback);
    return safe ?? 'plugin.fluxplugin';
  }
}

final metaversePluginDownloaderProvider = Provider<MetaversePluginDownloader>(
  (ref) => MetaversePluginDownloader(
    network: ref.watch(metaversePluginNetworkProvider),
    reservedHosts: ref.read(metaversePluginStoreProvider).reservedHosts,
    downloads: ref.read(downloadProvider.notifier),
  ),
);
