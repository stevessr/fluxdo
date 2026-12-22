import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'download_diagnostics.dart';
import 'network/discourse_dio.dart';
import 'public_file_channel.dart';

/// 一次流式下载响应：状态码、响应头与实际字节流。
class DownloadStreamResponse {
  const DownloadStreamResponse({
    required this.status,
    required this.headers,
    required this.body,
  });

  final int status;
  final Map<String, String> headers;
  final Stream<List<int>> body;
}

/// 打开一个可续传的下载流。插件包等非附件下载可注入自己的出口校验。
typedef DownloadStreamFetcher =
    Future<DownloadStreamResponse> Function(
      Uri uri, {
      int? from,
      String? ifRange,
      CancelToken? cancelToken,
    });

class DownloadTooLargeException implements Exception {
  const DownloadTooLargeException();

  @override
  String toString() => '下载内容超过大小上限';
}

class DownloadChecksumException implements Exception {
  const DownloadChecksumException();

  @override
  String toString() => '下载内容校验失败';
}

class DownloadIncompleteException implements Exception {
  const DownloadIncompleteException();

  @override
  String toString() => '下载未完成';
}

/// 文件下载服务（单例）
///
/// 使用 DiscourseDio.create() 创建 Dio 实例，
/// 自动继承代理/DOH/Cookie 等所有网络设置。
class DownloadService {
  DownloadService._();
  static final DownloadService instance = DownloadService._();
  factory DownloadService() => instance;

  @visibleForTesting
  DownloadService.forTesting(Dio dio) {
    _dioInstance = dio;
  }

  @visibleForTesting
  static bool? debugIsIOSOverride;

  static final RegExp _invalidFileNameCharacters = RegExp(r'[<>:"/\\|?*]');
  static final RegExp _windowsReservedFileName = RegExp(
    r'^(?:con|prn|aux|nul|com[1-9]|lpt[1-9]|conin\$|conout\$)(?:\..*)?$',
    caseSensitive: false,
  );

  Dio? _dioInstance;
  Dio get _dio => _dioInstance ??= _createDio();

  static Dio _createDio() => DiscourseDio.create(
    receiveTimeout: const Duration(minutes: 30),
    maxConcurrent: null, // 下载不受并发限制
    enableCfChallenge: false, // 下载不需要 CF 验证
  );

  /// 初始化下载专用 Dio 实例
  void initialize() {
    _dioInstance = _createDio();
    debugPrint('[DownloadService] 初始化完成');
  }

