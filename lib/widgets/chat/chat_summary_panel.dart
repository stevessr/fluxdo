import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:common_ui/common_ui.dart';
import 'package:flutter/services.dart';
import 'package:markdown/markdown.dart' as md;

import '../../services/discourse/discourse_service.dart';
import '../../utils/fluxdo_render_callbacks.dart';

/// Discourse AI summary panel, displayed above the channel's messages.
class ChatSummaryPanel extends StatefulWidget {
  const ChatSummaryPanel({
    super.key,
    required this.loadSummary,
    required this.channelId,
    required this.onClose,
    this.lastVisitMessageId,
  });

  final Stream<ChatSummaryUpdate> Function(
    int channelId, {
    int? sinceHours,
    int? afterMessageId,
  }) loadSummary;
  final int channelId;
  final VoidCallback onClose;
  final int? lastVisitMessageId;

  @override
  State<ChatSummaryPanel> createState() => _ChatSummaryPanelState();
}

class _ChatSummaryPanelState extends State<ChatSummaryPanel> {
  static const _hours = [1, 3, 6, 12, 24, 72, 168];
  // Zero denotes the captured last-visit message, not a zero-hour request.
  final _cache = <int, ChatSummaryUpdate>{};
  StreamSubscription<ChatSummaryUpdate>? _subscription;
  int _generation = 0;
  late int _scope;
  bool _loading = true;
  bool _lastVisitUnavailable = false;
  ChatSummaryUpdate? _result;
  Object? _error;

  bool get _hasLastVisit =>
      (widget.lastVisitMessageId ?? 0) > 0 && !_lastVisitUnavailable;

  @override
  void initState() {
    super.initState();
    _scope = _hasLastVisit ? 0 : 24;
    _request(_scope, autoFallback: _scope == 0);
  }

  @override
  void dispose() {
    _generation++;
    unawaited(_subscription?.cancel());
    super.dispose();
  }

  String _label(int hours) => switch (hours) {
    0 => '自上次访问以来',
    72 => '最近 3 天',
    168 => '最近 7 天',
    _ => '最近 $hours 小时',
  };

  void _request(int scope, {bool autoFallback = false}) {
    final generation = ++_generation;
    unawaited(_subscription?.cancel());
    _subscription = null;
    final cached = _cache[scope];
    setState(() {
      _scope = scope;
      _result = cached;
      _loading = cached == null;
      _error = null;
    });
    if (cached != null) return;

    _subscription = widget
        .loadSummary(
          widget.channelId,
          sinceHours: scope == 0 ? null : scope,
          afterMessageId: scope == 0 ? widget.lastVisitMessageId : null,
        )
        .listen(
          (update) {
            if (!mounted || generation != _generation) return;
            if (update.done && update.empty && autoFallback) {
              _lastVisitUnavailable = true;
              _request(24);
              return;
            }
            if (update.done) _cache[scope] = update;
            setState(() {
              _result = update;
              _loading = !update.done;
            });
          },
          onError: (Object error, StackTrace stack) {
            if (!mounted || generation != _generation) return;
            setState(() {
              _error = error;
              _loading = false;
            });
          },
          onDone: () {
            if (!mounted || generation != _generation || !_loading) return;
            setState(() {
              _error = StateError('AI 总结连接已结束，请重试');
              _loading = false;
            });
          },
        );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final result = _result;
    final error = _error;
    return Card(
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.auto_awesome, color: context.emphasis.accent),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('AI 总结', style: theme.textTheme.titleMedium),
                ),
                PopupMenuButton<int>(
                  tooltip: '总结时间范围',
                  onSelected: (value) {
                    if (value != _scope || _error != null) _request(value);
                  },
                  itemBuilder: (_) => [
                    for (final scope in [if (_hasLastVisit) 0, ..._hours])
                      PopupMenuItem<int>(
                        value: scope,
                        child: Row(
                          children: [
                            Expanded(child: Text(_label(scope))),
                            if (scope == _scope) const Icon(Icons.check),
                          ],
                        ),
                      ),
                  ],
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_label(_scope)),
                      const Icon(Icons.arrow_drop_down),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭 AI 总结',
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            if (_loading) const LinearProgressIndicator(),
            const SizedBox(height: 8),
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (error != null) ...[
                      Text(
                        error is StateError
                            ? error.message.toString()
                            : error.toString(),
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                      TextButton(
                        onPressed: () => _request(_scope),
                        child: const Text('重试'),
                      ),
                    ] else if (result == null)
                      const Text('正在生成 AI 总结…')
                    else if (result.empty)
                      Text(
                        result.summary.isEmpty ? '此时间范围内没有消息' : result.summary,
                      )
                    else ...[
                      FluxdoRenderCallbacks.generic(
                        heroTagNamespace: 'chat_summary_${widget.channelId}',
                      ).render(
                        cookedHtml: md.markdownToHtml(
                          result.summary.replaceAll('<', '&lt;'),
                          extensionSet: md.ExtensionSet.gitHubFlavored,
                        ),
                        baseTextStyle: theme.textTheme.bodyMedium,
                        selectionEnabled: true,
                        compact: true,
                        trimTopMargin: true,
                        trimBottomMargin: true,
                      ),
                      if (result.algorithm?.isNotEmpty == true) ...[
                        const SizedBox(height: 8),
                        Text(
                          '由 ${result.algorithm} 生成',
                          style: theme.textTheme.bodySmall,
                        ),
                      ],
                      if (result.done)
                        TextButton.icon(
                          onPressed: () => Clipboard.setData(
                            ClipboardData(text: result.summary),
                          ),
                          icon: const Icon(Icons.copy_rounded),
                          label: const Text('复制总结'),
                        ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
