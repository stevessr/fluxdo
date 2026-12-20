import 'package:common_ui/common_ui.dart';
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:app_icons/app_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_riverpod/legacy.dart';

import '../models/topic.dart';
import '../navigation/nav_action_bus.dart';
import '../providers/core_providers.dart';
import '../providers/message_bus/pm_tracking_providers.dart';
import '../providers/selected_topic_provider.dart';
import '../providers/user_content_providers.dart';
import '../providers/preferences_provider.dart';
import '../providers/shortcut_provider.dart';
import '../utils/load_more_coordinator.dart';
import '../widgets/common/paged_list_footer.dart';
import '../widgets/layout/bottom_nav_clearance.dart';
import '../widgets/layout/master_detail_layout.dart';
import '../widgets/layout/pico_parallel_tabs.dart';
import '../widgets/layout/pane_projection_back_scope.dart';
import '../widgets/topic/topic_card_prewarmer.dart';
import '../widgets/topic/topic_item_builder.dart';
import '../widgets/topic/topic_list_skeleton.dart';
import '../widgets/post/reply_sheet.dart';
import '../widgets/common/error_view.dart';
import '../widgets/desktop_refresh_indicator.dart';
import '../l10n/s.dart';
import 'topic_detail_page/topic_detail_page.dart';
import 'topics_screen.dart' show PaneContentWidget;
import '../theme/app_colors.dart';

/// 内部 tab 动作：外层根据当前激活 filter 派发给对应子 widget。
/// 用 nonce 让连续同类事件也能触发 Riverpod 监听。
enum _PmTabAction { scrollToTop, refresh }

class _PmTabEvent {
  final _PmTabAction action;
  final int nonce;
  const _PmTabEvent(this.action, this.nonce);
}

final _pmTabEventNonceProvider = StateProvider<int>((ref) => 0);

final _pmTabEventProvider =
    StateProvider.family<_PmTabEvent?, PrivateMessageFilter>(
      (ref, filter) => null,
    );

/// 私信列表页面
class PrivateMessagesPage extends ConsumerStatefulWidget {
  const PrivateMessagesPage({super.key, this.isActive = true});

  /// 是否为当前活跃的 tab（嵌入底栏时用于决定是否响应 NavActionBus）
  final bool isActive;

  @override
  ConsumerState<PrivateMessagesPage> createState() =>
      _PrivateMessagesPageState();
}