  /// 下载到同目录的随机临时文件，成功后再原子替换已预留的目标文件。
  ///
  /// 最终路径由 [reserveAvailableDownload] 以 exclusive 方式预留，避免并发
  /// 下载选中同一个名称。网络数据不会直接按远端可影响的最终路径打开，避免
  /// 预留后目标被替换为符号链接时跟随链接写入目录外。
  ///
  /// 临时文件已有内容时使用 Range/If-Range 续传；服务端忽略 Range 或返回
  /// 416 时从头覆盖。失败时保留预留与临时文件，由调用方决定重试或清理。
  Future<void> download({
    required String url,
    required DownloadReservation reservation,
    required void Function(int received, int total) onProgress,
    CancelToken? cancelToken,
    DownloadDiagnostics? diagnostics,
    DownloadStreamFetcher? fetch,
    String? ifRange,
    String? expectedSha256,
    int? maxBytes,
    void Function(String? validator)? onValidator,
  }) async {
    diagnostics?.enter('transfer');
    final uri = Uri.tryParse(url);
    if (uri == null) throw const FormatException('下载地址无效');
    final cancel = cancelToken ?? CancelToken();
    final fetcher =
        fetch ??
        (uri, {from, ifRange, cancelToken}) => _fetchDefault(
          uri,
          from: from,
          ifRange: ifRange,
          cancelToken: cancelToken,
          diagnostics: diagnostics,
        );
    final temporary = File(reservation.temporaryPath);
    var offset = await temporary.exists() ? await temporary.length() : 0;
    var currentValidator = ifRange;
    var restarted = false;

    while (true) {
      final response = await fetcher(
        uri,
        from: offset > 0 ? offset : null,
        ifRange: offset > 0 ? currentValidator : null,
        cancelToken: cancel,
      );
      final status = response.status;
      if (status == 416 && offset > 0 && !restarted) {
        await _discardBody(response.body);
        await _truncate(temporary);
        offset = 0;
        currentValidator = null;
        restarted = true;
        continue;
      }
      if (status == 416) {
        await _discardBody(response.body);
        throw _badResponse(uri, status);
      }
      final headers = response.headers;
      final contentRange = status == 206
          ? _parseContentRange(headers['content-range'])
          : null;
      if (status == 206 &&
          (offset <= 0 || contentRange == null || contentRange.start != offset)) {
        await _discardBody(response.body);
        if (!restarted) {
          await _truncate(temporary);
          offset = 0;
          currentValidator = null;
          restarted = true;
          continue;
        }
        throw const FormatException('下载范围无效');
      }
      if (status != 200 && status != 206) {
        await _discardBody(response.body);
        throw _badResponse(uri, status);
      }
      final append = status == 206;
      if (!append) offset = 0;
      final total = append
          ? contentRange!.total ?? -1
          : _contentLength(headers) ?? -1;
      final headerValidator = headers['etag'] ?? headers['last-modified'];
      final nextValidator =
          headerValidator ?? (append ? currentValidator : null);
      if (nextValidator != currentValidator) {
        currentValidator = nextValidator;
        onValidator?.call(currentValidator);
      }

      final sink = await temporary.open(
        mode: append ? FileMode.writeOnlyAppend : FileMode.writeOnly,
      );
      var received = append ? offset : 0;
      try {
        try {
          await for (final chunk in response.body) {
            if (cancel.isCancelled) throw cancel.cancelError!;
            if (maxBytes != null && received + chunk.length > maxBytes) {
              throw const DownloadTooLargeException();
            }
            await sink.writeFrom(chunk);
            received += chunk.length;
            if (total > 0 && received > total) {
              throw const FormatException('下载大小超出声明');
            }
            diagnostics?.receivedBytes = received;
            diagnostics?.totalBytes = total > 0 ? total : null;
            onProgress(received, total > 0 ? total : 0);
          }
          await sink.flush();
        } on DioException {
          rethrow;
        } on DownloadTooLargeException {
          rethrow;
        } on FormatException {
          rethrow;
        } on FileSystemException catch (error, stackTrace) {
          throw DioException(
            requestOptions: RequestOptions(path: url),
            error: error,
            stackTrace: stackTrace,
          );
        }
      } finally {
        await sink.close();
      }
      if (total > 0 && received < total) {
        throw const DownloadIncompleteException();
      }
      break;
    }

    if (expectedSha256 != null) {
      final digest = await sha256
          .bind(temporary.openRead())
          .first;
      if (digest.toString().toLowerCase() != expectedSha256.toLowerCase()) {
        await _truncate(temporary);
        throw const DownloadChecksumException();
      }
    }
    diagnostics?.enter('commitFile');
    await reservation.commit();
  }

