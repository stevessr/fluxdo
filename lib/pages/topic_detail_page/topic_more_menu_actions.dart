void handleTopicDetailMoreMenuSelection(
  String value, {
  required void Function() onEditTopic,
  required void Function() onBookmark,
  required void Function() onReadLater,
  required void Function() onSubscribe,
  required void Function() onMarkUnread,
  required void Function() onMarkUnreadAll,
  required void Function() onShareLink,
  required void Function() onShareImage,
  required void Function() onExport,
  required void Function() onOpenInBrowser,
  void Function()? onOpenInBuiltInBrowser,
  void Function()? onOpenInNewWindow,
  void Function()? onOpenInTab,
  void Function()? onAddToBoard,
  required void Function() onFilter,
  required void Function() onReadingSettings,
  void Function()? onReaderMode,
  void Function()? onShowMembers,
  void Function()? onToggleArchiveMessage,
}) {
  switch (value) {
    case 'edit_topic':
      onEditTopic();
      return;
    case 'members':
      onShowMembers?.call();
      return;
    case 'archive_message':
      onToggleArchiveMessage?.call();
      return;
    case 'bookmark':
      onBookmark();
      return;
    case 'read_later':
      onReadLater();
      return;
    case 'subscribe':
      onSubscribe();
      return;
    case 'mark_unread':
      onMarkUnread();
      return;
    case 'mark_unread_all':
      onMarkUnreadAll();
      return;
    case 'share_link':
      onShareLink();
      return;
    case 'share_image':
      onShareImage();
      return;
    case 'export':
      onExport();
      return;
    case 'open_in_browser':
      onOpenInBrowser();
      return;
    case 'open_in_tab':
      onOpenInTab?.call();
      return;
    case 'open_in_new_window':
      onOpenInNewWindow?.call();
      return;
    case 'open_in_built_in_browser':
      onOpenInBuiltInBrowser?.call();
      return;
    case 'add_to_board':
      onAddToBoard?.call();
      return;
    case 'filter':
      onFilter();
      return;
    case 'reading_settings':
      onReadingSettings();
      return;
    case 'reader_mode':
      onReaderMode?.call();
      return;
  }
}
