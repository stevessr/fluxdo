import 'dart:typed_data';

import 'package:app_icons/app_icons.dart';
import 'package:common_ui/common_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:stevessr_generator/stevessr_generator.dart';

import '../../../l10n/s.dart';
import '../../../providers/core_providers.dart';
import '../../../providers/theme_provider.dart';
import '../../../services/account_manager.dart';
import '../../../services/toast_service.dart';
import '../../../utils/dialog_utils.dart';
import '../core/metaverse_service.dart';
import '../plugin/metaverse_plugin_installer.dart';
import '../plugin/metaverse_plugin_store.dart';
import '../plugin/providers/metaverse_plugin_providers.dart';
import '../plugin/ui/metaverse_plugin_dialogs.dart';
import 'linux_do_balance_services.dart' show setMetaverseServiceEnabled;
import 'stevessr_generator_card.dart';

/// StevesSR 表情包生成器：随应用内置的官方服务。
///
/// 角色图和差分由独立资源插件提供。生成与图片导出在应用进程内完成，
/// 编辑器入口将导出结果交给当前 composer。
class StevessrGeneratorMetaverseService extends MetaverseService {
  const StevessrGeneratorMetaverseService();

  /// 按账号隔离的服务开关键。
  static const enabledKey = 'stevessr_generator_enabled';
  static const resourcePluginId = 'com.github.stevessr.stickers.resources';
  /// 资源包与生成器源码在插件目录仓按版本发布。
  static const resourceReleaseTag = 'stevessr-generator-v0.1.0';
  static const _resourceUrl =
      'https://github.com/stevessr/fluxdo-plugins/releases/download/'
      '$resourceReleaseTag/stevessr-resources.fluxplugin';
  static bool _preparingResources = false;

  @override
  String get id => 'stevessr_generator';

  @override
  IconData get icon => Symbols.emoji_emotions_rounded;

  @override
  bool get useTertiaryTone => true;

  @override
  String title(BuildContext context) =>
      context.l10n.metaverse_stevessrService;

  @override
  String description(BuildContext context) =>
      context.l10n.metaverse_stevessrDesc;

  @override
  bool isEnabled(ProviderContainer container) =>
      container.read(sharedPreferencesProvider).getBool(_scopedKey(container)) ??
      false;

  static String _scopedKey(ProviderContainer container) {
    final username = container.read(currentUserProvider).value?.username;
    if (username == null || username.isEmpty) return enabledKey;
    return AccountManager.accountScopedKey(enabledKey, username);
  }

  @override
  Future<bool> enable(
    BuildContext context,
    ProviderContainer container,
  ) async {
    await setMetaverseServiceEnabled(container, enabledKey, true);
    return true;
  }

  @override
  Future<void> disable(ProviderContainer container) async {
    await setMetaverseServiceEnabled(container, enabledKey, false);
  }

  @override
  Future<bool> reauthorize(
    BuildContext context,
    ProviderContainer container,
  ) async {
    await setMetaverseServiceEnabled(container, enabledKey, true);
    return true;
  }

  @override
  String enabledMessage() => S.current.metaverse_stevessrEnabled;

  @override
  String reauthorizedMessage() => S.current.metaverse_stevessrEnabled;

  @override
  Widget buildCard(BuildContext context, MetaverseCardHost host) =>
      StevessrGeneratorCard(host: host);

  @override
  Future<void> openPage(
    BuildContext context,
    String page,
    Map<String, Object?> params,
  ) => open(context);

  /// 打开生成器并提供保存和分享操作。
  static Future<void> open(BuildContext context) async {
    final loader = await _assetLoader(context);
    if (loader == null || !context.mounted) return;
    await Navigator.of(context, rootNavigator: true).push<void>(
      InteractionPageRoute(builder: (_) => StevessrGeneratorPage(assetLoader: loader)),
    );
  }

  /// 从编辑器打开生成器并返回插入图片。
  static Future<StevessrExportedImage?> openForInsert(BuildContext context) async {
    final loader = await _assetLoader(context);
    if (loader == null || !context.mounted) return null;
    return Navigator.of(context, rootNavigator: true).push<StevessrExportedImage>(
      InteractionPageRoute(
        builder: (routeContext) => StevessrGeneratorPage(
          assetLoader: loader,
          onInsert: (image) async {
            Navigator.of(routeContext).pop(image);
          },
        ),
      ),
    );
  }

  static Future<Future<Uint8List> Function(String)?> _assetLoader(BuildContext context) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final store = container.read(metaversePluginStoreProvider);
    final resources = await _ensureResources(context, container, store);
    final revision = resources?.codeRevision;
    if (revision == null || !context.mounted) return null;
    final unavailable = context.l10n.metaverse_stevessrResourcesRequired;
    // 一次生成器会话使用同一素材版本，主图与差分在更新过程中也不会混用。
    return (path) async => await store.readResourceAsset(
          resourcePluginId, path, revision: revision,
        ) ?? (throw StateError(unavailable));
  }

  static Future<InstalledMetaversePlugin?> _ensureResources(
    BuildContext context,
    ProviderContainer container,
    MetaversePluginStore store,
  ) async {
    final controller = container.read(metaversePluginsProvider.notifier);
    final installed = controller.byId(resourcePluginId);
    final existing = installed?.manifest.isResourcePack == true ? installed : null;
    if (existing?.enabled == true) return existing;
    if (_preparingResources) return null;
    _preparingResources = true;
    final l = context.l10n;
    try {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(l.metaverse_resourcePlugin),
          content: Text(existing == null ? l.metaverse_stevessrResourcesRequired
              : l.metaverse_stevessrResourcesDisabled),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(l.common_cancel)),
            FilledButton(onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(existing == null ? l.metaverse_stevessrInstallResources : l.common_enable)),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return null;
      if (existing != null) {
        await controller.setEnabled(resourcePluginId, enabled: true);
        return controller.byId(resourcePluginId);
      }
      final installer = MetaversePluginInstaller(
        network: container.read(metaversePluginNetworkProvider),
        reservedHosts: store.reservedHosts,
      );
      final progress = ToastService.showDownload('stevessr-resources.fluxplugin');
      final MetaversePluginPackage package;
      try {
        package = await installer.fetch(_resourceUrl);
      } finally {
        progress.dismiss();
      }
      if (!context.mounted) return null;
      if (!package.manifest.isResourcePack || package.manifest.id != resourcePluginId) {
        throw const MetaversePluginInstallException('StevesSR 资源插件身份不匹配');
      }
      final previous = controller.byId(resourcePluginId);
      final choices = await showMetaversePluginInstallSheet(
        context, package.manifest, isUpdate: previous != null, package: package,
        previous: previous, initialBlocked: controller.reviewPermissions(package),
      );
      if (choices == null || !context.mounted) return null;
      return await controller.install(package, choices: choices);
    } catch (error) {
      if (context.mounted) ToastService.showError(l.metaverse_pluginInstallFailed('$error'));
      return null;
    } finally {
      _preparingResources = false;
    }
  }

  /// 与服务开关同域的只读查询，供没有 ref 的编辑器面板使用。
  static bool isEnabledFor(BuildContext context) {
    final container = ProviderScope.containerOf(context, listen: false);
    return container.read(sharedPreferencesProvider).getBool(
              _scopedKey(container),
            ) ??
            false;
  }
}