  Future<DownloadStreamResponse> _fetchDefault(
    Uri uri, {
    int? from,
    String? ifRange,
    CancelToken? cancelToken,
    DownloadDiagnostics? diagnostics,
  }) async {
    final response = await _dio.get<ResponseBody>(
      uri.toString(),
      cancelToken: cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        // 3xx 交给重定向拦截器继续校验；416 交给续传逻辑重新开始。
        validateStatus: (status) =>
            status != null && (status == 416 || status < 400),
        headers: {
          HttpHeaders.acceptEncodingHeader: 'identity',
          if (from != null) HttpHeaders.rangeHeader: 'bytes=$from-',
          if (from != null && ifRange != null)
            HttpHeaders.ifRangeHeader: ifRange,
        },
        extra: {
          'skipCsrf': true,
          'skipAuthCheck': true,
          'requestTag': 'attachment-download',
          if (diagnostics != null)
            '_networkLogFields': {'downloadId': diagnostics.id},
        },
      ),
    );
    final body = response.data;
    if (body == null) {
      throw _badResponse(uri, response.statusCode ?? 0);
    }
    return DownloadStreamResponse(
      status: response.statusCode ?? 0,
      headers: {
        for (final entry in response.headers.map.entries)
          entry.key.toLowerCase(): entry.value.join(', '),
      },
      body: body.stream,
    );
  }

  static DioException _badResponse(Uri uri, int status) => DioException.badResponse(
    statusCode: status,
    requestOptions: RequestOptions(path: uri.toString()),
    response: Response<dynamic>(
      requestOptions: RequestOptions(path: uri.toString()),
      statusCode: status,
    ),
  );

  static int? _contentLength(Map<String, String> headers) =>
      int.tryParse(headers['content-length'] ?? '');

  static ({int start, int end, int? total})? _parseContentRange(String? raw) {
    if (raw == null) return null;
    final match = RegExp(
      r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
    ).firstMatch(raw.trim());
    if (match == null) return null;
    final start = int.tryParse(match.group(1)!);
    final end = int.tryParse(match.group(2)!);
    if (start == null || end == null || end < start) return null;
    final total = match.group(3) == '*' ? null : int.tryParse(match.group(3)!);
    if (match.group(3) != '*' && (total == null || total <= end)) return null;
    return (start: start, end: end, total: total);
  }

  static Future<void> _discardBody(Stream<List<int>> body) async {
    try {
      await body.listen((_) {}, onError: (Object _, StackTrace _) {}).cancel();
    } catch (_) {}
  }

  static Future<void> _truncate(File file) async {
    try {
      await file.writeAsBytes(const [], flush: false);
    } catch (_) {}
  }

  /// 通过 HEAD 请求从 Content-Disposition 获取原始文件名
  Future<String?> fetchFileNameFromHeader(
    String url, {
    DownloadDiagnostics? diagnostics,
  }) async {
    try {
      final response = await _dio.head<void>(
        url,
        options: Options(
          extra: {
            'skipCsrf': true,
            'skipAuthCheck': true,
            'requestTag': 'attachment-download-head',
            if (diagnostics != null)
              '_networkLogFields': {'downloadId': diagnostics.id},
          },
          followRedirects: true,
        ),
      );
      final disposition = response.headers.value('content-disposition');
      if (disposition != null) {
        return parseContentDisposition(disposition);
      }
    } catch (e, stackTrace) {
      (diagnostics ?? DownloadDiagnostics(url)).failure(
        e,
        stackTrace,
        fatal: false,
        atStage: 'fetchHeaders',
      );
    }
    return null;
  }

  /// 解析 Content-Disposition header 中的文件名
  ///
  /// 优先使用 filename*=UTF-8''xxx（支持非 ASCII），
  /// 回退到 filename="xxx"
  static String? parseContentDisposition(String header) {
    // 优先匹配 filename*=UTF-8''encoded_name
    final starMatch = RegExp(
      r"""filename\*\s*=\s*UTF-8''(.+?)(?:;|$)""",
      caseSensitive: false,
    ).firstMatch(header);
    if (starMatch != null) {
      final encoded = starMatch.group(1)!.trim();
      try {
        return Uri.decodeComponent(encoded);
      } catch (_) {}
    }
    // 回退：filename="name" 或 filename=name
    final match = RegExp(
      r'filename\s*=\s*"?([^";]+)"?',
      caseSensitive: false,
    ).firstMatch(header);
    if (match != null) {
      return match.group(1)!.trim();
    }
    return null;
  }

  /// 将远端提供的文件名收敛为单个安全的路径组件。
  ///
  /// 下载名可能来自页面文本、WebView、URL 或响应头，因此同时按 POSIX 和
  /// Windows 规则检查，避免跨平台分隔符、绝对路径、盘符和设备名绕过。
  static String? sanitizeFileName(String? rawFileName) {
    if (rawFileName == null) return null;

    final fileName = rawFileName.trim();
    if (fileName.isEmpty || fileName == '.' || fileName == '..') return null;
    if (fileName.endsWith('.') || fileName.endsWith(' ')) return null;
    if (_invalidFileNameCharacters.hasMatch(fileName)) return null;
    if (fileName.runes.any((rune) => rune <= 0x1f || rune == 0x7f)) {
      return null;
    }
    if (p.posix.isAbsolute(fileName) || p.windows.isAbsolute(fileName)) {
      return null;
    }
    if (p.posix.basename(fileName) != fileName ||
        p.windows.basename(fileName) != fileName) {
      return null;
    }
    if (_windowsReservedFileName.hasMatch(fileName)) return null;

    return fileName;
  }

  /// 从 URL / suggestedFilename 解析文件名
  static String resolveFileName(String url, {String? suggestedFilename}) {
    // 优先使用建议文件名
    final safeSuggestedName = sanitizeFileName(suggestedFilename);
    if (safeSuggestedName != null) return safeSuggestedName;

    // 从 URL 路径解析
    try {
      final uri = Uri.parse(url);
      final segments = uri.pathSegments;
      if (segments.isNotEmpty) {
        final last = segments.last;
        if (last.isNotEmpty && last.contains('.')) {
          final safeUrlName = sanitizeFileName(Uri.decodeComponent(last));
          if (safeUrlName != null) return safeUrlName;
        }
      }
    } catch (_) {}
    // 兜底：用时间戳
    return 'download_${DateTime.now().millisecondsSinceEpoch}';
  }

  /// 解析本机的「下载目录」，目录不存在时创建。
  ///
  /// 各平台落点差异很大，注意这里**不保证对用户可见**：
  /// - 桌面 → `~/Downloads`（可见）；
  /// - Android → 应用外部下载目录 `Android/data/<pkg>/files/Download`
  ///   （11+ 的系统文件管理器不允许浏览，只能在应用内取用）；
  /// - iOS → 应用 `Documents/Downloads`，尝试排除 iCloud 备份，失败记录警告。
  ///
  /// 要落到用户能找到的位置，走 `ShareUtils.saveFile` / `saveFileAs`。
  /// path_provider 在部分平台会对下载目录抛 [UnsupportedError]，统一回退到
  /// 应用文档目录，避免调用方各自兜底。
  static Future<Directory> resolveDownloadDirectory({
    DownloadDiagnostics? diagnostics,
  }) async {
    diagnostics ??= DownloadDiagnostics('');
    // NSDownloadsDirectory 在部分 iOS 真机上返回容器根目录下不可创建的路径。
    // iOS 明确使用应用文档目录，不通过系统下载目录试探。
    if (debugIsIOSOverride ?? Platform.isIOS) {
      final directory = await _createAppDownloadDirectory(diagnostics);
      diagnostics.enter('excludeBackup');
      try {
        await PublicFileChannel.excludeDownloadsFromBackup();
      } catch (error, stackTrace) {
        // 备份属性不决定目录是否可写；记录问题，下次下载会重新尝试设置。
        diagnostics.failure(error, stackTrace, fatal: false);
      }
      return directory;
    }

    Directory? downloadsDir;
    diagnostics.enter('resolveDirectory');
    try {
      downloadsDir = await getDownloadsDirectory();
    } catch (e, stackTrace) {
      diagnostics.failure(e, stackTrace, fatal: false);
    }
    if (downloadsDir != null) {
      diagnostics.directory = downloadsDir.path;
      diagnostics.enter('createDirectory');
      if (!await downloadsDir.exists()) {
        await downloadsDir.create(recursive: true);
      }
      return downloadsDir;
    }
    return _createAppDownloadDirectory(diagnostics);
  }

  static Future<Directory> _createAppDownloadDirectory(
    DownloadDiagnostics diagnostics,
  ) async {
    diagnostics.enter('resolveDirectory');
    final appDir = await getApplicationDocumentsDirectory();
    final directory = Directory(p.join(appDir.path, 'Downloads'));
    diagnostics.directory = directory.path;
    diagnostics.enter('createDirectory');
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
    return directory;
  }

  /// 原子预留一个不重名的最终路径，并在同目录创建不可预测的临时文件。
  ///
  /// [directory] 必须已经存在。目标名和临时名都用 exclusive 创建，既不会
  /// 覆盖文件、目录或符号链接，也不会让两个并发下载取得同一路径。
  static DownloadReservation reserveAvailableDownload({
    required Directory directory,
    required String fileName,
  }) {
    final safeFileName = sanitizeFileName(fileName);
    if (safeFileName == null) {
      throw ArgumentError.value(fileName, 'fileName', '不是安全的下载文件名');
    }

    final canonicalDirectory = p.normalize(
      directory.resolveSymbolicLinksSync(),
    );

    String directChildPath(String name) {
      final candidate = p.normalize(p.join(canonicalDirectory, name));
      if (!p.isWithin(canonicalDirectory, candidate) ||
          !p.equals(p.dirname(candidate), canonicalDirectory)) {
        throw StateError('下载路径必须是下载目录的直接子项');
      }
      return candidate;
    }

    final dot = safeFileName.lastIndexOf('.');
    final name = dot > 0 ? safeFileName.substring(0, dot) : safeFileName;
    final extension = dot > 0 ? safeFileName.substring(dot) : '';

    File? reservedFile;
    String? reservationMarker;
    for (var index = 0; reservedFile == null; index++) {
      final candidateName = index == 0
          ? safeFileName
          : '$name ($index)$extension';
      final candidate = File(directChildPath(candidateName));
      try {
        candidate.createSync(exclusive: true);
        reservationMarker = 'fluxdo-reservation-${_randomToken()}';
        candidate.writeAsStringSync(reservationMarker, flush: true);
        reservedFile = candidate;
      } on FileSystemException {
        if (FileSystemEntity.typeSync(candidate.path, followLinks: false) ==
            FileSystemEntityType.notFound) {
          rethrow;
        }
      }
    }

    File? temporaryFile;
    try {
      for (var attempt = 0; temporaryFile == null; attempt++) {
        if (attempt >= 100) {
          throw FileSystemException('无法创建下载临时文件', canonicalDirectory);
        }
        final token = _randomToken();
        final candidate = File(directChildPath('.fluxdo-download-$token.part'));
        try {
          candidate.createSync(exclusive: true);
          temporaryFile = candidate;
        } on FileSystemException {
          if (FileSystemEntity.typeSync(candidate.path, followLinks: false) ==
              FileSystemEntityType.notFound) {
            rethrow;
          }
        }
      }
    } catch (_) {
      reservedFile.deleteSync();
      rethrow;
    }

    return DownloadReservation._(
      requestedFileName: safeFileName,
      reservationMarker: reservationMarker!,
      reservedFile: reservedFile,
      temporaryFile: temporaryFile,
    );
  }

  static final RegExp _temporaryPartName = RegExp(
    r'^\.fluxdo-download-[0-9a-f]{32}\.part$',
  );

  /// 恢复失败或中断下载留下的预留与临时文件，用于继续 Range 续传。
  static DownloadReservation? restoreReservation({
    required Directory directory,
    required String savePath,
    required String temporaryPath,
    required String reservationMarker,
  }) {
    try {
      final canonicalDirectory = p.normalize(
        directory.resolveSymbolicLinksSync(),
      );
      if (!p.isAbsolute(savePath) || !p.isAbsolute(temporaryPath)) return null;
      final save = p.normalize(savePath);
      final temporary = p.normalize(temporaryPath);
      if (!p.equals(p.dirname(save), canonicalDirectory) ||
          !p.equals(p.dirname(temporary), canonicalDirectory) ||
          !_temporaryPartName.hasMatch(p.basename(temporary))) {
        return null;
      }
      if (FileSystemEntity.typeSync(save, followLinks: false) !=
              FileSystemEntityType.file ||
          FileSystemEntity.typeSync(temporary, followLinks: false) !=
              FileSystemEntityType.file) {
        return null;
      }
      if (File(save).readAsStringSync() != reservationMarker) return null;
      return DownloadReservation._(
        requestedFileName: p.basename(save),
        reservationMarker: reservationMarker,
        reservedFile: File(save),
        temporaryFile: File(temporary),
      );
    } catch (_) {
      return null;
    }
  }

  /// 丢弃某个失败记录遗留的临时文件与匹配的占位文件。
  static Future<void> discardPartialDownload({
    required Directory directory,
    required String savePath,
    String? temporaryPath,
    String? reservationMarker,
  }) async {
    try {
      final canonicalDirectory = p.normalize(
        directory.resolveSymbolicLinksSync(),
      );
      bool directChild(String path) =>
          p.isAbsolute(path) &&
          p.equals(p.dirname(p.normalize(path)), canonicalDirectory);
      if (temporaryPath != null &&
          directChild(temporaryPath) &&
          _temporaryPartName.hasMatch(p.basename(temporaryPath))) {
        final temp = File(temporaryPath);
        if (FileSystemEntity.typeSync(temp.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await temp.delete();
        }
      }
      if (directChild(savePath) && reservationMarker != null) {
        final save = File(savePath);
        if (FileSystemEntity.typeSync(save.path, followLinks: false) ==
                FileSystemEntityType.file &&
            await save.readAsString() == reservationMarker) {
          await save.delete();
        }
      }
    } catch (_) {}
  }

  static String _randomToken() {
    final random = Random.secure();
    return List.generate(
      4,
      (_) => random.nextInt(0x100000000).toRadixString(16).padLeft(8, '0'),
    ).join();
  }
}

