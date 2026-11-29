import 'dart:async';
import 'dart:convert' show utf8, jsonDecode, jsonEncode;
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' show md5;
import 'package:dio/dio.dart' show Headers;
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/image_format.dart';
import '../utils/svg_utils.dart';
import 'android_avif_decoder.dart';
import 'app_logger.dart';
import 'auth_session.dart';
import 'dio_http_client.dart';
import 'image_cache_write_queue.dart';
import 'image_http_cache_policy.dart';
import 'image_stream_lifecycle.dart';
import 'request_cancellation.dart';
import 'svg_image_cookies.dart';

/// Blob 图片缓存的磁盘使用统计。
///
/// [diskBytes] 是缓存根目录里真实文件的字节数；[logicalBytes] 按逻辑引用
/// 计算，同一 URL 被多个 key / bucket 引用时会重复计入，因此两者之差中
/// 的 [deduplicatedBytes] 可以直观看出共享物理副本节省了多少 payload。
@immutable
class BlobImageCacheUsage {
  const BlobImageCacheUsage({
    required this.diskBytes,
    required this.payloadBytes,
    required this.logicalBytes,
    required this.deduplicatedBytes,
    required this.objectCount,
    required this.referenceCount,
    required this.sharedObjectCount,
    required this.bucketBytes,
  });

  final int diskBytes;
  final int payloadBytes;
  final int logicalBytes;
  final int deduplicatedBytes;
  final int objectCount;
  final int referenceCount;
  final int sharedObjectCount;
  final Map<String, int> bucketBytes;
}

class _CacheRefStat {
  const _CacheRefStat({
    required this.path,
    required this.target,
    required this.mtime,
    required this.size,
  });

  final String path;
  final String target;
  final DateTime mtime;
  final int size;
}

/// 图片的 URL 寻址文件缓存（Telegram ImageLoader 形态）。
///
/// ## 存储身份与逻辑身份分离
///
/// 旧实现虽然不使用 sqlite，但路径仍是 `bucket/md5(url)`，因此同一 URL
/// 只要同时以正文图、原图、头像或外部图等不同用途出现，就会在磁盘上
/// 保存多份 payload，并且并发请求也会重复下载。
///
/// 现在拆为两层：
/// - `_objects/md5(url).ext`：URL 决定唯一物理对象，全局只保存一份；
/// - `_refs/<bucket>/md5(key).ref`：很小的逻辑引用，记录 key 指向哪个
///   物理对象。不同 key、不同 bucket 都可以共享同一个 URL 对象。
///
/// bucket 仍负责保留期、容量上限和分类清理。删除一个 bucket 只删除它
/// 的引用；只有最后一个引用消失后才回收物理对象，所以共享不会破坏
/// Telegram Storage Usage 式的分类管理语义。
///
/// ## 下载与落盘
///
/// 同一 URL 的在途下载去重并共享取消租约；字节先返回给解码，落盘交给
/// [ImageCacheWriteQueue] 在预算内后台原子写入。SVG 按响应的 HTTP 有效期
/// 复用（[svgPolicy]），动态图（no-store / 携带身份 Cookie）不落盘。
class BlobImageCache {
  BlobImageCache._();

  /// 根目录名（Temporary 下），也是数据管理页统计/清理的口径。
  static const String dirName = 'blobImageCache';

  /// 共享物理对象目录。
  static const String objectDirName = '_objects';

  /// 逻辑引用目录。
  static const String referenceDirName = '_refs';

  /// bucket → 保留期。沿用被替换的各 cache manager 的 stalePeriod 语义。
  static const Map<String, Duration> buckets = {
    emojiBucket: Duration(days: 90),
    avatarBucket: Duration(days: 30),
    stickerThumbBucket: Duration(days: 90),
    contentBucket: Duration(days: 7),
    originalBucket: Duration(days: 7),
    stickerOriginalBucket: Duration(days: 90),
    externalBucket: Duration(days: 30),
  };

  /// 大图 bucket 的逻辑字节上限。
  ///
  /// 同一个物理对象在同 bucket 下即使存在多个 key，也只计一次容量；
  /// 跨 bucket 则分别参与各自策略，但磁盘 payload 仍只有一份。
  static const Map<String, int> bucketByteLimits = {
    contentBucket: 1 << 30, // 1 GB
    originalBucket: 512 << 20, // 512 MB
    stickerOriginalBucket: 1 << 30, // 1 GB
    externalBucket: 256 << 20, // 256 MB
  };

  static const String emojiBucket = 'emoji';
  static const String avatarBucket = 'avatar';
  static const String stickerThumbBucket = 'stickerThumb';
  static const String contentBucket = 'content';
  static const String originalBucket = 'original';
  static const String stickerOriginalBucket = 'stickerOriginal';
  static const String externalBucket = 'external';

  static Directory? _root;
  static Future<Directory>? _rootFuture;

  /// 同 key 在途下载去重。
  static final Map<String, _ImageFlight> _inflight = {};
  static final _writes = ImageCacheWriteQueue();
  static int _generation = 0;
  static final _bucketGenerations = <String, int>{};
  static final _clearing = <String, int>{};
  static int _clearingAll = 0;
  static DioHttpClient? _testClient;
  static Future<void> Function()? _beforeWriteForTesting;
  static final _svgPolicies = <String, ImageHttpCachePolicy>{};

  /// [fetch] 回退语义下已确认 404 的主地址(bucket + url)。
  static final Set<String> _missingPrimaries = {};

  /// 渲染产物只能在对应网络响应仍新鲜时按 URL 复用。
  static ImageHttpCachePolicy? svgPolicy(String bucket, String url) =>
      _svgPolicies[_requestKey(bucket, url)];

  static void _rememberSvgPolicy(String key, ImageHttpCachePolicy policy) {
    _svgPolicies.remove(key);
    _svgPolicies[key] = policy;
    while (_svgPolicies.length > 256) {
      _svgPolicies.remove(_svgPolicies.keys.first);
    }
  }

  static Future<ImageHttpCachePolicy?> _readSvgPolicy(
    String bucket,
    String url,
  ) async {
    final key = _requestKey(bucket, url);
    final known = _svgPolicies[key];
    if (known != null) return known;
    try {
      final object = await _objectFileFor(url);
      final json = jsonDecode(
        await File('${object.path}.http.json').readAsString(),
      );
      final policy = ImageHttpCachePolicy.fromJson(
        json as Map<String, dynamic>,
      );
      if (key == _requestKey(bucket, url)) _rememberSvgPolicy(key, policy);
      return policy;
    } catch (_) {
      // 旧版本只有图片文件；没有响应头就不能认定同 URL 的 SVG 仍有效。
      return null;
    }
  }

