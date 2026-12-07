import 'package:material_ui/material_ui.dart';

import '../../l10n/s.dart';
import '../../utils/dialog_utils.dart';

/// 本地提示规则：不代表服务器的完整审核策略。
abstract final class ComposerModerationReminder {
  static const keywords = [
    'https://www.zaobao.com/',
    'https://x.com',
    '补丁',
    '点赞',
    'any',
    'https://web.archieve.org',
  ];

  static final _url = RegExp(
    r'''https?://[^\s<>()\[\]"']+''',
    caseSensitive: false,
  );
  static final _trailingPunctuation = RegExp(r'[.,;!?，。；！？、]+$');
  static final _any = RegExp(r'\bany\b', caseSensitive: false);

  static List<String> matches({String title = '', required String content}) {
    final text = '$title\n$content';
    final hosts = _url
        .allMatches(text)
        .map(
          (match) => Uri.tryParse(
            match.group(0)!.replaceFirst(_trailingPunctuation, ''),
          )?.host.toLowerCase(),
        )
        .toSet();
    return [
      if (hosts.contains('www.zaobao.com') || hosts.contains('zaobao.com'))
        keywords[0],
      if (hosts.contains('x.com')) keywords[1],
      if (text.contains(keywords[2])) keywords[2],
      if (text.contains(keywords[3])) keywords[3],
      if (_any.hasMatch(text)) keywords[4],
      if (hosts.contains('web.archieve.org')) keywords[5],
    ];
  }
}

/// 命中时仅提醒，取消不发送；确认后继续原有提交及服务端审核流程。
Future<bool> confirmComposerModerationReminder(
  BuildContext context, {
  String title = '',
  required String content,
}) async {
  final matches = ComposerModerationReminder.matches(
    title: title,
    content: content,
  );
  if (matches.isEmpty) return true;

  return await showAppDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(dialogContext.l10n.createTopic_moderationReminderTitle),
          content: Text([
            dialogContext.l10n.createTopic_moderationReminderMessage,
            '',
            ...matches,
          ].join('\n')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(dialogContext.l10n.createTopic_continueEditing),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(dialogContext.l10n.createTopic_moderationReminderSend),
            ),
          ],
        ),
      ) ??
      false;
}