/// 一次下载独占的最终路径和临时路径。
class DownloadReservation {
  DownloadReservation._({
    required this.requestedFileName,
    required String reservationMarker,
    required File reservedFile,
    required File temporaryFile,
  }) : _reservationMarker = reservationMarker,
       _reservedFile = reservedFile,
       _temporaryFile = temporaryFile;

  /// 预留时传入的安全文件名，不包含自动追加的重名序号。
  final String requestedFileName;
  final String _reservationMarker;
  final File _reservedFile;
  final File _temporaryFile;
  bool _finished = false;

  String get savePath => _reservedFile.path;
  String get temporaryPath => _temporaryFile.path;
  String get reservationMarker => _reservationMarker;

  /// 通过同文件系统 rename 直接替换占位项，不暴露目标路径为空的窗口。
  Future<void> commit() async {
    if (_finished) return;
    await _temporaryFile.rename(_reservedFile.path);
    _finished = true;
  }

  /// 下载失败或放弃名称时，尽力清理临时文件和仍属于本次预留的占位文件。
  Future<void> release() async {
    if (_finished) return;
    Object? firstError;
    StackTrace? firstStackTrace;

    try {
      await _deleteIfPresent(_temporaryFile);
    } catch (error, stackTrace) {
      firstError = error;
      firstStackTrace = stackTrace;
    }
    try {
      await _deleteOwnedPlaceholder();
    } catch (error, stackTrace) {
      firstError ??= error;
      firstStackTrace ??= stackTrace;
    }

    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
    _finished = true;
  }

  Future<void> _deleteOwnedPlaceholder() async {
    if (FileSystemEntity.typeSync(_reservedFile.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return;
    }
    if (await _reservedFile.readAsString() == _reservationMarker) {
      await _reservedFile.delete();
    }
  }

  static Future<void> _deleteIfPresent(File file) async {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.file) {
      await file.delete();
    }
  }
}
