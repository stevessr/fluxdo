import 'package:common_ui/common_ui.dart';

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../config/site_customization.dart';
import '../constants.dart';
import '../modules/metaverse/metaverse_link_router.dart';
import '../modules/mini_apps/mini_app_navigation.dart';
import '../pages/badge_page.dart';
import '../pages/boards_page.dart';
import '../pages/chat/chat_message_page.dart';
import '../pages/site_info_page.dart';
import '../pages/community_events_page.dart';
import '../pages/group_page.dart';
import '../pages/groups_page.dart';
import '../pages/image_viewer_page.dart';
import '../pages/mini_apps_page.dart';
import '../pages/webview_page.dart';
import '../providers/category_provider.dart';
import '../providers/preferences_provider.dart';
import '../providers/core_providers.dart';
import '../providers/selected_topic_provider.dart';
import '../services/toast_service.dart';
import '../l10n/s.dart';
import '../services/system_browser_service.dart';
import '../widgets/auth/login_browser_picker_sheet.dart';
import '../widgets/common/external_link_confirm_dialog.dart';
import '../widgets/common/loading_dialog.dart';
import '../widgets/content/discourse_html_content/image_utils.dart';
import '../widgets/layout/home_workspace_scope.dart';
import '../widgets/post/quote_navigation_scope.dart';
import 'discourse_url_parser.dart';
import 'category_navigation.dart';
import 'dialog_utils.dart';
import 'link_security.dart';
import 'platform_utils.dart';
import 'url_helper.dart';

const _browserChannel = MethodChannel('com.github.lingyan000.fluxdo/browser');

enum LinkOpenMode { preference, inApp, ask, external }

bool get _backgroundClick =>
    PlatformUtils.isDesktop &&
    (HardwareKeyboard.instance.isControlPressed ||
        HardwareKeyboard.instance.isMetaPressed);

/// 检查 URL 是否属于站点内部链接（主域名或子域名）
bool isInternalUrl(Uri uri) {
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  final baseUri = Uri.tryParse(AppConstants.baseUrl);
  if (baseUri == null) return false;

  final baseHost = baseUri.host; // 如 'linux.do'
  final host = uri.host;

  final hostMatches = host == baseHost || host.endsWith('.$baseHost');
  if (!hostMatches) return false;

  return UrlHelper.samePrefix(uri.toString());
}

/// 检查 URL 是否属于站点内部链接（字符串版本，支持相对路径）
bool isInternalUrlString(String url) {
  // `//host/path` 是协议相对绝对 URL，不应因为首字符是 `/` 就被当站内。
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  if (url.startsWith('/') && !uri.hasAuthority) return true;
  if (url.startsWith('//')) return isInternalUrl(uri.replace(scheme: 'https'));
  return isInternalUrl(uri);
}

bool _isUploadLink(String url) {
  return url.contains('/uploads/') ||
      url.contains('/secure-uploads/') ||
      url.contains('/secure-media-uploads/');
}

/// 严格按扩展名判断图片链接(不像 [DiscourseImageUtils.isImageUrl] 那样
/// 靠路径包含 `/uploads/`/`/original/` 兜底——那个宽松判据是为了在 DOM
/// 里找 lightbox 链接,误判无害;这里要拦截"点了就直接开查看器"的链接,
/// 误判会把 PDF/zip 等非图片附件也当图片打开,必须严格。
bool _isImageLinkUrl(String url) {
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? url.toLowerCase();
  const exts = ['.jpg', '.jpeg', '.png', '.gif', '.webp', '.avif'];
  return exts.any(path.endsWith);
}