class _PrivateMessagesPageState extends ConsumerState<PrivateMessagesPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  int _activeTabIndex = 0;
  bool _selectionMode = false;
  bool _isArchivingSelection = false;
  Set<int> _selectedTopicIds = <int>{};

  /// 桌面 ESC 两段式:右栏/投影开着→分发落 detail scope(关右栏);空态→
  /// 注册 maybePop。底栏 tab 形态是首路由,maybePop 为 no-op。
  late final PaneHostEscBinding _escBinding = PaneHostEscBinding(
    ref: ref,
    enabled: () => widget.isActive,
  );

  /// 平行视界第 [index] 层格(0=栈底):胶片带模型,每层一格恒驻,
  /// 压栈=倒二格滑去左栏当预览(State 全保),退栈=滑回。
  Widget _buildPaneCell(
    SelectedTopicState selectedMessage,
    SelectedTopicProvider stackProvider,
    int index,
  ) {
    final entry = selectedMessage.stack[index];
    final isTop = index == selectedMessage.stack.length - 1;
    final key = entry.kind == PaneKind.topic
        ? ValueKey('pm_pane_${entry.topicId}_${entry.instanceId ?? ''}')
        : ValueKey('pm_pane_${entry.kind}_${entry.username}');
    return KeyedSubtree(
      key: key,
      child: PaneContentWidget(
        entry: entry,
        stackProvider: stackProvider,
        parentActive: widget.isActive,
        truncateOnPush: !isTop,
        // 基础层也给 clear：ESC/返回按钮清空右栏回到空态，与
        // search/seeking 一致（平行视界 ESC 统一）。回调内重读
        // provider，不闭包捕获 build 时的快照。
        onBack: () {
          final notifier = ref.read(stackProvider.notifier);
          if (ref.read(stackProvider).isStacked) {
            notifier.pop();
          } else {
            notifier.clear();
          }
        },
      ),
    );
  }

  static const _filters = [
    PrivateMessageFilter.inbox,
    PrivateMessageFilter.sent,
    PrivateMessageFilter.archive,
  ];

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: _filters.length, vsync: this);
    _tabController.addListener(_handleTabChanged);
  }

  @override
  void dispose() {
    _tabController.removeListener(_handleTabChanged);
    _escBinding.dispose();
    _tabController.dispose();
    super.dispose();
  }

  void _handleTabChanged() {
    final nextIndex = _tabController.index;
    if (_activeTabIndex == nextIndex) return;
    setState(() {
      _activeTabIndex = nextIndex;
      _selectionMode = false;
      _isArchivingSelection = false;
      _selectedTopicIds = <int>{};
    });
  }

  AsyncValue<List<Topic>> _watchMessagesFor(PrivateMessageFilter filter) {
    return switch (filter) {
      PrivateMessageFilter.inbox => ref.watch(pmInboxProvider),
      PrivateMessageFilter.sent => ref.watch(pmSentProvider),
      PrivateMessageFilter.archive => ref.watch(pmArchiveProvider),
    };
  }

  void _enterSelectionMode() {
    ref.read(selectedMessageProvider.notifier).clear();
    setState(() {
      _selectionMode = true;
      _selectedTopicIds = <int>{};
    });
  }

  void _exitSelectionMode() {
    if (_isArchivingSelection) return;
    setState(() {
      _selectionMode = false;
      _selectedTopicIds = <int>{};
    });
  }

  void _toggleSelection(int topicId) {
    if (!_selectionMode || _isArchivingSelection) return;
    setState(() {
      final next = Set<int>.of(_selectedTopicIds);
      if (!next.add(topicId)) {
        next.remove(topicId);
      }
      _selectedTopicIds = next;
    });
  }

  void _toggleSelectAll(List<Topic> topics) {
    if (_isArchivingSelection) return;
    final allIds = topics.map((topic) => topic.id).toSet();
    setState(() {
      final allSelected =
          allIds.isNotEmpty &&
          _selectedTopicIds.length == allIds.length &&
          _selectedTopicIds.containsAll(allIds);
      _selectedTopicIds = allSelected ? <int>{} : allIds;
    });
  }

  Future<void> _ignoreRefreshFailure(Future<void> refresh) async {
    try {
      await refresh;
    } catch (_) {
      // 归档本身已经成功时，列表刷新失败不应把成功项重新判成归档失败。
    }
  }

  Future<void> _refreshPrivateMessageLists() async {
    await Future.wait<void>([
      _ignoreRefreshFailure(ref.read(pmInboxProvider.notifier).refresh()),
      _ignoreRefreshFailure(ref.read(pmSentProvider.notifier).refresh()),
      _ignoreRefreshFailure(ref.read(pmArchiveProvider.notifier).refresh()),
    ]);
  }

  Future<void> _archiveSelectedMessages(PrivateMessageFilter filter) async {
    if (filter == PrivateMessageFilter.archive ||
        _selectedTopicIds.isEmpty ||
        _isArchivingSelection) {
      return;
    }

    final selectedIds = List<int>.of(_selectedTopicIds);
    final failedIds = <int>{};
    Object? firstError;

    setState(() => _isArchivingSelection = true);

    final service = ref.read(discourseServiceProvider);
    for (final topicId in selectedIds) {
      try {
        await service.archivePrivateMessage(topicId);
      } catch (error) {
        failedIds.add(topicId);
        firstError ??= error;
      }
    }

    if (!mounted) return;
    await _refreshPrivateMessageLists();
    if (!mounted) return;

    setState(() {
      _isArchivingSelection = false;
      _selectedTopicIds = failedIds;
      _selectionMode = failedIds.isNotEmpty;
    });

    if (firstError != null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(firstError.toString())));
    }
  }

  bool _onScrollNotification(ScrollNotification n) {
    if (n.metrics.axis != Axis.vertical) return false;
    final raw = n.metrics.pixels;
    final progress = raw < 0 ? 0.0 : raw;
    final current = ref.read(navScrollProgressProvider(NavEntryIds.messages));
    final atZero = progress == 0 && current != 0;
    final crossed =
        (progress >= navScrollIconThreshold) !=
        (current >= navScrollIconThreshold);
    if (!atZero && !crossed && (progress - current).abs() < 4.0) return false;
    ref.read(navScrollProgressProvider(NavEntryIds.messages).notifier).state =
        progress;
    return false;
  }

  /// 新建私信：收件人在编辑器内搜索选择（用户或可发私信的群组）。
  Future<void> _composeNewMessage() async {
    final created = await showReplySheet(
      context: context,
      composePrivateMessage: true,
    );
    if (!mounted || created == null) return;
    // 新私信会同时进「收件箱」与「已发送」，两个都刷新
    ref.read(pmInboxProvider.notifier).refresh();
    ref.read(pmSentProvider.notifier).refresh();
  }

  @override
  Widget build(BuildContext context) {
    // 底栏派发的快捷动作：查询当前激活 tab 的 filter，转发到对应子 widget。
    ref.listen(navActionBusProvider, (_, event) {
      if (event == null) return;
      if (event.targetId != NavEntryIds.messages) return;
      if (!widget.isActive) return;
      final filter = _filters[_tabController.index];
      final nextNonce = ref.read(_pmTabEventNonceProvider) + 1;
      ref.read(_pmTabEventNonceProvider.notifier).state = nextNonce;
      final tabAction = event.action == NavAction.scrollToTop
          ? _PmTabAction.scrollToTop
          : _PmTabAction.refresh;
      ref.read(_pmTabEventProvider(filter).notifier).state = _PmTabEvent(
        tabAction,
        nextNonce,
      );
    });

    final activeFilter = _filters[_activeTabIndex];
    final activeTopics =
        _watchMessagesFor(activeFilter).value ?? const <Topic>[];
    final canSelect =
        activeFilter != PrivateMessageFilter.archive && activeTopics.isNotEmpty;
    final materialL10n = MaterialLocalizations.of(context);

    final listScaffold = NotificationListener<ScrollNotification>(
      onNotification: _onScrollNotification,
      child: Scaffold(
        appBar: AppBar(
          leading: _selectionMode
              ? IconButton(
                  onPressed: _isArchivingSelection ? null : _exitSelectionMode,
                  tooltip: materialL10n.closeButtonTooltip,
                  icon: const Icon(Icons.close_rounded),
                )
              : null,
          title: Text(
            _selectionMode
                ? '${_selectedTopicIds.length} · ${context.l10n.privateMessages_title}'
                : context.l10n.privateMessages_title,
          ),
          actions: [
            if (_selectionMode) ...[
              IconButton(
                onPressed: _isArchivingSelection
                    ? null
                    : () => _toggleSelectAll(activeTopics),
                tooltip: materialL10n.selectAllButtonLabel,
                icon: const Icon(Icons.select_all_rounded),
              ),
              IconButton(
                onPressed: _selectedTopicIds.isEmpty || _isArchivingSelection
                    ? null
                    : () => _archiveSelectedMessages(activeFilter),
                tooltip: context.l10n.privateMessages_archive,
                icon: _isArchivingSelection
                    ? const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.archive_outlined),
              ),
            ] else if (canSelect)
              IconButton(
                onPressed: _enterSelectionMode,
                tooltip: materialL10n.selectAllButtonLabel,
                icon: const Icon(Icons.checklist_rounded),
              ),
          ],
          bottom: _selectionMode
              ? null
              : TabBar(
                  controller: _tabController,
                  tabs: [
                    Tab(text: context.l10n.privateMessages_inbox),
                    Tab(text: context.l10n.privateMessages_sent),
                    Tab(text: context.l10n.privateMessages_archive),
                  ],
                ),
        ),
        body: DirectionalTabBarView(
          controller: _tabController,
          physics: _selectionMode ? const NeverScrollableScrollPhysics() : null,
          children: [
            for (final filter in _filters)
              _PrivateMessageTabView(
                filter: filter,
                selectionMode: _selectionMode && filter == activeFilter,
                selectedTopicIds: filter == activeFilter
                    ? _selectedTopicIds
                    : const <int>{},
                onToggleSelection: _toggleSelection,
              ),
          ],
        ),
        // 新建私信：此前只能从某个用户的头像菜单发起，对方没在可见处
        // 发过言就完全没有路径。对齐 Discourse 网页版私信列表的入口。
        // 选择模式下隐藏 FAB；其余情况沿用上游的底部导航避让包裹。
        floatingActionButton: _selectionMode
            ? null
            : BottomNavClearance(
                mediaQuery: MediaQuery.of(context),
                child: FloatingActionButton(
                  heroTag: 'composePm',
                  onPressed: _composeNewMessage,
                  tooltip: context.l10n.pm_newTitle,
                  child: const Icon(Icons.edit_rounded),
                ),
              ),
      ),
    );

    // 平行视界：宽屏双栏下私信列表跟话题列表一样，走独立的
    // selectedMessageProvider 导航栈;窄屏栈非空时详情在本页体内全宽
    // 投影(栈是唯一真相,不 push 合成路由,宽窄切换 State 原地保留)。
    final sharedTabs = ref.watch(selectedTopicProvider);
    final selectedMessage = ref.watch(selectedMessageProvider);
    // The home screen is the sole host for shared topic widgets. Keeping it
    // mounted offstage preserves scroll/controllers while switching bottom
    // destinations, and prevents duplicate detail subscriptions.
    _escBinding.sync(context, paneOpen: selectedMessage.hasSelection);
    return PaneProjectionBackScope(
      stackProvider: selectedMessageProvider,
      isActive: widget.isActive,
      child: Column(
        children: [
          PicoParallelTabs(
            selected: sharedTabs.tabMode ? sharedTabs : selectedMessage,
            onActivate: (index) {
              if (ref.read(selectedTopicProvider).tabMode) {
                ref.read(selectedTopicProvider.notifier).activateTab(index);
                ref.requestNavDestination(NavEntryIds.home);
              } else {
                ref.read(selectedMessageProvider.notifier).activateTab(index);
              }
            },
            onClose: (index) {
              if (ref.read(selectedTopicProvider).tabMode) {
                ref.read(selectedTopicProvider.notifier).closeTab(index);
              } else {
                ref.read(selectedMessageProvider.notifier).closeTab(index);
              }
            },
            onCloseOthers: (index) {
              if (ref.read(selectedTopicProvider).tabMode) {
                ref.read(selectedTopicProvider.notifier).closeOtherTabs(index);
              } else {
                ref.read(selectedMessageProvider.notifier).closeOtherTabs(index);
              }
            },
            onCloseAll: () {
              if (ref.read(selectedTopicProvider).tabMode) {
                ref.read(selectedTopicProvider.notifier).closeAllTabs();
              } else {
                ref.read(selectedMessageProvider.notifier).closeAllTabs();
              }
            },
          ),
          Expanded(
            child: MasterDetailLayout(
              maxMasterRatio: selectedMessage.isStacked
                  ? 0.8
                  : MasterDetailLayout.defaultMaxMasterRatio,
              preferredMasterRatio: selectedMessage.isStacked ? 0.5 : 0.25,
              projectDetailWhenNarrow: true,
              pinMaster: false,
              master: listScaffold,
              panes: [
                for (var i = 0; i < selectedMessage.stack.length; i++)
                  _buildPaneCell(
                    selectedMessage,
                    selectedMessageProvider,
                    i,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 单个 Tab 的私信列表视图
class _PrivateMessageTabView extends ConsumerStatefulWidget {
  final PrivateMessageFilter filter;
  final bool selectionMode;
  final Set<int> selectedTopicIds;
  final ValueChanged<int> onToggleSelection;

  const _PrivateMessageTabView({
    required this.filter,
    required this.selectionMode,
    required this.selectedTopicIds,
    required this.onToggleSelection,
  });

  @override
  ConsumerState<_PrivateMessageTabView> createState() =>
      _PrivateMessageTabViewState();
}

class _PrivateMessageTabViewState extends ConsumerState<_PrivateMessageTabView>
    with AutomaticKeepAliveClientMixin {
  final ScrollController _scrollController = ScrollController();
  final LoadMoreCoordinator _loadMoreCoordinator = LoadMoreCoordinator();

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  /// 获取当前 tab 对应的数据和 notifier
  (AsyncValue<List<Topic>>, PrivateMessagesNotifier) _watchMessages() {
    return switch (widget.filter) {
      PrivateMessageFilter.inbox => (
        ref.watch(pmInboxProvider),
        ref.watch(pmInboxProvider.notifier),
      ),
      PrivateMessageFilter.sent => (
        ref.watch(pmSentProvider),
        ref.watch(pmSentProvider.notifier),
      ),
      PrivateMessageFilter.archive => (
        ref.watch(pmArchiveProvider),
        ref.watch(pmArchiveProvider.notifier),
      ),
    };
  }

  PrivateMessagesNotifier _readNotifier() {
    return switch (widget.filter) {
      PrivateMessageFilter.inbox => ref.read(pmInboxProvider.notifier),
      PrivateMessageFilter.sent => ref.read(pmSentProvider.notifier),
      PrivateMessageFilter.archive => ref.read(pmArchiveProvider.notifier),
    };
  }

  AsyncValue<List<Topic>> _readMessagesAsync() {
    return switch (widget.filter) {
      PrivateMessageFilter.inbox => ref.read(pmInboxProvider),
      PrivateMessageFilter.sent => ref.read(pmSentProvider),
      PrivateMessageFilter.archive => ref.read(pmArchiveProvider),
    };
  }

  void _onScroll() {
    final distance =
        _scrollController.position.maxScrollExtent -
        _scrollController.position.pixels;
    if (_loadMoreCoordinator.shouldTriggerForDistance(distance)) {
      _loadMore();
    }
  }

  Future<void> _loadMore() async {
    final notifier = _readNotifier();
    await _loadMoreCoordinator.loadMore(
      loadMore: notifier.loadMore,
      hasMore: () => notifier.hasMore,
      isActive: () => mounted,
      progressCount: () => _readMessagesAsync().value?.length ?? 0,
    );
  }

  Future<void> _onRefresh() async {
    _loadMoreCoordinator.resetCooldown();
    await _readNotifier().refresh();
  }

  void _onItemTap(Topic topic) {
    // Discourse PMs are topics: use the same shared tabs as public topics.
    if (ref.read(preferencesProvider).openTopicsInTabsByDefault ||
        ref.read(selectedTopicProvider).tabMode) {
      ref.read(selectedMessageProvider.notifier).clear();
      ref.read(selectedTopicProvider.notifier).openTopicTab(
        topicId: topic.id,
        initialTitle: topic.title,
        scrollToPostNumber: topic.lastReadPostNumber,
        isPrivateMessage: true,
      );
      ref.requestNavDestination(NavEntryIds.home);
      return;
    }
    final canShowDetailPane = MasterDetailLayout.canShowBothPanesFor(context);
    if (canShowDetailPane) {
      ref
          .read(selectedMessageProvider.notifier)
          .select(
            topicId: topic.id,
            isPrivateMessage: true,
            initialTitle: topic.title,
            scrollToPostNumber: topic.lastReadPostNumber,
          );
      return;
    }
    Navigator.push(
      context,
      InteractionPageRoute(
        builder: (_) => TopicDetailPage(
          topicId: topic.id,
          scrollToPostNumber: topic.lastReadPostNumber,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);

    // 收件箱：MessageBus 推来新私信时自动拉一次，不再等用户手动下拉。
    // 只给 inbox：已发送/归档两个 tab 不会因为收到新私信而变。
    if (widget.filter == PrivateMessageFilter.inbox) {
      ref.listen(pmTrackingProvider, (previous, next) {
        if (!next.hasIncoming) return;
        if (previous != null &&
            previous.incomingTopicIds.length >= next.incomingTopicIds.length) {
          return;
        }
        // 刷完再清标记，避免同一批新消息重复触发
        unawaited(
          _onRefresh().whenComplete(
            () => ref.read(pmTrackingProvider.notifier).clearIncoming(),
          ),
        );
      });
    }

    // 响应外层派发的快捷动作（只对当前激活 tab 生效：外层按 _tabController.index 派发）
    ref.listen(_pmTabEventProvider(widget.filter), (_, event) {
      if (event == null) return;
      switch (event.action) {
        case _PmTabAction.scrollToTop:
          if (_scrollController.hasClients) {
            _scrollController.animateTo(
              0,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOut,
            );
          }
          break;
        case _PmTabAction.refresh:
          if (_scrollController.hasClients) {
            _scrollController.animateTo(
              0,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOut,
            );
          }
          _onRefresh();
          ref.resetNavScrollProgress(NavEntryIds.messages);
          break;
      }
    });

    final (messagesAsync, notifier) = _watchMessages();

    return DesktopRefreshIndicator(
      onRefresh: widget.selectionMode ? () async {} : _onRefresh,
      child: messagesAsync.when(
        data: (topics) {
          if (topics.isEmpty) {
            return Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Symbols.mail_rounded, size: 64, color: context.appColors.grey),
                  const SizedBox(height: 16),
                  Text(
                    context.l10n.privateMessages_empty,
                    style: TextStyle(color: context.appColors.grey),
                  ),
                ],
              ),
            );
          }

          return TopicCardPrewarmScope(
            topics: topics,
            messageStyle: true,
            child: ListView.builder(
              controller: _scrollController,
              // 底部让出 extendBody 注入的底栏高度
              padding: EdgeInsets.fromLTRB(
                12,
                12,
                12,
                12 + MediaQuery.paddingOf(context).bottom,
              ),
              itemCount: topics.length + 1,
              itemBuilder: (context, index) {
                if (index == topics.length) {
                  return _buildPaginationFooter(notifier);
                }

                final topic = topics[index];
                final selectedByBulkMode = widget.selectedTopicIds.contains(
                  topic.id,
                );
                final enableLongPress =
                    !widget.selectionMode &&
                    ref.watch(preferencesProvider).longPressPreview;
                final sharedTabs = ref.watch(selectedTopicProvider);
                final selectedTopicId = sharedTabs.tabMode
                    ? sharedTabs.topicId
                    : ref.watch(
                        selectedMessageProvider.select((state) => state.topicId),
                      );
                final topicItem = buildTopicItem(
                  context: context,
                  topic: topic,
                  isSelected: widget.selectionMode
                      ? selectedByBulkMode
                      : selectedTopicId == topic.id,
                  onTap: widget.selectionMode
                      ? () => widget.onToggleSelection(topic.id)
                      : () => _onItemTap(topic),
                  enableLongPress: enableLongPress,
                  // 私信语义同邮件:发件人优先的 Gmail 式布局
                  messageStyle: true,
                );

                if (!widget.selectionMode) return topicItem;

                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Checkbox(
                      value: selectedByBulkMode,
                      onChanged: (_) => widget.onToggleSelection(topic.id),
                    ),
                    Expanded(child: topicItem),
                  ],
                );
              },
            ),
          );
        },
        loading: () => const TopicListSkeleton(messageStyle: true),
        error: (error, stack) =>
            ErrorView(error: error, stackTrace: stack, onRetry: _onRefresh),
      ),
    );
  }

  Widget _buildPaginationFooter(PrivateMessagesNotifier notifier) {
    return PagedListFooter(
      hasMore: notifier.hasMore,
      isLoadingMore: notifier.isLoadingMore,
      isLoadMoreFailed: notifier.isLoadMoreFailed,
      onRetry: notifier.retryLoadMore,
    );
  }
}
