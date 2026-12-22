import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_riverpod/legacy.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/download_item.dart';
import '../modules/metaverse/plugin/metaverse_plugin_download_transport.dart';
import '../modules/metaverse/plugin/providers/metaverse_plugin_network_provider.dart';
import '../pages/download_list_page.dart';
import '../services/download_diagnostics.dart';
import '../services/download_service.dart';
import '../services/toast_service.dart';
import '../l10n/s.dart';
import 'theme_provider.dart'; // sharedPreferencesProvider

/// 下载记录状态管理
class DownloadNotifier extends StateNotifier<List<DownloadItem>> {
  static const String _storageKey = 'download_items';
  static const Object _unset = Object();

  final SharedPreferences _prefs;
  final DownloadService _downloadService;
  final DownloadStreamFetcher? Function(DownloadTransport)? _transportFetcher;

  /// 正在进行中的下载 CancelToken，key = item.id
  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, Future<DownloadItem?>> _running = {};

  /// Dio 的下载进度回调可能按网络分片高频触发。若每次都发布 Riverpod 状态，
  /// 下载页会反复重建整份列表，进度 Toast 也会在同一帧收到多次通知。
  final Map<String, int> _lastProgressPublishMicros = {};
  static const int _progressPublishIntervalMicros = 100000;
  int _idSequence = 0;

  DownloadNotifier(
    this._prefs, {
    DownloadService? downloadService,
    DownloadStreamFetcher? Function(DownloadTransport)? transportFetcher,
  }) : _downloadService = downloadService ?? DownloadService.instance,
       _transportFetcher = transportFetcher,
       super(_load(_prefs));

  /// 从 SharedPreferences 加载列表
  static List<DownloadItem> _load(SharedPreferences prefs) {
    final jsonStr = prefs.getString(_storageKey);
    if (jsonStr == null) return [];
    try {
      final list = jsonDecode(jsonStr) as List;
      return list
          .map((e) => DownloadItem.fromJson(e as Map<String, dynamic>))
          // 下载任务仅在当前进程运行。上次中断的文件可从下载列表重试续传。
          .map(
            (item) => item.status == DownloadItemStatus.downloading
                ? item.copyWith(status: DownloadItemStatus.failed)
                : item,
          )
          .toList();
    } catch (_) {
      return [];
    }
  }

  String _newId() => '${DateTime.now().microsecondsSinceEpoch}-${_idSequence++}';

  DownloadItem? _itemById(String id) {
    for (final item in state) {
      if (item.id == id) return item;
    }
    return null;
  }

  /// 发起下载
  Future<DownloadItem?> startDownload({
    required String url,
    String? suggestedFilename,
    String? mimeType,
    int? contentLength,
    DownloadTransport transport = DownloadTransport.standard,
    String? expectedSha256,
    int? maxBytes,
  }) => _launchDownload(
    url: url,
    suggestedFilename: suggestedFilename,
    mimeType: mimeType,
    contentLength: contentLength,
    transport: transport,
    expectedSha256: expectedSha256,
    maxBytes: maxBytes,
  );

  /// 可复用既有失败/完成记录的下载入口，供插件包等需要断点续传的调用方使用。
  Future<DownloadItem?> downloadResumable({
    required String url,
    required String fileName,
    DownloadTransport transport = DownloadTransport.standard,
    String? expectedSha256,
    int? maxBytes,
    bool reuseExisting = true,
  }) async {
    if (!reuseExisting) {
      return _launchDownload(
        url: url,
        suggestedFilename: fileName,
        transport: transport,
        expectedSha256: expectedSha256,
        maxBytes: maxBytes,
      );
    }
    final matches = state
        .where((item) => item.url == url && item.transport == transport)
        .toList();
    final existing = matches
        .where((item) => item.expectedSha256 == expectedSha256)
        .firstOrNull;
    if (existing == null) {
      for (final stale in matches.where(
        (item) =>
            item.status != DownloadItemStatus.downloading &&
            item.expectedSha256 != expectedSha256,
      )) {
        removeById(stale.id);
      }
      return _launchDownload(
        url: url,
        suggestedFilename: fileName,
        transport: transport,
        expectedSha256: expectedSha256,
        maxBytes: maxBytes,
      );
    }
    if (existing.status == DownloadItemStatus.completed) {
      if (File(existing.savePath).existsSync()) return existing;
      removeById(existing.id);
      return _launchDownload(
        url: url,
        suggestedFilename: fileName,
        transport: transport,
        expectedSha256: expectedSha256,
        maxBytes: maxBytes,
      );
    }
    if (existing.status == DownloadItemStatus.downloading) {
      return _running[existing.id] ?? existing;
    }
    return _resume(existing);
  }