/// 打开外部链接
///
/// 需要安全确认时，由用户选择本次打开方式；其余链接按用户偏好分流。
Future<void> launchExternalLink(
  BuildContext context,
  String url, {
  Future<ExternalLinkOpenChoice?> Function(String url, LinkRiskLevel risk)?
  confirm,
  Future<void> Function(String url)? showBlocked,
  bool preferSessionBrowser = false,
  LinkOpenMode mode = LinkOpenMode.preference,
  bool? background,
}) async {
  final inBackground = background ?? _backgroundClick;
  if (url.isEmpty) return;
  final uri = Uri.tryParse(url);
  if (uri == null) return;

  // 链接安全检查
  ExternalLinkOpenChoice? explicitChoice;
  var riskLevel = LinkRiskLevel.normal;
  var needsConfirmation = mode == LinkOpenMode.ask;
  final config = AppConstants.siteCustomization.linkSecurityConfig;
  if (config != null && config.enableExitConfirmation) {
    riskLevel = LinkSecurity.checkUrl(url, config);

    switch (riskLevel) {
      case LinkRiskLevel.internal:
      case LinkRiskLevel.trusted:
        // 内部或信任链接，直接打开
        break;
      case LinkRiskLevel.blocked:
        // 阻止链接，显示阻止提示
        await (showBlocked?.call(url) ?? showLinkBlockedDialog(context, url));
        return;
      case LinkRiskLevel.normal:
        needsConfirmation =
            needsConfirmation || mode == LinkOpenMode.preference;
        break;
      case LinkRiskLevel.risky:
      case LinkRiskLevel.dangerous:
        needsConfirmation = true;
        break;
    }
  }

  if (!context.mounted) return;
  if (needsConfirmation) {
    explicitChoice =
        await (confirm?.call(url, riskLevel) ??
            showExternalLinkConfirmDialog(context, url, riskLevel));
    if (explicitChoice == null) return;
  }

  // 安全确认对话框关闭时，原帖子/页面可能已经被滚动回收或导航销毁。
  if (!context.mounted) return;

  final preferInApp = switch (explicitChoice) {
    ExternalLinkOpenChoice.inAppBrowser => true,
    ExternalLinkOpenChoice.systemBrowser => false,
    null when mode == LinkOpenMode.inApp => true,
    null when mode == LinkOpenMode.external => false,
    null =>
      preferSessionBrowser ||
          ProviderScope.containerOf(
            context,
            listen: false,
          ).read(preferencesProvider).openExternalLinksInAppBrowser,
  };

  if (preferInApp && (uri.scheme == 'http' || uri.scheme == 'https')) {
    WebViewPage.open(context, url, background: inBackground);
    return;
  }

  // Android 的包可见性查询可能返回 false，但实际 ACTION_VIEW 仍能打开。
  // 先直接尝试；失败后走系统浏览器 service，最后网页回退到内置浏览器。
  try {
    if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
  } catch (_) {
    // 无可用处理程序、平台插件异常均进入统一兜底。
  }
  if (!context.mounted) return;
  if (uri.scheme == 'https' || uri.scheme == 'http') {
    if (await launchInExternalBrowser(url)) return;
    if (context.mounted) WebViewPage.open(context, url, background: inBackground);
  } else {
    ToastService.showError(context.l10n.common_cannotOpenBrowser);
  }
}

