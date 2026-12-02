import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/s.dart';
import '../../models/cloud_bookmark.dart';
import '../../models/topic.dart';
import '../../providers/cloud_bookmark_providers.dart';
import '../../providers/discourse_providers.dart';
import '../../providers/export_history_provider.dart';
import '../../providers/notion_config_provider.dart';
import '../auth_session.dart';
import '../../services/toast_service.dart';
import '../../storage/export_history_dao.dart';
import 'notion_config.dart';

/// 论坛书签后的可选联动触发器：
/// 1. 若用户开启了「收藏论坛书签时自动收入本地收藏」（默认关闭），静默记入本地收藏；
/// 2. 若用户配置了 Notion 并开启「加入书签时自动同步到 Notion」，推送到 Notion。
///
/// 优先复用当前页内存中的 [TopicDetail] / [Post]，避免重复请求 L 站。
class NotionBookmarkAutoSync {
  NotionBookmarkAutoSync._();

  /// 按会话去重，避免重复触发后台请求和错误提示。
  static final _inFlightKeys = <(int, int, int?)>{};

  /// 「收藏话题」入口。
  static Future<void> tryTriggerTopic({
    required WidgetRef ref,
    required int topicId,
    TopicDetail? detail,
  }) async {
    final generation = AuthSession().generation;
    final container = ProviderScope.containerOf(ref.context, listen: false);
    await container.read(notionConfigProvider.notifier).ensureLoaded();
    if (!AuthSession().isValid(generation)) return;
    final autoLocal = container.read(autoCollectOfficialBookmarkProvider);
    final notionCfg = container.read(notionConfigProvider);
    final autoNotion = notionCfg.isComplete && notionCfg.autoSyncOnBookmark;
    if (!autoLocal && !autoNotion) return;

    final key = (generation, topicId, null);
    if (!_inFlightKeys.add(key)) return;

    unawaited(
      _runTopic(
        container: container,
        generation: generation,
        topicId: topicId,
        cachedDetail: detail,
        autoLocal: autoLocal,
        notionCfg: autoNotion ? notionCfg : null,
      ).whenComplete(() => _inFlightKeys.remove(key)),
    );
  }

  /// 「收藏单条 post」入口。
  static Future<void> tryTriggerPost({
    required WidgetRef ref,
    required int topicId,
    required int postId,
    TopicDetail? detail,
    Post? post,
  }) async {
    final generation = AuthSession().generation;
    final container = ProviderScope.containerOf(ref.context, listen: false);
    await container.read(notionConfigProvider.notifier).ensureLoaded();
    if (!AuthSession().isValid(generation)) return;
    final autoLocal = container.read(autoCollectOfficialBookmarkProvider);
    final notionCfg = container.read(notionConfigProvider);
    final autoNotion = notionCfg.isComplete && notionCfg.autoSyncOnBookmark;
    if (!autoLocal && !autoNotion) return;

    final key = (generation, topicId, postId);
    if (!_inFlightKeys.add(key)) return;

    unawaited(
      _runPost(
        container: container,
        generation: generation,
        topicId: topicId,
        postId: postId,
        cachedDetail: detail,
        cachedPost: post,
        autoLocal: autoLocal,
        notionCfg: autoNotion ? notionCfg : null,
      ).whenComplete(() => _inFlightKeys.remove(key)),
    );
  }