  Future<DownloadItem?> _launchDownload({
    required String url,
    String? suggestedFilename,
    String? mimeType,
    int? contentLength,
    DownloadTransport transport = DownloadTransport.standard,
    String? expectedSha256,
    int? maxBytes,
  }) async {
    final diagnostics = DownloadDiagnostics(url);
    diagnostics.enter('start');
    // 快速解析初始文件名（不等待网络），立即反馈用户
    final initialFileName = DownloadService.resolveFileName(
      url,
      suggestedFilename: suggestedFilename,
    );

    final Directory dir;
    DownloadReservation reservation;
    try {
      dir = await DownloadService.resolveDownloadDirectory(
        diagnostics: diagnostics,
      );
      diagnostics.enter('reserveFile');
      reservation = DownloadService.reserveAvailableDownload(
        directory: dir,
        fileName: initialFileName,
      );
    } catch (e, stackTrace) {
      diagnostics.failure(e, stackTrace);
      final failedText = S.maybeCurrent?.myBrowser_downloadFailed;
      if (failedText != null) ToastService.showError(failedText);
      return null;
    }

    final savePath = reservation.savePath;
    final actualFileName = p.basename(savePath);
    diagnostics.savePath = savePath;
    diagnostics.temporaryPath = reservation.temporaryPath;

    final id = _newId();
    final item = DownloadItem(
      id: id,
      url: url,
      fileName: actualFileName,
      savePath: savePath,
      fileSize: contentLength ?? 0,
      createdAt: DateTime.now(),
      mimeType: mimeType,
      transport: transport,
      partPath: reservation.temporaryPath,
      reservationMarker: reservation.reservationMarker,
      expectedSha256: expectedSha256,
      maxBytes: maxBytes,
    );

    state = [item, ...state];
    _save();
    final toastHandle = ToastService.showDownload(actualFileName);
    final cancelToken = CancelToken();
    _cancelTokens[id] = cancelToken;
    final future = _run(
      id: id,
      url: url,
      dir: dir,
      reservation: reservation,
      cancelToken: cancelToken,
      diagnostics: diagnostics,
      toastHandle: toastHandle,
      suggestedFilename: suggestedFilename,
      allowHeaderRename: true,
      validator: null,
      transport: transport,
      maxBytes: maxBytes,
      expectedSha256: expectedSha256,
    );
    _running[id] = future;
    try {
      return await future;
    } finally {
      _running.remove(id);
    }
  }

