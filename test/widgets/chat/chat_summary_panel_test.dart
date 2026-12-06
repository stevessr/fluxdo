import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fluxdo/services/discourse/discourse_service.dart';
import 'package:fluxdo/widgets/chat/chat_summary_panel.dart';

void main() {
  const empty = (
    summary: '没有消息',
    algorithm: null,
    empty: true,
    done: true,
  );

  testWidgets('defaults to 24 hours without a visit marker', (tester) async {
    final scopes = <(int?, int?)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatSummaryPanel(
            channelId: 42,
            loadSummary: (id, {sinceHours, afterMessageId}) {
              expect(id, 42);
              scopes.add((sinceHours, afterMessageId));
              return Stream<ChatSummaryUpdate>.value(empty);
            },
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(scopes, [(24, null)]);
    expect(find.text('没有消息'), findsOneWidget);
    expect(find.text('最近 24 小时'), findsOneWidget);
  });

  testWidgets('empty last visit falls back to 24 hours', (tester) async {
    final scopes = <(int?, int?)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatSummaryPanel(
            channelId: 42,
            lastVisitMessageId: 99,
            loadSummary: (id, {sinceHours, afterMessageId}) {
              scopes.add((sinceHours, afterMessageId));
              return Stream<ChatSummaryUpdate>.value(empty);
            },
            onClose: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(scopes, [(null, 99), (24, null)]);
    expect(find.text('最近 24 小时'), findsOneWidget);
  });

  testWidgets('closing a panel cancels the in-flight stream', (tester) async {
    var canceled = false;
    final controller = StreamController<ChatSummaryUpdate>(
      onCancel: () => canceled = true,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ChatSummaryPanel(
            channelId: 42,
            loadSummary: (id, {sinceHours, afterMessageId}) => controller.stream,
            onClose: () {},
          ),
        ),
      ),
    );
    expect(find.text('正在生成 AI 总结…'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    expect(canceled, isTrue);
    await controller.close();
  });
}