  static String _requestKey(String bucket, String url) =>
      '$bucket|$_generation|${_bucketGenerations[bucket] ?? 0}|$url';

  @visibleForTesting
  static Future<void> configureForTesting({
    Directory? root,
    DioHttpClient? client,
    Future<void> Function()? beforeWrite,
  }) async {
    await Future.wait(
      _inflight.values.map(
        (flight) => flight.future.catchError((_) => Uint8List(0)),
      ),
    );
    await _writes.finishWhere((_) => true);
    _root = root;
    _rootFuture = root == null ? null : Future.value(root);
    _testClient = client;
    _beforeWriteForTesting = beforeWrite;
    _touched.clear();
    _missingPrimaries.clear();
    _svgPolicies.clear();
    _referenceTargets.clear();
    _generation++;
  }

  /// 本会话已 touch 过的文件,每 key 只 touch 一次(给淘汰扫描供
  /// 时间戳;mtime 精度要求是"天"级,会话内重复 touch 纯浪费 IO)。
  static final Set<String> _touched = {};

  /// 本会话已经写过的引用目标。
  ///
  /// value 也保留下来，以便同一个 cacheKey 在会话内改指向新 URL 时可以
  /// 正确更新，而不是被“每会话 touch 一次”的优化误挡住。
  static final Map<String, String> _referenceTargets = {};