  Future<DownloadItem?> _resume(DownloadItem item) async {
    final diagnostics = DownloadDiagnostics(item.url);
    diagnostics.enter('start');
    final Directory dir;
    try {
      dir = await DownloadService.resolveDownloadDirectory(
        diagnostics: diagnostics,
      );
    } catch (e, stackTrace) {
      diagnostics.failure(e, stackTrace);
      final failedText = S.maybeCurrent?.myBrowser_downloadFailed;
      if (failedText != null) ToastService.showError(failedText);
      return _itemById(item.id);
    }
    DownloadReservation? reservation;
    if (item.partPath != null && item.reservationMarker != null) {
      diagnostics.enter('reserveFile');
      reservation = DownloadService.restoreReservation(
        directory: dir,
        savePath: item.savePath,
        temporaryPath: item.partPath!,
        reservationMarker: item.reservationMarker!,
      );
      if (reservation == null) {
        await DownloadService.discardPartialDownload(
          directory: dir,
          savePath: item.savePath,
          temporaryPath: item.partPath,
          reservationMarker: item.reservationMarker,
        );
      }
    }
    if (reservation == null) {
      try {
        diagnostics.enter('reserveFile');
        reservation = DownloadService.reserveAvailableDownload(
          directory: dir,
          fileName: item.fileName,
        );
      } catch (e, stackTrace) {
        diagnostics.failure(e, stackTrace);
        final failedText = S.maybeCurrent?.myBrowser_downloadFailed;
        if (failedText != null) ToastService.showError(failedText);
        _updateItem(
          item.id,
          status: DownloadItemStatus.failed,
          partPath: null,
          reservationMarker: null,
          validator: null,
        );
        return _itemById(item.id);
      }
      final savePath = reservation.savePath;
      final fileName = p.basename(savePath);
      _updateItem(
        item.id,
        fileName: fileName,
        savePath: savePath,
        partPath: reservation.temporaryPath,
        reservationMarker: reservation.reservationMarker,
        validator: null,
      );
    }
    diagnostics.savePath = reservation.savePath;
    diagnostics.temporaryPath = reservation.temporaryPath;
    final fileName = p.basename(reservation.savePath);
    final toastHandle = ToastService.showDownload(fileName);
    final cancelToken = CancelToken();
    _cancelTokens[item.id] = cancelToken;
    final future = _run(
      id: item.id,
      url: item.url,
      dir: dir,
      reservation: reservation,
      cancelToken: cancelToken,
      diagnostics: diagnostics,
      toastHandle: toastHandle,
      suggestedFilename: item.fileName,
      allowHeaderRename: false,
      validator: item.validator,
      transport: item.transport,
      maxBytes: item.maxBytes,
      expectedSha256: item.expectedSha256,
    );
    _running[item.id] = future;
    try {
      return await future;
    } finally {
      _running.remove(item.id);
    }
  }

