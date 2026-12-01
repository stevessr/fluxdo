import 'package:app_icons/app_icons.dart';
import 'package:common_ui/common_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:stevessr_generator/stevessr_generator.dart';

import '../../../l10n/s.dart';
import '../../../providers/core_providers.dart';
import '../../../providers/theme_provider.dart';
import '../../../services/account_manager.dart';
import '../core/metaverse_service.dart';
import 'linux_do_balance_services.dart' show setMetaverseServiceEnabled;
import 'stevessr_generator_card.dart';

/// StevesSR 表情包生成器：随应用内置的官方服务。
///
/// 生成、合成与导出都在应用进程内完成，不再依赖外部插件 APK 的
/// Intent / MethodChannel 契约，也没有跨 APK 的临时 URI 授权和
/// 12 MiB 文件交接上限。编辑器表情面板在服务开启后直接打开本页，
/// 产物交给当前 composer。
class StevessrGeneratorMetaverseService extends MetaverseService {
  const StevessrGeneratorMetaverseService();

  /// 按账号隔离的服务开关键。
  static const enabledKey = 'stevessr_generator_enabled';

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

  /// 打开生成器：只提供保存/分享，不接管插入。
  static Future<void> open(BuildContext context) async {
    await Navigator.of(context, rootNavigator: true).push<void>(
      InteractionPageRoute(builder: (_) => const StevessrGeneratorPage()),
    );
  }

  /// 从编辑器打开生成器，产物以插入图片的形式返回；取消返回 null。
  static Future<StevessrExportedImage?> openForInsert(BuildContext context) =>
      Navigator.of(context, rootNavigator: true).push<StevessrExportedImage>(
        InteractionPageRoute(
          builder: (routeContext) => StevessrGeneratorPage(
            onInsert: (image) async {
              Navigator.of(routeContext).pop(image);
            },
          ),
        ),
      );

  /// 与服务开关同域的只读查询，供没有 ref 的编辑器面板使用。
  static bool isEnabledFor(BuildContext context) {
    final container = ProviderScope.containerOf(context, listen: false);
    return container.read(sharedPreferencesProvider).getBool(
              _scopedKey(container),
            ) ??
            false;
  }
}