  static Future<Directory> _ensureRoot() => _rootFuture ??= (() async {
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}/$dirName');
    await dir.create(recursive: true);
    _root = dir;
    return dir;
  })();

  static String _hash(String value) =>
      md5.convert(utf8.encode(value)).toString();

  /// 提升仍在下载队列中的图片优先级；离开视野时调用返回的释放回调。
  /// Cache 不拥有队列，优先级由统一 Dio 下载队列维护。
  static VoidCallback retainForeground(String bucket, String url) {
    return DioHttpClient.retainForeground(_channelOf(bucket), url);
  }

  /// URL 对应的唯一物理对象文件名。
  ///
  /// 公开这个纯函数主要用于诊断/测试：无论从哪个 bucket 或 cacheKey
  /// 访问，只要 URL 完全相同，返回值就完全相同。
  static String objectNameForUrl(String url) =>
      '${_hash(url)}.${httpUrlExtension(url)}';

  /// 逻辑 key 对应的引用文件名。key 与 URL 完全解耦。
  static String referenceNameForKey(String key) => '${_hash(key)}.ref';

  static Future<File> _objectFileFor(String url) async {
    final root = _root ?? await _ensureRoot();
    return File('${root.path}/$objectDirName/${objectNameForUrl(url)}');
  }

  static Future<File> _referenceFileFor(String bucket, String key) async {
    final root = _root ?? await _ensureRoot();
    return File(
      '${root.path}/$referenceDirName/$bucket/${referenceNameForKey(key)}',
    );
  }

  /// v10 以前 `bucket/md5(url).ext` 的旧布局，只用于惰性迁移。
  static Future<File> _legacyFileFor(String bucket, String url) async {
    final root = _root ?? await _ensureRoot();
    return File('${root.path}/$bucket/${objectNameForUrl(url)}');
  }

  /// 从 URL 提取扩展名（Telegram `ImageLoader.getHttpUrlExtension` 同款）。
  static String httpUrlExtension(String url, [String defaultExt = 'jpg']) {
    var haystack = url;
    final segments = Uri.tryParse(url)?.pathSegments;
    if (segments != null && segments.isNotEmpty && segments.last.length > 1) {
      haystack = segments.last;
    }
    final idx = haystack.lastIndexOf('.');
    final ext = idx == -1 ? '' : haystack.substring(idx + 1).toLowerCase();
    final valid =
        ext.isNotEmpty && ext.length <= 4 && _extPattern.hasMatch(ext);
    return valid ? ext : defaultExt;
  }

  static final RegExp _extPattern = RegExp(r'^[a-z0-9]+$');

  static bool _isSafeObjectName(String value) =>
      value.isNotEmpty && !value.contains('/') && !value.contains(r'\\');

  static bool _isTempPath(String path) =>
      path.endsWith('.tmp') || path.contains('.tmp.');

  /// 响应头元数据与共享对象同目录，靠后缀区分；不参与对象统计与淘汰。
  static bool _isHttpPolicyFile(String path) => path.endsWith('.http.json');

  /// 为 bucket/key 建立或刷新逻辑引用。
  ///
  /// 引用文件只有几十字节，mtime 就是该逻辑引用的 LRU 时间。每会话同一
  /// key→object 只写一次，避免热图片反复产生小 IO。
  static Future<void> _ensureReference(
    String bucket,
    String key,
    File object,
  ) async {
    final ref = await _referenceFileFor(bucket, key);
    final target = p.basename(object.path);
    if (_referenceTargets[ref.path] == target) return;

    try {
      await ref.parent.create(recursive: true);
      final tmp = File(
        '${ref.path}.tmp.${DateTime.now().microsecondsSinceEpoch}',
      );
      await tmp.writeAsString(target, flush: false);
      try {
        await tmp.rename(ref.path);
      } on FileSystemException {
        if (await ref.exists()) await ref.delete();
        await tmp.rename(ref.path);
      }
      _referenceTargets[ref.path] = target;
    } catch (e) {
      debugPrint('[BlobImageCache] 写引用失败 $bucket/$key: $e');
    }
  }

  /// A login/challenge page can be returned with HTTP 200. It is not an
  /// image, even when the URL ends in .png. Do not persist or reuse it.
  static bool _isHtmlResponse(Uint8List bytes) {
    final prefix = String.fromCharCodes(bytes.take(512))
        .trimLeft()
        .toLowerCase();
    return prefix.startsWith('<!doctype html') ||
        prefix.startsWith('<html') ||
        prefix.startsWith('<head') ||
        prefix.startsWith('<body');
  }

  static Future<Uint8List?> _readObject(File object) async {
    try {
      final bytes = await object.readAsBytes();
      if (bytes.isEmpty || _isHtmlResponse(bytes)) return null;
      return bytes;
    } on FileSystemException {
      return null;
    }
  }

  /// 把旧的 per-bucket payload 惰性迁入共享对象池。
  ///
  /// 已知 URL 后可以反推出所有旧 bucket 的确定性路径，因此会把同 URL
  /// 的旧重复副本一次性收敛成一个 object，并为发现它的每个旧 bucket
  /// 补引用，最大限度保留升级前的分类语义。
  static Future<File?> _migrateLegacyCopies(
    String requestedBucket,
    String requestedKey,
    String url,
  ) async {
    final found = <({String bucket, File file})>[];
    final order = <String>[
      requestedBucket,
      ...buckets.keys.where((b) => b != requestedBucket),
    ];
    for (final bucket in order) {
      final file = await _legacyFileFor(bucket, url);
      try {
        if (await file.exists()) found.add((bucket: bucket, file: file));
      } catch (_) {}
    }
    if (found.isEmpty) return null;

    final object = await _objectFileFor(url);
    try {
      await object.parent.create(recursive: true);
      if (!await object.exists()) {
        final source = found.first.file;
        try {
          await source.rename(object.path);
        } on FileSystemException {
          await source.copy(object.path);
        }
      }

      for (final entry in found) {
        // 旧布局的 key 就是 URL，因此保留原逻辑引用。
        await _ensureReference(entry.bucket, url, object);
        try {
          if (await entry.file.exists()) await entry.file.delete();
        } catch (_) {}
      }
      // 如果本次调用显式用了不同 cacheKey，再额外建立该别名。
      if (requestedKey != url) {
        await _ensureReference(requestedBucket, requestedKey, object);
      }
      return object;
    } catch (e) {
      debugPrint('[BlobImageCache] 迁移旧缓存失败 $url: $e');
      return null;
    }
  }

  /// 只读缓存：物理身份由 [url] 决定，逻辑身份由 [key] 决定。
  ///
  /// 省略 [url] 时保持旧 API 兼容，即 key 本身就是 URL。
  static Future<Uint8List?> read(
    String bucket,
    String key, {
    String? url,
  }) async {
    if (_clearingAll > 0 || _clearing.containsKey(bucket)) return null;
    final resourceUrl = url ?? key;
    // 刚下载完、还在后台落盘的字节直接复用，不再回读磁盘。
    final pending = _writes[_requestKey(bucket, resourceUrl)];
    if (pending != null) return pending.bytes;
    var object = await _objectFileFor(resourceUrl);
    var bytes = await _readObject(object);
    if (bytes == null) {
      object = await _migrateLegacyCopies(bucket, key, resourceUrl) ?? object;
      bytes = await _readObject(object);
    }
    if (bytes == null) return null;
    await _ensureReference(bucket, key, object);
    // 引用文件的 mtime 就是该逻辑引用的 LRU 时间，命中时续一次。
    _touch(await _referenceFileFor(bucket, key));
    return bytes;
  }

  /// 写入缓存。不同 key 只要 [url] 相同，最终都引用同一个物理文件。
  static Future<void> write(
    String bucket,
    String key,
    Uint8List bytes, {
    String? url,
  }) async {
    final elapsed = Stopwatch()..start();
    var completed = false;
    final resourceUrl = url ?? key;
    final object = await _objectFileFor(resourceUrl);
    try {
      await _beforeWriteForTesting?.call();
      await object.parent.create(recursive: true);
      final tmp = File(
        '${object.path}.tmp.${DateTime.now().microsecondsSinceEpoch}',
      );
      await tmp.writeAsBytes(bytes, flush: true);
      try {
        await tmp.rename(object.path);
      } on FileSystemException {
        if (await object.exists()) await object.delete();
        await tmp.rename(object.path);
      }
      await _ensureReference(bucket, key, object);
      completed = true;
    } catch (e) {
      debugPrint('[BlobImageCache] write 失败 $bucket/$key: $e');
    } finally {
      elapsed.stop();
      if (elapsed.elapsedMilliseconds >= 250 ||
          AppLogger.verboseNotifier.value) {
        AppLogger.info(
          '图片缓存写入耗时',
          tag: 'ImageCache',
          fields: {
            'type': 'performance',
            'event': 'image_cache_write_timing',
            'bucket': bucket,
            'bytes': bytes.lengthInBytes,
            'writeMs': elapsed.elapsedMilliseconds,
            'completed': completed,
          },
        );
      }
    }
  }

  /// 读缓存，miss 则下载并落盘。
  ///
  /// [cacheKey] 只决定逻辑引用；下载和 payload 永远以 URL 为身份，所以
  /// 不同 key / bucket 对同一 URL 的并发调用也只会发生一次 HTTP 请求。
  ///
  /// [fallbackUrl]:[url] 返回 404 时改取的地址(emoji 展示表情集缺图回退
  /// 站点表情集)。**只认 404** —— 网络错误也回退会把临时故障固化成另一
  /// 套画风落盘。确认缺图的地址本次运行内记住,后续直接取回退地址。
  ///
  /// SVG 按响应的 HTTP 有效期缓存；[revalidate] 在主动刷新时跳过有效期，
  /// 仍可用 ETag / Last-Modified 校验。普通位图沿用现有文件缓存策略。
  ///
  /// [refresh] 供解码器在拿到坏 payload 后重取一份：跳过缓存直读，但不
  /// 改变 URL 的下载身份，也不删除共享引用。
  static Future<Uint8List> fetch(
    String bucket,
    String url, {
    String? cacheKey,
    DownloadPriority priority = DownloadPriority.normal,
    void Function(int received, int? total)? onProgress,
    CancelToken? cancellation,
    String? fallbackUrl,
    bool revalidate = false,
    bool refresh = false,
  }) async {
    final key = cacheKey ?? url;
    if (fallbackUrl == null || fallbackUrl == url) {
      return _fetchOne(
        bucket,
        url,
        priority,
        onProgress,
        cancellation,
        revalidate,
        refresh,
        cacheKey: key,
      );
    }
    final missingKey = _requestKey(bucket, url);
    if (!_missingPrimaries.contains(missingKey)) {
      try {
        return await _fetchOne(
          bucket,
          url,
          priority,
          onProgress,
          cancellation,
          revalidate,
          refresh,
          cacheKey: key,
        );
      } on HttpStatusException catch (e) {
        if (e.statusCode != 404) rethrow;
        _missingPrimaries.add(missingKey);
      }
    }
    final bytes = await _fetchOne(
      bucket,
      fallbackUrl,
      priority,
      onProgress,
      cancellation,
      revalidate,
      refresh,
      cacheKey: key,
    );
    // 逻辑 key 指向回退地址的 payload：后续展示仍按原 URL 请求，引用
    // 则挂到实际取到的对象上，分类清理才能带上它。
    await _ensureReference(bucket, key, await _objectFileFor(fallbackUrl));
    return bytes;
  }

  static Future<Uint8List> _fetchOne(
    String bucket,
    String url,
    DownloadPriority priority,
    void Function(int received, int? total)? onProgress,
    CancelToken? cancellation,
    bool revalidate,
    bool refresh, {
    required String cacheKey,
  }) async {
    cancellation?.throwIfCancellationRequested();
    final cached = refresh ? null : await read(bucket, cacheKey, url: url);
    cancellation?.throwIfCancellationRequested();
    ImageHttpCachePolicy? policy;
    SvgImageCookieSnapshot? cookies;
    if (httpUrlExtension(url, '') == 'svg' ||
        svgPolicy(bucket, url) != null ||
        (cached != null && SvgUtils.isSvgBytes(cached))) {
      cookies = await SvgImageCookies.forRequest(
        Uri.parse(url),
        refresh: revalidate,
      );
      cancellation?.throwIfCancellationRequested();
    }
    if (cached != null) {
      if (!_isSvg(url, cached)) return cached;
      policy = await _readSvgPolicy(bucket, url);
      cancellation?.throwIfCancellationRequested();
      // 图片与响应头分别原子落盘，崩溃或并发更新时可能读到不同版本。
      // 元数据必须与字节匹配，才可复用有效期或发起条件请求。
      if (policy?.contentHash != md5.convert(cached).toString()) policy = null;
      // 登录、退出或会话轮换后不能沿用另一个身份的 ETag 和正文。
      if (policy?.cookieKey != cookies?.cacheKey) policy = null;
      if (!revalidate && policy?.isFresh(DateTime.now()) == true) return cached;
    }

    final requestKey = _requestKey(bucket, url);
    final inflightKey = '$requestKey|${cookies?.cacheKey ?? 'unknown'}';
    // read 的异步文件读取期间，另一请求可能刚完成下载并开始落盘。
    final pending = _writes[requestKey];
    if (!refresh &&
        cached == null &&
        pending != null &&
        !_isSvg(url, pending.bytes)) {
      return pending.bytes;
    }
    // 高优请求复用后台下载时仍需提升队列位置，而不是只复用 Future。
    if (priority == DownloadPriority.high) bump(bucket, url);
    var flight = _inflight[inflightKey];
    if (flight == null || flight.cancellation.isCancelled) {
      flight = _ImageFlight(url);
      final created = flight;
      _inflight[inflightKey] = created;
      created.future =
          _download(
            bucket,
            url,
            cacheKey,
            requestKey,
            priority,
            (received, total) {
              created.received = received;
              created.total = total;
              for (final callback in List.of(created.progress)) {
                callback(received, total);
              }
            },
            created.cancellation,
            cached: cached,
            previousPolicy: policy,
            cookies: cookies,
          ).whenComplete(() {
            created.completed = true;
            if (identical(_inflight[inflightKey], created)) {
              _inflight.remove(inflightKey);
            }
          });
    }
    return flight.join(cancellation, onProgress);
  }

  /// 按业务 bucket 分流下载通道，头像中走原生动图管线的类型另设组内上限。
  /// 所有头像仍用同一缓存 bucket；静态头像最多 6，可能的动图最多 2，
  /// 与 emoji 公平共享小图池。正文等 6 槽，贴纸原文件 3 槽。
  /// 优先级与取消使用同一映射，避免请求与视野信号分配到不同队列。
  static DownloadChannel _channelOf(String bucket) => switch (bucket) {
    emojiBucket || avatarBucket => DownloadChannel.small,
    stickerOriginalBucket => DownloadChannel.sticker,
    _ => DownloadChannel.content,
  };

  /// 视野优先级信号(Telegram bumpPriority 同款语义):
  /// [bump] = 图片首帧 paint(真进视口)→ 排队中的请求插到高优队列;
  /// [sink] = widget dispose(滚出视口)→ 沉回低优队尾给新视野让路。
  /// 这里只调整排队优先级，在途 HTTP 不动。两者幂等。
  static void bump(String bucket, String url) =>
      DioHttpClient.bumpPending(_channelOf(bucket), url);

  static void sink(String bucket, String url) =>
      DioHttpClient.sinkPending(_channelOf(bucket), url);

  static bool _isSvg(String url, Uint8List bytes) =>
      httpUrlExtension(url, '') == 'svg' || SvgUtils.isSvgBytes(bytes);

  static Future<Uint8List> _download(
    String bucket,
    String url,
    String key,
    String requestKey,
    DownloadPriority priority,
    void Function(int received, int? total)? onProgress,
    CancelToken cancellation, {
    Uint8List? cached,
    ImageHttpCachePolicy? previousPolicy,
    SvgImageCookieSnapshot? cookies,
  }) async {
    final authGeneration = AuthSession().generation;
    Headers? responseHeaders;
    DateTime? receivedAt;
    var notModified = false;
    SvgImageCookieSnapshot? retryCookies;
    final bytes = await (_testClient ?? DioHttpClient()).fetchBytes(
      Uri.parse(url),
      channel: _channelOf(bucket),
      smallGroup: bucket == avatarBucket
          ? (isNativeAnimatedUrl(url) ||
                    (Uri.tryParse(url)?.path.toLowerCase().endsWith('.avif') ??
                        false)
                ? 'animatedAvatar'
                : 'avatar')
          : null,
      priority: priority,
      onProgress: onProgress,
      cancellation: cancellation,
      headers: {
        ...?previousPolicy?.validationHeaders,
        if (cached != null) 'Cache-Control': 'no-cache',
      },
      acceptNotModified: cached != null && previousPolicy != null,
      svgCookies: cookies,
      onHead: (status, headers) {
        notModified = status == 304;
        responseHeaders = headers;
        receivedAt = DateTime.now();
      },
      onBytesReady: (bytes) async {
        if (!AuthSession().isValid(authGeneration)) {
          throw StateError('图片请求期间登录身份已变更');
        }
        if (notModified) bytes = cached!;
        if (bytes.isEmpty) {
          throw HttpException(
            'BlobImageCache: empty body',
            uri: Uri.parse(url),
          );
        }
        // 登录/挑战页可能以 200 返回 HTML：既不落盘也不复用。
        if (_isHtmlResponse(bytes)) return;
        final isSvg = _isSvg(url, bytes);
        if (isSvg && cookies == null) {
          cookies = await SvgImageCookies.forRequest(Uri.parse(url));
          // 无后缀 SVG 仅在首次发现且确有可用会话时补一次身份请求。
          if (cookies!.header.isNotEmpty) {
            retryCookies = cookies;
            return;
          }
        }
        if (isSvg && cookies?.header.isNotEmpty == true) {
          responseHeaders!.set('cache-control', 'no-store');
        }
        final policy = isSvg
            ? ImageHttpCachePolicy.fromResponse(
                responseHeaders!,
                receivedAt: receivedAt!,
                previous: notModified ? previousPolicy : null,
                contentHash: md5.convert(bytes).toString(),
                cookieKey: cookies?.cacheKey,
              )
            : null;
        // 校验后的内容不能被上一轮仍在写入的旧内容覆盖。
        final pending = _writes[requestKey];
        if (pending != null) await pending.completed;
        bool isCurrent() =>
            _clearingAll == 0 &&
            AuthSession().isValid(authGeneration) &&
            !_clearing.containsKey(bucket) &&
            requestKey == _requestKey(bucket, url);
        if (!isCurrent()) return;
        if (policy != null) _rememberSvgPolicy(requestKey, policy);
        if (policy?.noStore == true) {
          final object = await _objectFileFor(url);
          // 删除旧版曾落盘的动态快照；当前响应只交给请求者显示。
          for (final stale in [object, File('${object.path}.http.json')]) {
            try {
              await stale.delete();
            } on FileSystemException {
              /* 缓存可不存在。 */
            }
          }
          return;
        }
        await _writes.schedule(requestKey, bytes, () async {
          await write(bucket, key, bytes, url: url);
          if (policy != null) {
            final object = await _objectFileFor(url);
            final metadata = File('${object.path}.http.json');
            final temporary = File('${metadata.path}.tmp');
            await temporary.writeAsString(
              jsonEncode(policy.toJson()),
              flush: true,
            );
            await temporary.rename(metadata.path);
          }
        }, isCurrent: isCurrent);
      },
    );
    if (retryCookies != null) {
      return _download(
        bucket,
        url,
        key,
        requestKey,
        priority,
        onProgress,
        cancellation,
        cached: cached,
        previousPolicy: previousPolicy,
        cookies: retryCookies,
      );
    }
    if (notModified) return cached!;
    if (bytes.isEmpty) {
      throw HttpException(
        'BlobImageCache: empty body for $url',
        uri: Uri.parse(url),
      );
    }
    return bytes;
  }

  /// 读缓存，miss 则下载，返回**缓存文件**（需要 File 语义的调用方：
  /// 贴纸 Rust 管线、保存/分享）。必须等原子落盘完成，不能返回不存在的文件。
  static Future<File> getFile(
    String bucket,
    String url, {
    String? cacheKey,
    void Function(int received, int? total)? onProgress,
  }) async {
    final bytes = await fetch(
      bucket,
      url,
      cacheKey: cacheKey,
      onProgress: onProgress,
    );
    if (svgPolicy(bucket, url)?.noStore == true) {
      // 用户主动保存/分享需要文件。另存一次性副本，后续展示仍请求原 URL。
      final exportKey = '$url#export-${DateTime.now().microsecondsSinceEpoch}';
      await write(bucket, exportKey, bytes);
      final file = await _objectFileFor(exportKey);
      if (!await file.exists()) {
        throw FileSystemException('图片导出文件未写入', file.path);
      }
      return file;
    }
    final pending = _writes[_requestKey(bucket, url)];
    if (pending != null) await pending.completed;
    final file = await _objectFileFor(url);
    if (!await file.exists()) {
      throw FileSystemException('图片缓存文件未写入或已被清理', file.path);
    }
    return file;
  }

  /// 仅查缓存是否存在，不下载；命中时顺便确保当前逻辑引用存在。
  static Future<bool> contains(
    String bucket,
    String url, {
    String? cacheKey,
  }) async {
    final key = cacheKey ?? url;
    var object = await _objectFileFor(url);
    try {
      if (await object.exists()) {
        await _ensureReference(bucket, key, object);
        return true;
      }
    } catch (_) {}

    object = await _migrateLegacyCopies(bucket, key, url) ?? object;
    try {
      return await object.exists();
    } catch (_) {
      return false;
    }
  }

  /// 预取：共享在途下载由 [fetch] 自动合并，不能因“另一个 bucket 正在
  /// 下载”就提前 return，否则当前 bucket 的逻辑引用会丢失。
  static Future<void> precache(
    String bucket,
    String url, {
    String? cacheKey,
  }) async {
    try {
      if (await contains(bucket, url, cacheKey: cacheKey)) return;
      await fetch(bucket, url, cacheKey: cacheKey);
    } catch (e) {
      debugPrint('[BlobImageCache] precache 失败 $url: $e');
    }
  }

  /// 节流 touch:更新 mtime 供 [sweep] 判活。fire-and-forget,失败无害
  /// (最坏情况 = 常用文件被当旧文件删掉,下次重新下载)。
  static void _touch(File file) {
    if (!_touched.add(file.path)) return;
    unawaited(file.setLastModified(DateTime.now()).catchError((Object _) {}));
  }

  /// 扫描并执行 bucket 保留期/容量策略，然后回收无引用共享对象。
  static Future<void> sweep(SharedPreferences prefs) async {
    const stampKey = 'blob_image_cache_last_sweep';
    final now = DateTime.now().millisecondsSinceEpoch;
    final last = prefs.getInt(stampKey) ?? 0;
    if (now - last < const Duration(hours: 24).inMilliseconds) return;
    await prefs.setInt(stampKey, now);

    final root = await _ensureRoot();
    final rootPath = root.path;
    final retention = Map<String, Duration>.of(buckets);
    final byteLimits = Map<String, int>.of(bucketByteLimits);

    try {
      final deleted = await Isolate.run(() {
        var count = 0;
        final nowTime = DateTime.now();
        final objectsPath = '$rootPath/$objectDirName';
        final refsPath = '$rootPath/$referenceDirName';

        for (final policy in retention.entries) {
          final refDir = Directory('$refsPath/${policy.key}');
          final aliveRefs = <_CacheRefStat>[];

          if (refDir.existsSync()) {
            for (final entity in refDir.listSync(followLinks: false)) {
              if (entity is! File) continue;
              try {
                final stat = entity.statSync();
                final age = nowTime.difference(stat.modified);
                if (_isTempPath(entity.path)) {
                  if (age > const Duration(days: 1)) {
                    entity.deleteSync();
                    count++;
                  }
                  continue;
                }
                if (age > policy.value) {
                  entity.deleteSync();
                  count++;
                  continue;
                }
                final target = entity.readAsStringSync().trim();
                if (!_isSafeObjectName(target)) {
                  entity.deleteSync();
                  count++;
                  continue;
                }
                final object = File('$objectsPath/$target');
                if (!object.existsSync()) {
                  entity.deleteSync();
                  count++;
                  continue;
                }
                final objectStat = object.statSync();
                aliveRefs.add(
                  _CacheRefStat(
                    path: entity.path,
                    target: target,
                    mtime: stat.modified,
                    size: objectStat.size,
                  ),
                );
              } catch (_) {}
            }
          }

          // bucket 容量按“唯一对象”计，不让同 URL 的多个别名重复挤占配额。
          final grouped = <String, List<_CacheRefStat>>{};
          for (final ref in aliveRefs) {
            (grouped[ref.target] ??= <_CacheRefStat>[]).add(ref);
          }
          final limit = byteLimits[policy.key];
          if (limit != null) {
            var refBytes = 0;
            final groups = <({String target, DateTime mtime, int size})>[];
            for (final entry in grouped.entries) {
              var newest = entry.value.first.mtime;
              for (final ref in entry.value.skip(1)) {
                if (ref.mtime.isAfter(newest)) newest = ref.mtime;
              }
              final size = entry.value.first.size;
              refBytes += size;
              groups.add((target: entry.key, mtime: newest, size: size));
            }
            groups.sort((a, b) => a.mtime.compareTo(b.mtime));
            for (final group in groups) {
              if (refBytes <= limit) break;
              for (final ref in grouped[group.target]!) {
                try {
                  final file = File(ref.path);
                  if (file.existsSync()) {
                    file.deleteSync();
                    count++;
                  }
                } catch (_) {}
              }
              refBytes -= group.size;
            }
          }

          // v10 前旧 bucket payload 继续按原策略淘汰。容量上限会扣除新
          // 引用已经占用的逻辑空间，避免迁移窗口出现 2 倍配额。
          final legacyDir = Directory('$rootPath/${policy.key}');
          if (!legacyDir.existsSync()) continue;
          final legacyAlive = <({String path, DateTime mtime, int size})>[];
          for (final entity in legacyDir.listSync(followLinks: false)) {
            if (entity is! File) continue;
            try {
              final stat = entity.statSync();
              final age = nowTime.difference(stat.modified);
              if (age > policy.value ||
                  (_isTempPath(entity.path) && age > const Duration(days: 1))) {
                entity.deleteSync();
                count++;
              } else if (!_isTempPath(entity.path) &&
                  !_isHttpPolicyFile(entity.path)) {
                legacyAlive.add((
                  path: entity.path,
                  mtime: stat.modified,
                  size: stat.size,
                ));
              }
            } catch (_) {}
          }

          if (limit == null) continue;
          final survivingTargets = <String>{};
          for (final entry in grouped.entries) {
            if (entry.value.any((r) => File(r.path).existsSync())) {
              survivingTargets.add(entry.key);
            }
          }
          var refBytes = 0;
          for (final target in survivingTargets) {
            final refs = grouped[target];
            if (refs != null && refs.isNotEmpty) refBytes += refs.first.size;
          }
          var legacyBudget = limit - refBytes;
          if (legacyBudget < 0) legacyBudget = 0;
          var legacyBytes = legacyAlive.fold<int>(
            0,
            (sum, item) => sum + item.size,
          );
          if (legacyBytes <= legacyBudget) continue;
          legacyAlive.sort((a, b) => a.mtime.compareTo(b.mtime));
          for (final item in legacyAlive) {
            if (legacyBytes <= legacyBudget) break;
            try {
              File(item.path).deleteSync();
              legacyBytes -= item.size;
              count++;
            } catch (_) {}
          }
        }

        // 最终从所有 ref（包括未来新增的未知 bucket）收集存活 object。
        final liveTargets = <String>{};
        final refsRoot = Directory(refsPath);
        if (refsRoot.existsSync()) {
          for (final entity in refsRoot.listSync(
            recursive: true,
            followLinks: false,
          )) {
            if (entity is! File || _isTempPath(entity.path)) continue;
            try {
              final target = entity.readAsStringSync().trim();
              if (_isSafeObjectName(target)) liveTargets.add(target);
            } catch (_) {}
          }
        }

        final objectDir = Directory(objectsPath);
        if (objectDir.existsSync()) {
          for (final entity in objectDir.listSync(followLinks: false)) {
            if (entity is! File) continue;
            try {
              final stat = entity.statSync();
              final age = nowTime.difference(stat.modified);
              if (_isTempPath(entity.path)) {
                if (age > const Duration(days: 1)) {
                  entity.deleteSync();
                  count++;
                }
                continue;
              }
              // 响应头元数据跟着对象走，由对象回收时一并删除。
              if (_isHttpPolicyFile(entity.path)) continue;
              final name = p.basename(entity.path);
              // 给“object 已落盘、ref 尚未写完”的极短窗口留 1 天保护。
              if (!liveTargets.contains(name) &&
                  age > const Duration(days: 1)) {
                entity.deleteSync();
                try {
                  final metadata = File('${entity.path}.http.json');
                  if (metadata.existsSync()) metadata.deleteSync();
                } catch (_) {}
                count++;
              }
            } catch (_) {}
          }
        }
        return count;
      });
      if (deleted > 0) {
        debugPrint('[BlobImageCache] sweep 删除 $deleted 个过期/超限项');
      }
    } catch (e) {
      debugPrint('[BlobImageCache] sweep 失败: $e');
    }
  }

  static Set<String> _readReferenceTargetsSync(Directory root) {
    final targets = <String>{};
    try {
      if (!root.existsSync()) return targets;
      for (final entity in root.listSync(recursive: true, followLinks: false)) {
        if (entity is! File || _isTempPath(entity.path)) continue;
        try {
          final target = entity.readAsStringSync().trim();
          if (_isSafeObjectName(target)) targets.add(target);
        } catch (_) {}
      }
    } catch (_) {}
    return targets;
  }

  static Future<void> _deleteUnreferencedTargets(Set<String> candidates) async {
    if (candidates.isEmpty) return;
    final root = await _ensureRoot();
    final liveTargets = _readReferenceTargetsSync(
      Directory('${root.path}/$referenceDirName'),
    );
    final protected = _inflight.values
        .map((flight) => objectNameForUrl(flight.url))
        .toSet();

    for (final target in candidates) {
      if (liveTargets.contains(target) || protected.contains(target)) continue;
      try {
        final file = File('${root.path}/$objectDirName/$target');
        if (await file.exists()) await file.delete();
        final metadata = File('${file.path}.http.json');
        if (await metadata.exists()) await metadata.delete();
      } catch (_) {}
    }
  }

  /// 清空单个 bucket：只删逻辑引用和旧布局副本。
  ///
  /// 删除前收集它引用的 object，删除后只回收不再被其它 bucket 引用的
  /// 那部分，因此分类清理天然支持共享副本。
  static Future<void> clearBucket(String bucket) async {
    _svgPolicies.removeWhere((key, _) => key.startsWith('$bucket|'));
    _bucketGenerations.update(bucket, (n) => n + 1, ifAbsent: () => 1);
    _clearing.update(bucket, (n) => n + 1, ifAbsent: () => 1);
    try {
      await _writes.finishWhere((key) => key.startsWith('$bucket|'));
      final root = await _ensureRoot();
      final refDir = Directory('${root.path}/$referenceDirName/$bucket');
      final legacyDir = Directory('${root.path}/$bucket');
      final candidates = _readReferenceTargetsSync(refDir);

      try {
        if (await refDir.exists()) await refDir.delete(recursive: true);
        if (await legacyDir.exists()) await legacyDir.delete(recursive: true);
      } catch (e) {
        debugPrint('[BlobImageCache] clearBucket $bucket 失败: $e');
      }
      _referenceTargets.removeWhere((path, _) => path.startsWith(refDir.path));
      _touched.removeWhere((path) => path.startsWith(refDir.path));
      await _deleteUnreferencedTargets(candidates);
    } finally {
      final remaining = _clearing[bucket]! - 1;
      if (remaining == 0) {
        _clearing.remove(bucket);
      } else {
        _clearing[bucket] = remaining;
      }
    }
  }

  /// 清空全部 blob 缓存。
  static Future<void> clearAll() async {
    _svgPolicies.clear();
    _generation++;
    _clearingAll++;
    try {
      await _writes.finishWhere((_) => true);
      final root = await _ensureRoot();
      try {
        if (await root.exists()) await root.delete(recursive: true);
        await root.create(recursive: true);
      } catch (e) {
        debugPrint('[BlobImageCache] clearAll 失败: $e');
      }
      _referenceTargets.clear();
      _touched.clear();
    } finally {
      _clearingAll--;
    }
  }

  /// 获取共享缓存统计。目录扫描放 isolate，避免数据管理页打开时阻塞 UI。
  static Future<BlobImageCacheUsage> getUsage() async {
    final root = await _ensureRoot();
    final rootPath = root.path;
    final knownBuckets = buckets.keys.toList(growable: false);

    final result = await Isolate.run(() {
      var diskBytes = 0;
      var payloadBytes = 0;
      var logicalBytes = 0;
      var objectCount = 0;
      var referenceCount = 0;
      var sharedObjectCount = 0;
      var deduplicatedBytes = 0;
      final bucketBytes = <String, int>{
        for (final bucket in knownBuckets) bucket: 0,
      };
      final objectSizes = <String, int>{};
      final refCounts = <String, int>{};
      final bucketTargets = <String, Set<String>>{};

      final objectDir = Directory('$rootPath/$objectDirName');
      if (objectDir.existsSync()) {
        for (final entity in objectDir.listSync(followLinks: false)) {
          if (entity is! File) continue;
          try {
            final stat = entity.statSync();
            diskBytes += stat.size;
            if (_isTempPath(entity.path)) continue;
            if (_isHttpPolicyFile(entity.path)) continue;
            final name = p.basename(entity.path);
            objectSizes[name] = stat.size;
            payloadBytes += stat.size;
            objectCount++;
          } catch (_) {}
        }
      }

      final refsRoot = Directory('$rootPath/$referenceDirName');
      if (refsRoot.existsSync()) {
        for (final bucketDir in refsRoot.listSync(followLinks: false)) {
          if (bucketDir is! Directory) continue;
          final bucket = p.basename(bucketDir.path);
          final targets = bucketTargets.putIfAbsent(bucket, () => <String>{});
          for (final entity in bucketDir.listSync(followLinks: false)) {
            if (entity is! File) continue;
            try {
              final stat = entity.statSync();
              diskBytes += stat.size;
              if (_isTempPath(entity.path)) continue;
              final target = entity.readAsStringSync().trim();
              final size = objectSizes[target];
              if (!_isSafeObjectName(target) || size == null) continue;
              referenceCount++;
              logicalBytes += size;
              refCounts[target] = (refCounts[target] ?? 0) + 1;
              targets.add(target);
            } catch (_) {}
          }
        }
      }

      for (final entry in bucketTargets.entries) {
        var total = 0;
        for (final target in entry.value) {
          total += objectSizes[target] ?? 0;
        }
        bucketBytes[entry.key] = (bucketBytes[entry.key] ?? 0) + total;
      }

      for (final entry in refCounts.entries) {
        if (entry.value <= 1) continue;
        final size = objectSizes[entry.key] ?? 0;
        sharedObjectCount++;
        deduplicatedBytes += size * (entry.value - 1);
      }

      // 旧 per-bucket 布局仍是真实 payload，迁移前照常计入。
      for (final bucket in knownBuckets) {
        final legacyDir = Directory('$rootPath/$bucket');
        if (!legacyDir.existsSync()) continue;
        for (final entity in legacyDir.listSync(followLinks: false)) {
          if (entity is! File) continue;
          try {
            final stat = entity.statSync();
            diskBytes += stat.size;
            if (_isTempPath(entity.path)) continue;
            if (_isHttpPolicyFile(entity.path)) continue;
            payloadBytes += stat.size;
            logicalBytes += stat.size;
            objectCount++;
            bucketBytes[bucket] = (bucketBytes[bucket] ?? 0) + stat.size;
          } catch (_) {}
        }
      }

      return (
        diskBytes: diskBytes,
        payloadBytes: payloadBytes,
        logicalBytes: logicalBytes,
        deduplicatedBytes: deduplicatedBytes,
        objectCount: objectCount,
        referenceCount: referenceCount,
        sharedObjectCount: sharedObjectCount,
        bucketBytes: bucketBytes,
      );
    });

    return BlobImageCacheUsage(
      diskBytes: result.diskBytes,
      payloadBytes: result.payloadBytes,
      logicalBytes: result.logicalBytes,
      deduplicatedBytes: result.deduplicatedBytes,
      objectCount: result.objectCount,
      referenceCount: result.referenceCount,
      sharedObjectCount: result.sharedObjectCount,
      bucketBytes: Map<String, int>.unmodifiable(result.bucketBytes),
    );
  }
}