  Future<DownloadItem?> _run({
    required String id,
    required String url,
    required Directory dir,
    required DownloadReservation reservation,
    required CancelToken cancelToken,
    required DownloadDiagnostics diagnostics,
    required DownloadToastHandle toastHandle,
    required String? suggestedFilename,
    required bool allowHeaderRename,
    required String? validator,
    required DownloadTransport transport,
    required int? maxBytes,
    required String? expectedSha256,
  }) async {
    var currentReservation = reservation;
    var currentValidator = validator;
    var savePath = currentReservation.savePath;
    var actualFileName = p.basename(savePath);
    diagnostics.savePath = savePath;
    diagnostics.temporaryPath = currentReservation.temporaryPath;
    try {
      // 没有建议文件名时，通过 HEAD 请求获取更准确的文件名（作为下载 loading 的一部分）
      if (allowHeaderRename &&
          (suggestedFilename == null || suggestedFilename.isEmpty)) {
        diagnostics.enter('fetchHeaders');
        final headerName = await _downloadService.fetchFileNameFromHeader(
          url,
          diagnostics: diagnostics,
        );
        if (cancelToken.isCancelled) throw cancelToken.cancelError!;
        if (headerName != null && headerName.isNotEmpty) {
          final safeHeaderName = DownloadService.sanitizeFileName(headerName);
          if (safeHeaderName != null &&
              safeHeaderName != currentReservation.requestedFileName) {
            diagnostics.enter('reserveHeaderFile');
            final betterReservation = DownloadService.reserveAvailableDownload(
              directory: dir,
              fileName: safeHeaderName,
            );
            try {
              await currentReservation.release();
            } catch (_) {
              await betterReservation.release();
              rethrow;
            }
            currentReservation = betterReservation;
            diagnostics.savePath = currentReservation.savePath;
            diagnostics.temporaryPath = currentReservation.temporaryPath;
            savePath = currentReservation.savePath;
            actualFileName = p.basename(savePath);
            currentValidator = null;
            _updateItem(
              id,
              fileName: actualFileName,
              savePath: savePath,
              partPath: currentReservation.temporaryPath,
              reservationMarker: currentReservation.reservationMarker,
              validator: null,
            );
            toastHandle.updateFileName(actualFileName);
          }
        }
      }

      final fetcher = _transportFetcher?.call(transport);
      await _downloadService.download(
        url: url,
        reservation: currentReservation,
        cancelToken: cancelToken,
        diagnostics: diagnostics,
        fetch: fetcher,
        ifRange: currentValidator,
        expectedSha256: expectedSha256,
        maxBytes: maxBytes,
        onValidator: (next) {
          if (next != currentValidator) {
            currentValidator = next;
            _updateItem(id, validator: next);
          }
        },
        onProgress: (received, total) {
          diagnostics.receivedBytes = received;
          diagnostics.totalBytes = total;
          final progress = total > 0 ? received / total : -1.0;
          final now = DateTime.now().microsecondsSinceEpoch;
          final last = _lastProgressPublishMicros[id];
          if (last != null &&
              now - last < _progressPublishIntervalMicros &&
              progress < 1.0) {
            return;
          }
          _lastProgressPublishMicros[id] = now;
          toastHandle.updateProgress(progress);
          _updateItem(
            id,
            progress: total > 0 ? received / total : 0.0,
            fileSize: total > 0 ? total : null,
          );
        },
      );
      diagnostics.enter('completed');
      _updateItem(
        id,
        status: DownloadItemStatus.completed,
        progress: 1.0,
        partPath: null,
        reservationMarker: null,
        validator: currentValidator,
      );
      // 进度 Toast 原位变成完成提示，带"查看"按钮跳转下载列表；
      // 后台系统唤醒没有 Navigator，静默完成并保留下载列表记录。
      final strings = S.maybeCurrent;
      if (strings == null) {
        toastHandle.dismiss();
      } else {
        toastHandle.complete(
          strings.myBrowser_downloadComplete,
          duration: const Duration(seconds: 5),
          actionLabel: strings.myBrowser_viewDownload,
          onAction: () => DownloadListPage.navigateTo(highlightItemId: id),
        );
      }
      return _itemById(id);
    } on Object catch (e, stackTrace) {
      final cancelled =
          cancelToken.isCancelled ||
          (e is DioException && e.type == DioExceptionType.cancel);
      if (cancelled) {
        toastHandle.dismiss();
        diagnostics.enter('cancelled');
      } else {
        diagnostics.failure(e, stackTrace);
        // 原位变色，避免退场动画期间又插入一条导致同屏两条
        final failedText = S.maybeCurrent?.myBrowser_downloadFailed;
        if (failedText != null) {
          toastHandle.complete(failedText, type: ToastType.error);
        }
      }
      var hasPartial = false;
      if (!_isFatalDownloadError(e)) {
        try {
          final temporary = File(currentReservation.temporaryPath);
          hasPartial = temporary.existsSync() && temporary.lengthSync() > 0;
        } catch (_) {}
      }
      if (hasPartial) {
        _updateItem(
          id,
          status: DownloadItemStatus.failed,
          partPath: currentReservation.temporaryPath,
          reservationMarker: currentReservation.reservationMarker,
          validator: currentValidator,
        );
      } else {
        await _releaseQuietly(currentReservation, diagnostics);
        _updateItem(
          id,
          status: DownloadItemStatus.failed,
          partPath: null,
          reservationMarker: null,
          validator: null,
        );
      }
      return _itemById(id);
    } finally {
      _cancelTokens.remove(id);
      _lastProgressPublishMicros.remove(id);
    }
  }