/// 打开内容中的链接（统一入口）
///
/// 处理所有类型的链接：
/// - 用户链接 /u/username → 打开用户页面
/// - 用户组链接 /g/name → 原生用户组页面；/g?filter=... → 用户组列表页
/// - 分类链接 /c/slug/id → 首页分类视图或独立分类页面
/// - 聊天链接 /chat/c/... → 原生聊天频道页
/// - 看板链接 → 原生看板详情页
/// - 站内应用目录 / 应用直链 → 原生应用页
/// - 话题链接 /t/topic/123 → 当前话题的楼层就地定位，其余交给 onInternalLinkTap 或 WebView
/// - 徽章链接 /badges/:id/:slug → 原生徽章详情
/// - /upcoming-events、/cakeday/... → 原生近期活动 / 生日 / 周年纪念日
/// - 图片直链（站点域名/CDN/S3 CDN）→ 内置查看器直接打开，对齐网页端
/// - 附件链接 /uploads/ → 外部浏览器打开
/// - 站点内部链接（主域名或子域名）→ 内置浏览器
/// - Email 链接 → 外部邮件客户端
/// - 外部链接 → 根据用户偏好决定
Future<void> launchContentLink(
  BuildContext context,
  String url, {
  void Function(int topicId, String? topicSlug, int? postNumber)?
  onInternalLinkTap,
  void Function(String url)? onDownloadAttachment,
  bool? background,
}) async {
  final inBackground = background ?? _backgroundClick;
  if (url.isEmpty) return;
  if (url.startsWith('//')) url = UrlHelper.resolveUrl(url);
  if (url.startsWith('upload://')) {
    final service = ProviderScope.containerOf(
      context,
      listen: false,
    ).read(discourseServiceProvider);
    final resolved = await LoadingDialog.run(
      context,
      () async => await service.resolveShortUrlForLink(url) ?? url,
    );
    // 短链解析期间列表项可能已离开缓存范围并被销毁，不能再使用旧 context。
    if (!context.mounted || resolved == null) return;
    url = resolved;
  }

  final internal = isInternalUrlString(url);

  // /about、/guidelines、/tos 和 /privacy 是同一页面的四种状态，
  // 在通用站内 WebView fallback 之前解析。
  if (internal) {
    final path = Uri.tryParse(UrlHelper.resolveUrl(url))?.path ?? '';
    final siteSection = SiteInfoSection.fromPath(path);
    if (siteSection != null) {
      final workspace = SiteInfoNavigationScope.maybeOf(context);
      if (workspace != null) {
        workspace.onSelect(siteSection);
      } else {
        await Navigator.of(context).push(
          InteractionPageRoute<void>(
            builder: (_) => SiteInfoPage(initialSection: siteSection),
          ),
        );
      }
      return;
    }
  }

  // 站内应用：先交给小程序导航统一处理（应用广场 / 应用直链）。
  if (internal && await openMiniAppLink(context, url)) return;
  if (!context.mounted) return;

  // 已开启服务的声明式链接；路由层限制第三方不能覆盖论坛内链。
  if (await openMetaverseLink(context, url)) {
    return;
  }
  if (!context.mounted) return;

  // 站内应用由站点自身的源站承载，使用当前账号已预热的 Cookie，
  // 不是帖子 HTML 片段。
  if (internal && DiscourseUrlParser.isMiniAppsDirectory(url)) {
    await Navigator.of(context)
        .push(InteractionPageRoute(builder: (_) => const MiniAppsPage()));
    return;
  }
  if (internal && DiscourseUrlParser.parseMiniApp(url) != null) {
    await WebViewPage.open(context, UrlHelper.resolveUrl(url), title: '站内应用');
    return;
  }

  if (inBackground &&
      internal &&
      !_isUploadLink(url) &&
      !_isImageLinkUrl(url)) {
    await WebViewPage.open<void>(
      context,
      UrlHelper.resolveUrl(url),
      background: true,
    );
    return;
  }

  // discourse-boards 看板页面优先原生打开，避免落回 WebView。
  final boardInfo = DiscourseUrlParser.parseBoard(url);
  if (boardInfo != null && internal) {
    await Navigator.of(context).push(
      InteractionPageRoute(
        builder: (_) => BoardDetailPage(
          boardId: boardInfo.boardId,
          initialCardId: boardInfo.cardId,
        ),
      ),
    );
    return;
  }

  // 1. 识别用户链接 /u/username
  final userInfo = DiscourseUrlParser.parseUser(url);
  if (userInfo != null && internal) {
    EmbeddedStackScope.openProfile(context, userInfo.username);
    return;
  }

  // 1.5 用户组目录 /g?filter=... → 原生用户组列表页。
  final directoryInfo = DiscourseUrlParser.parseGroupDirectory(url);
  if (directoryInfo != null && internal) {
    Navigator.of(context).push(
      InteractionPageRoute(
        builder: (_) => GroupsPage(
          initialFilter: directoryInfo.filter,
          initialType: directoryInfo.type,
          initialOrder: directoryInfo.order,
          initialAscending: directoryInfo.ascending,
          username: directoryInfo.username,
        ),
      ),
    );
    return;
  }

  // 1.6 识别群组链接 /g/name，避免内部群组页落回 WebView。
  final groupInfo = DiscourseUrlParser.parseGroup(url);
  if (groupInfo != null && internal) {
    Navigator.of(context).push(
      InteractionPageRoute(
        builder: (_) => GroupPage(
          name: groupInfo.name,
          initialSection: groupInfo.section,
          initialActivityFilter: groupInfo.activityFilter,
          initialCategoryId: groupInfo.categoryId,
        ),
      ),
    );
    return;
  }

  // 1.7 分类链接 /c/slug/id → 首页分类视图或独立分类页。
  final categoryInfo = DiscourseUrlParser.parseCategory(url);
  if (categoryInfo != null && internal) {
    final categoryWorkspace = HomeWorkspaceScope.maybeOf(context);
    if (categoryWorkspace != null) {
      final category = ProviderScope.containerOf(
        context,
        listen: false,
      ).read(categoryMapProvider).value?[categoryInfo.categoryId];
      if (category != null) {
        categoryWorkspace.onShowCategory(category);
        return;
      }
    }
    await openCategoryPage(context, categoryInfo.categoryId);
    return;
  }

  // 首页平行视界中的站点首页和标签链接直接替换左栏，不再打开
  // WebView。正文链接与话题头部 Badge 使用同一套行为。
  final workspace = HomeWorkspaceScope.maybeOf(context);
  if (workspace != null && internal) {
    if (DiscourseUrlParser.isHomepage(url)) {
      workspace.onShowFeed();
      return;
    }
    final tag = DiscourseUrlParser.parseTag(url);
    if (tag != null && tag.isNotEmpty) {
      workspace.onShowTag(tag);
      return;
    }
  }

  // 2. 聊天链接(/chat/c/...):进原生频道页,消息 id 作定位锚点。
  //    必须在话题分支之前——thread 形态 /chat/c/-/:cid/t/:tid/:mid 里的
  //    "/t/数字" 会被话题正则误命中抢走
  final chatInfo = DiscourseUrlParser.parseChat(url);
  if (chatInfo != null && internal) {
    await Navigator.push(
      context,
      InteractionPageRoute(
        builder: (_) => ChatMessagePage(
          channelId: chatInfo.channelId,
          channelTitle: context.l10n.chat_unnamed_channel,
          targetMessageId: chatInfo.messageId,
        ),
      ),
    );
    return;
  }

  // 3. 解析话题链接
  final topicInfo = DiscourseUrlParser.parseTopic(url);
  if (topicInfo != null && internal) {
    if (QuoteNavigationScope.maybeJumpToPost(
      context,
      topicInfo.topicId,
      topicInfo.postNumber,
    )) {
      return;
    }
    if (onInternalLinkTap != null) {
      onInternalLinkTap(
        topicInfo.topicId,
        topicInfo.slug,
        topicInfo.postNumber,
      );
      return;
    }
    // 没有回调时用 WebView 打开
    final fullUrl = UrlHelper.resolveUrl(url);
    WebViewPage.open(context, fullUrl, background: inBackground);
    return;
  }

  // 4. 徽章链接走已有原生 BadgePage。
  // 必须先通过 internal 校验，避免把外站伪造的 /badges/128/- 当站内页面。
  final badgeInfo = DiscourseUrlParser.parseBadge(url);
  if (badgeInfo != null && internal) {
    await Navigator.of(context).push(
      InteractionPageRoute(
        builder: (_) =>
            BadgePage(badgeId: badgeInfo.badgeId, badgeSlug: badgeInfo.slug),
      ),
    );
    return;
  }

  // 5. discourse-events / discourse-cakeday 原生站点页。
  if (internal && DiscourseUrlParser.isUpcomingEvents(url)) {
    await Navigator.of(context).push(
      InteractionPageRoute(
        builder: (_) =>
            const CommunityEventsPage(view: CommunityEventsView.upcoming),
      ),
    );
    return;
  }

  final cakedayInfo = DiscourseUrlParser.parseCakeday(url);
  if (cakedayInfo != null && internal) {
    await Navigator.of(context).push(
      InteractionPageRoute(
        builder: (_) => CommunityEventsPage(
          view: cakedayInfo.birthdays
              ? CommunityEventsView.birthdays
              : CommunityEventsView.anniversaries,
          initialFilter: cakedayInfo.filter,
          initialMonth: cakedayInfo.month,
        ),
      ),
    );
    return;
  }

  // 6. 图片直链(站点自己的域名/CDN/S3 CDN)→ 直接用内置查看器打开,
  //    与网页端一致(点图直接看大图,不当"外部链接"走离站确认弹窗)。
  //    只信任站点自己配置的域名——不是随便一个图片后缀的外链都放行。
  if (_isImageLinkUrl(url)) {
    final fullUrl = UrlHelper.resolveUrlWithCdn(
      internal ? UrlHelper.resolveUrl(url) : url,
    );
    final uri = Uri.tryParse(fullUrl);
    if (uri != null && UrlHelper.isTrustedImageHost(uri)) {
      await ImageViewerPage.open(
        context,
        DiscourseImageUtils.getOriginalUrl(fullUrl),
      );
      return;
    }
  }

  // 6. 附件链接：优先使用内置下载，回退外部浏览器
  if (_isUploadLink(url) && internal) {
    final fullUrl = UrlHelper.resolveUrl(url);
    if (onDownloadAttachment != null) {
      onDownloadAttachment(fullUrl);
    } else {
      final uri = Uri.tryParse(fullUrl);
      if (uri != null && await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    }
    return;
  }

  // 7. Email 链接
  if (url.startsWith('mailto:')) {
    final uri = Uri.tryParse(url);
    if (uri != null && await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    return;
  }

  // 8. 其他站点内部链接（主域名或子域名、相对路径）→ 内置浏览器
  if (internal) {
    final fullUrl = UrlHelper.resolveUrl(url);
    WebViewPage.open(context, fullUrl, background: inBackground);
    return;
  }

  // 外部链接 → 根据用户偏好决定
  await launchExternalLink(context, url, background: inBackground);
}

/// Let the user choose an installed browser for an ordinary HTTP(S) URL.
/// Returns null when the sheet is dismissed without making a selection.
Future<bool?> openLinkWithBrowserPicker(
  BuildContext context,
  String url,
) async {
  final uri = Uri.tryParse(url);
  if (uri == null || !SystemBrowserService.isWebUrl(uri)) return false;

  List<LoginBrowser> browsers;
  try {
    browsers = await SystemBrowserService.instance.availableBrowsers();
  } catch (_) {
    return false;
  }
  if (!context.mounted) return null;

  final selected = await showAppBottomSheet<LoginBrowser>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) =>
        LoginBrowserPickerSheet(browsers: browsers, description: null),
  );
  if (selected == null) return null;
  return SystemBrowserService.instance.openWebLink(selected, uri);
}

/// 强制在外部浏览器打开链接，绕过 App Links
///
/// 在 Android 上通过原生代码排除自己的应用，直接用外部浏览器打开，
/// 避免被应用的 intent-filter 拦截导致链接又回到应用本身。
Future<bool> launchInExternalBrowser(String url) async {
  final uri = Uri.tryParse(url);
  if (uri == null) return false;

  if (Platform.isAndroid) {
    try {
      final result = await _browserChannel.invokeMethod<bool>('openInBrowser', {
        'url': url,
      });
      return result ?? false;
    } catch (e) {
      debugPrint('[LinkLauncher] Failed to launch browser: $e');
      // 回退到 url_launcher
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return true;
      }
      return false;
    }
  } else {
    // iOS 和其他平台使用 url_launcher
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
      return true;
    }
    return false;
  }
}