/// [BlobImageCache] 的 ImageProvider 门面。
///
/// 解码走 [PaintingBinding.instantiateImageCodecWithSize] 标准回调 →
/// 自动纳入解码闸门的尺寸分档(小图旁路 / 大图过闸)。
@immutable
class BlobImageProvider extends ImageProvider<BlobImageProvider> {
  const BlobImageProvider(
    this.url, {
    required this.bucket,
    this.cacheKey,
    this.scale = 1.0,
    this.priority = DownloadPriority.normal,
    this.fallbackUrl,
  });

  final String url;
  final String bucket;

  /// 可选逻辑 key。不同 key 可以共享同一 URL 的磁盘 object。
  final String? cacheKey;
  final double scale;

  /// 调度提示，不参与图片内容身份。
  final DownloadPriority priority;
  final String? fallbackUrl;

  @override
  Future<BlobImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<BlobImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    BlobImageProvider key,
    ImageDecoderCallback decode,
  ) {
    // chunkEvents 驱动 Image.loadingBuilder / LazyImage 的确定值进度环
    // (与 CachedNetworkImageProvider 的 DownloadProgress 流同语义)。
    final chunkEvents = StreamController<ImageChunkEvent>();
    final cancellation = CancelToken();
    return CancelableImageStreamCompleter(
      cancellation: cancellation,
      codec: _loadAsync(key, decode, chunkEvents, cancellation),
      chunkEvents: chunkEvents.stream,
      scale: key.scale,
      debugLabel: 'BlobImageProvider(${key.url})',
      informationCollector: () => [
        DiagnosticsProperty<String>('URL', key.url),
        DiagnosticsProperty<String>('Bucket', key.bucket),
        if (key.cacheKey != null)
          DiagnosticsProperty<String>('Cache key', key.cacheKey!),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(
    BlobImageProvider key,
    ImageDecoderCallback decode,
    StreamController<ImageChunkEvent> chunkEvents,
    CancelToken cancellation,
  ) async {
    try {
      var refresh = false;
      for (var attempt = 0; ; attempt++) {
        Uint8List? bytes;
        try {
          bytes = await BlobImageCache.fetch(
            key.bucket,
            key.url,
            cacheKey: key.cacheKey,
            priority: key.priority,
            cancellation: cancellation,
            fallbackUrl: key.fallbackUrl,
            refresh: refresh,
            onProgress: (received, total) {
              if (chunkEvents.isClosed) return;
              chunkEvents.add(
                ImageChunkEvent(
                  cumulativeBytesLoaded: received,
                  expectedTotalBytes: total,
                ),
              );
            },
          );
          cancellation.throwIfCancellationRequested();
          // SVG 不交给位图解码器；把本次响应交给嗅探兜底，no-store 也只下载一次。
          if (SvgUtils.isSvgBytes(bytes)) throw SvgImageResponse(bytes);
          // 内容其实是 AVIF(后缀不是 .avif 的地址也可能返回 AVIF):Android
          // 上交给原生 libavif,不走会让 UI 线程等 IO 线程的系统解码器。
          if (bytesLookLikeAvif(bytes) && AndroidAvifDecoder.isAvailable) {
            final codec = await AndroidAvifDecoder.instantiateCodec(
              bytes,
              maxDim: AndroidAvifDecoder.maxDisplayDim,
            );
            if (codec != null) return codec;
          }
          final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
          if (cancellation.isCancelled) {
            buffer.dispose();
            cancellation.throwIfCancellationRequested();
          }
          return await decode(buffer);
        } catch (error) {
          if (cancellation.isCancelled) rethrow;
          final status = error is HttpStatusException ? error.statusCode : null;
          if (key.bucket != BlobImageCache.avatarBucket ||
              attempt >= 1 ||
              (status != null &&
                  status >= 400 &&
                  status < 500 &&
                  status != 408 &&
                  status != 429) ||
              (bytes != null && SvgUtils.isSvgBytes(bytes))) {
            rethrow;
          }
          refresh = bytes != null;
          await Future<void>.delayed(const Duration(milliseconds: 350));
        }
      }
    } catch (e) {
      // 失败结果不能留在 ImageCache,否则同 key 后续 Image 永久裂图
      // (与 cached_image.dart 的 evict 兜底同语义)。
      scheduleMicrotask(() {
        PaintingBinding.instance.imageCache.evict(key);
      });
      rethrow;
    } finally {
      unawaited(chunkEvents.close());
    }
  }

  @override
  bool operator ==(Object other) {
    if (other.runtimeType != runtimeType) return false;
    return other is BlobImageProvider &&
        other.url == url &&
        other.bucket == bucket &&
        other.cacheKey == cacheKey &&
        other.scale == scale &&
        other.fallbackUrl == fallbackUrl;
  }

  @override
  int get hashCode => Object.hash(url, bucket, cacheKey, scale, fallbackUrl);

  @override
  String toString() =>
      'BlobImageProvider("$url", bucket: $bucket, cacheKey: $cacheKey)';
}

/// 位图入口收到 SVG 时携带原始响应，供统一 SVG 渲染入口接管。
class SvgImageResponse implements Exception {
  const SvgImageResponse(this.bytes);
  final Uint8List bytes;

  @override
  String toString() => '图片响应为 SVG，需要矢量渲染';
}

/// 每个调用者持有一个租约，取消一个调用者不影响其他视图/保存任务。
class _ImageFlight {
  _ImageFlight(this.url);

  /// 该在途下载的 URL（不含 bucket）：清理引用时用于保护对应物理对象。
  final String url;
  final cancellation = CancelToken();
  late Future<Uint8List> future;
  final progress = <void Function(int, int?)>[];
  int users = 0;
  int received = 0;
  int? total;
  bool completed = false;

  Future<Uint8List> join(
    CancelToken? token,
    void Function(int, int?)? callback,
  ) async {
    users++;
    if (callback != null) progress.add(callback);
    try {
      if (token == null) return await future;
      token.throwIfCancellationRequested();
      return await Future.any([
        future,
        token.whenCancel.then<Uint8List>((error) => throw error),
      ]);
    } finally {
      users--;
      if (callback != null) progress.remove(callback);
      final remaining = total == null ? null : total! - received;
      // 接近 EOF 的小尾巴允许写入缓存，减少滚回重新下载；解码仍由消费者取消。
      final nearlyDone =
          remaining != null &&
          remaining >= 0 &&
          remaining <= 64 * 1024 &&
          received > 0;
      if (users == 0 && !completed && !nearlyDone) {
        cancellation.cancel('No download consumers');
      }
    }
  }
}
