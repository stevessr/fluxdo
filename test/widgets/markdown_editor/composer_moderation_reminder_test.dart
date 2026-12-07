import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/l10n/s.dart';
import 'package:fluxdo/providers/theme_provider.dart';
import 'package:fluxdo/widgets/markdown_editor/composer_moderation_reminder.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('匹配六项规则，标题正文均检查，重复项只显示一次', () {
    expect(
      ComposerModerationReminder.matches(
        title: '补丁 ANY',
        content: '[早报](https://www.zaobao.com/news) '
            'https://x.com/user 点赞 点赞 https://web.archieve.org',
      ),
      ComposerModerationReminder.keywords,
    );
  });

  test('URL 主机匹配忽略大小写、协议和末尾斜杠', () {
    expect(
      ComposerModerationReminder.matches(
        content: 'HTTP://ZAOBAO.COM https://X.COM/。',
      ),
      ['https://www.zaobao.com/', 'https://x.com'],
    );
  });

  test('不误判英文单词片段、其他主机或 URL 用户信息', () {
    expect(
      ComposerModerationReminder.matches(
        content: 'many company anything https://x.com.example.org '
            'https://notx.com https://x.com@other.org',
      ),
      isEmpty,
    );
  });

  for (final confirm in [false, true]) {
    testWidgets('命中后按用户选择返回 $confirm', (tester) async {
      SharedPreferences.setMockInitialValues(const {});
      final prefs = await SharedPreferences.getInstance();
      late BuildContext ctx;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
          child: TranslationProvider(
            child: MaterialApp(
              localizationsDelegates: GlobalMaterialLocalizations.delegates,
              supportedLocales: AppLocaleUtils.supportedLocales,
              home: Builder(
                builder: (context) {
                  ctx = context;
                  return const Scaffold(body: SizedBox());
                },
              ),
            ),
          ),
        ),
      );
      expect(
        await confirmComposerModerationReminder(ctx, content: '普通回复'),
        isTrue,
      );
      final result = confirmComposerModerationReminder(ctx, content: '点赞');
      await tester.pumpAndSettle();
      expect(find.textContaining('点赞'), findsOneWidget);
      await tester.tap(
        confirm ? find.byType(FilledButton) : find.byType(TextButton),
      );
      await tester.pumpAndSettle();
      expect(await result, confirm);
    });
  }
}
