import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 仍在使用官方 material / cupertino 包的存量文件。
///
/// 这些页面由应用根层的兼容桥承接旧主题与本地化，迁移到 material_ui /
/// cupertino_ui 时把对应条目删掉。基线只减不增：新增文件必须走独立 UI 包，
/// 存量文件也不允许再多加一处直接 import。
const legacyUiImportBudget = <String, int>{
  'lib/pages/chat/chat_create_channel_sheet.dart': 1,
  'lib/pages/chat/chat_thread_list_sheet.dart': 1,
  'lib/pages/custom_settings_page.dart': 1,
  'lib/pages/mini_app_runtime_page.dart': 1,
  'lib/pages/network_settings_page/widgets/custom_hosts_card.dart': 1,
  'lib/pages/qr_login_display_page.dart': 1,
  'lib/pages/reaction_notification_target_page.dart': 1,
  'lib/settings/definitions/account_quick_switcher_appearance_defs.dart': 1,
  'lib/widgets/chat/chat_keyboard_viewport.dart': 1,
  'lib/widgets/chat/chat_message_flag_sheet.dart': 1,
  'lib/widgets/chat/online_status_avatar.dart': 1,
  'lib/widgets/markdown_editor/color_insert_dialog.dart': 1,
  'lib/widgets/settings/shared_cache_management_section.dart': 1,
  'lib/widgets/topic/add_to_board_sheet.dart': 1,
  'lib/widgets/topic/topic_personal_pin_button.dart': 1,
  'lib/widgets/user/account_switch_loading.dart': 1,
  'lib/widgets/user/radial_account_quick_switcher.dart': 1,
  'lib/widgets/user/user_portfolio_tab.dart': 1,
};

void main() {
  test('应用使用独立 UI 包，避免新旧主题与组件类型混用', () {
    final legacyUiImport = RegExp(
      r'''(?:import|export)\s+['"]package:(?:flutter/(?:material|cupertino)\.dart|flutter_localizations/flutter_localizations\.dart)['"]''',
    );
    final workspacePackage = RegExp(
      r'^resolution:\s*workspace\s*$',
      multiLine: true,
    );
    final roots = [
      Directory('lib'),
      for (final package
          in Directory('packages').listSync().whereType<Directory>())
        if (File(package.path + '/pubspec.yaml').existsSync() &&
            workspacePackage.hasMatch(
              File(package.path + '/pubspec.yaml').readAsStringSync(),
            ) &&
            Directory(package.path + '/lib').existsSync())
          Directory(package.path + '/lib'),
    ];
    final hits = <String, List<String>>{};
    for (final file in roots.expand(
      (root) => root.listSync(recursive: true).whereType<File>(),
    )) {
      if (!file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync();
      final path = file.path.replaceAll(r'\', '/');
      for (final match in legacyUiImport.allMatches(source)) {
        final line =
            '\n'.allMatches(source.substring(0, match.start)).length + 1;
        hits.putIfAbsent(path, () => <String>[]).add(path + ':' + line.toString());
      }
    }
    final unexpected = <String>[];
    for (final entry in hits.entries) {
      final allowed = legacyUiImportBudget[entry.key] ?? 0;
      if (entry.value.length > allowed) {
        unexpected.addAll(entry.value.skip(allowed));
      }
    }
    expect(
      unexpected,
      isEmpty,
      reason:
          '使用 material_ui / cupertino_ui；本地化委托使用 '
          'GlobalMaterialLocalizations.delegates。第三方旧组件由应用根层兼容桥承接。',
    );
    final stale = legacyUiImportBudget.keys
        .where((path) => !hits.containsKey(path))
        .toList();
    expect(
      stale,
      isEmpty,
      reason:
          '这些文件已不再直接 import flutter/material.dart，请从 '
          'legacyUiImportBudget 中删除，保持基线只降不升：\n' +
          stale.join('\n'),
    );
  });
}