  static Future<void> _runTopic({
    required ProviderContainer container,
    required int generation,
    required int topicId,
    required TopicDetail? cachedDetail,
    required bool autoLocal,
    required NotionConfig? notionCfg,
  }) async {
    try {
      final detail =
          cachedDetail ??
          await container
              .read(discourseServiceProvider)
              .getTopicDetail(topicId);
      if (!AuthSession().isValid(generation)) return;

      final categoryMap = container.read(categoryMapProvider).value;
      final siteCategoryName = categoryMap?[detail.categoryId]?.name;
      final store = container.read(cloudBookmarksProvider.notifier);

      final draft = CloudBookmarkItem.fromTopicDetail(
        detail: detail,
        siteCategoryName: siteCategoryName,
      );

      if (autoLocal) {
        await store.upsertLocal(draft);
        if (!AuthSession().isValid(generation)) return;
      }

      if (notionCfg != null) {
        final saved = await store.syncToNotionSingle(
          item: draft,
          detail: detail,
          syncContent: notionCfg.syncContentOnBookmark,
          includeAllPosts: notionCfg.syncScope == NotionSyncScope.allPosts,
        );
        if (AuthSession().isValid(generation) &&
            saved.effectiveDocumentUrl != null) {
          await _writeNotionHistory(
            container: container,
            topicId: topicId,
            title: detail.title,
            pageUrl: saved.effectiveDocumentUrl!,
            postCount: notionCfg.syncContentOnBookmark ? 1 : 0,
          );
        }
      }
    } catch (e, st) {
      debugPrint('[BookmarkAutoSync] topic failed: $e\n$st');
      if (notionCfg != null && AuthSession().isValid(generation)) {
        ToastService.showError(
          S.current.notion_syncFailed(formatBookmarkErrorMessage(e)),
        );
      }
    }
  }

  static Future<void> _runPost({
    required ProviderContainer container,
    required int generation,
    required int topicId,
    required int postId,
    required TopicDetail? cachedDetail,
    required Post? cachedPost,
    required bool autoLocal,
    required NotionConfig? notionCfg,
  }) async {
    try {
      final detail =
          cachedDetail ??
          await container
              .read(discourseServiceProvider)
              .getTopicDetail(topicId);
      if (!AuthSession().isValid(generation)) return;
      final post = cachedPost ?? _findPost(detail, postId);
      if (post == null) {
        throw StateError('post #$postId not found in topic detail');
      }

      final headline =
          '${detail.title} · @${post.username} #${post.postNumber}';

      final categoryMap = container.read(categoryMapProvider).value;
      final siteCategoryName = categoryMap?[detail.categoryId]?.name;
      final store = container.read(cloudBookmarksProvider.notifier);

      final draft = CloudBookmarkItem.fromTopicDetail(
        detail: detail,
        post: post,
        siteCategoryName: siteCategoryName,
      );

      if (autoLocal) {
        await store.upsertLocal(draft);
        if (!AuthSession().isValid(generation)) return;
      }

      if (notionCfg != null) {
        final saved = await store.syncToNotionSingle(
          item: draft,
          detail: detail,
          post: post,
          syncContent: notionCfg.syncContentOnBookmark,
          includeAllPosts: false,
        );
        if (AuthSession().isValid(generation) &&
            saved.effectiveDocumentUrl != null) {
          await _writeNotionHistory(
            container: container,
            topicId: topicId,
            title: headline,
            pageUrl: saved.effectiveDocumentUrl!,
            postCount: notionCfg.syncContentOnBookmark ? 1 : 0,
          );
        }
      }
    } catch (e, st) {
      debugPrint('[BookmarkAutoSync] post failed: $e\n$st');
      if (notionCfg != null && AuthSession().isValid(generation)) {
        ToastService.showError(
          S.current.notion_syncFailed(formatBookmarkErrorMessage(e)),
        );
      }
    }
  }

  static Post? _findPost(TopicDetail detail, int postId) {
    for (final p in detail.postStream.posts) {
      if (p.id == postId) return p;
    }
    return null;
  }

  static Future<void> _writeNotionHistory({
    required ProviderContainer container,
    required int topicId,
    required String title,
    required String pageUrl,
    required int postCount,
  }) async {
    try {
      await container
          .read(exportHistoryProvider.notifier)
          .add(
            ExportHistoryEntry(
              id: const Uuid().v4(),
              sourceType: ExportHistorySource.topic,
              sourceTopicId: topicId,
              sourceTitle: title,
              format: ExportHistoryFormat.notion,
              targetType: ExportHistoryTarget.notion,
              targetRef: pageUrl,
              status: ExportHistoryStatus.success,
              createdAt: DateTime.now(),
              size: 0,
              postCount: postCount,
            ),
          );
    } catch (e) {
      debugPrint('[BookmarkAutoSync] write history failed: $e');
    }
  }
}