  bool _isFatalDownloadError(Object error) {
    if (error is DownloadChecksumException ||
        error is DownloadTooLargeException ||
        error is FormatException ||
        error is FileSystemException) {
      return true;
    }
    if (error is DioException) {
      return error.type == DioExceptionType.badResponse ||
          error.error is FileSystemException;
    }
    return false;
  }

  Future<void> _releaseQuietly(
    DownloadReservation reservation,
    DownloadDiagnostics diagnostics,
  ) async {
    try {
      await reservation.release();
    } catch (e, stackTrace) {
      diagnostics.failure(e, stackTrace, fatal: false, atStage: 'cleanup');
    }
  }

  /// 重试下载：有临时文件时从已有字节继续，否则从头开始。
  Future<void> retry(DownloadItem item) async {
    final current = _itemById(item.id);
    if (current == null || current.status == DownloadItemStatus.downloading) {
      return;
    }
    await _resume(current);
  }

  /// 取消下载
  void cancel(String id) {
    _cancelTokens[id]?.cancel();
    _cancelTokens.remove(id);
    _updateItem(id, status: DownloadItemStatus.failed);
  }

  /// 删除记录（同时删除本地文件）
  void removeById(String id) {
    _cancelTokens[id]?.cancel();
    _cancelTokens.remove(id);
    final matches = state.where((e) => e.id == id).toList();
    if (matches.isEmpty) return;
    final item = matches.first;
    _deleteSavedFile(item);
    final partPath = item.partPath;
    if (partPath != null) {
      try {
        final part = File(partPath);
        if (part.existsSync()) part.deleteSync();
      } catch (_) {}
    }
    state = state.where((e) => e.id != id).toList();
    _save();
  }

  /// 删除记录对应的下载文件（下载始终落在应用目录里，是真实路径）。
  void _deleteSavedFile(DownloadItem item) {
    try {
      final file = File(item.savePath);
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
  }

  /// 清除已完成的记录
  void clearCompleted() {
    // 删除已完成的本地文件
    for (final item in state) {
      if (item.status == DownloadItemStatus.completed) {
        _deleteSavedFile(item);
      }
    }
    state = state
        .where((e) => e.status != DownloadItemStatus.completed)
        .toList();
    _save();
  }

  void _updateItem(
    String id, {
    String? fileName,
    String? savePath,
    DownloadItemStatus? status,
    double? progress,
    int? fileSize,
    Object? partPath = _unset,
    Object? reservationMarker = _unset,
    Object? validator = _unset,
  }) {
    final persist =
        status != null ||
        fileName != null ||
        savePath != null ||
        !identical(partPath, _unset) ||
        !identical(reservationMarker, _unset) ||
        !identical(validator, _unset);
    state = [
      for (final item in state)
        if (item.id == id)
          item.copyWith(
            fileName: fileName,
            savePath: savePath,
            status: status,
            progress: progress,
            fileSize: fileSize,
            partPath: partPath,
            reservationMarker: reservationMarker,
            validator: validator,
          )
        else
          item,
    ];
    // 只在状态/元数据变更时持久化，避免进度更新频繁写入
    if (persist) _save();
  }

  /// 持久化到 SharedPreferences
  void _save() {
    final jsonStr = jsonEncode(state.map((e) => e.toJson()).toList());
    _prefs.setString(_storageKey, jsonStr);
  }
}

final downloadProvider =
    StateNotifierProvider<DownloadNotifier, List<DownloadItem>>((ref) {
      final prefs = ref.watch(sharedPreferencesProvider);
      return DownloadNotifier(
        prefs,
        transportFetcher: (transport) => switch (transport) {
          DownloadTransport.standard => null,
          DownloadTransport.plugin => metaversePluginDownloadStreamFetcher(
            ref.read(metaversePluginNetworkProvider),
          ),
        },
      );
    });
