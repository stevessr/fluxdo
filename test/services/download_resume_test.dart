import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/l10n/s.dart';
import 'package:fluxdo/models/download_item.dart';
import 'package:fluxdo/providers/download_provider.dart';
import 'package:fluxdo/services/download_service.dart';
import 'package:fluxdo/services/local_notification_service.dart'
    show navigatorKey;
import 'package:fluxdo/services/log/log_writer.dart';
import 'package:material_ui/material_ui.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePathProvider extends PathProviderPlatform {
  _FakePathProvider(this.downloadsPath, this.documentsPath);

  final String downloadsPath;
  final String documentsPath;

  @override
  Future<String?> getDownloadsPath() async => downloadsPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;
}

String? _header(RequestOptions options, String name) {
  for (final entry in options.headers.entries) {
    if (entry.key.toLowerCase() == name) return '${entry.value}';
  }
  return null;
}

class _ResumableAdapter implements HttpClientAdapter {
  _ResumableAdapter(this.bytes);

  final Uint8List bytes;
  final requests = <RequestOptions>[];
  int? failAfter = 400;
  bool supportRange = true;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final rangeHeader = _header(options, 'range');
    var start = 0;
    var status = 200;
    if (rangeHeader != null && supportRange) {
      final match = RegExp(r'^bytes=(\d+)-$').firstMatch(rangeHeader);
      if (match != null) {
        start = int.parse(match.group(1)!);
        status = 206;
      }
    }
    final headers = <String, List<String>>{
      'etag': ['"v1"'],
      'accept-ranges': ['bytes'],
      'content-length': ['${bytes.length - start}'],
      if (status == 206)
        'content-range': ['bytes $start-${bytes.length - 1}/${bytes.length}'],
    };
    final fail = requests.length == 1 ? failAfter : null;
    Stream<Uint8List> body() async* {
      final remaining = bytes.sublist(start);
      if (fail != null) {
        yield Uint8List.fromList(remaining.sublist(0, fail));
        throw const SocketException('connection reset');
      }
      for (var offset = 0; offset < remaining.length; offset += 256) {
        yield Uint8List.fromList(
          remaining.sublist(offset, min(offset + 256, remaining.length)),
        );
      }
    }

    return ResponseBody(body(), status, headers: headers);
  }

  @override
  void close({bool force = false}) {}
}

Future<void> _pumpApp(WidgetTester tester) => tester.pumpWidget(
  TranslationProvider(
    child: MaterialApp(
      navigatorKey: navigatorKey,
      home: const Scaffold(body: SizedBox.shrink()),
    ),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory sandbox;
  late PathProviderPlatform originalPathProvider;
  final bytes = Uint8List.fromList(List.generate(1000, (i) => i % 251));

  setUp(() async {
    sandbox = Directory.systemTemp.createTempSync('fluxdo-download-resume-');
    originalPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _FakePathProvider(
      '${sandbox.path}/Downloads',
      '${sandbox.path}/Documents',
    );
    DownloadService.debugIsIOSOverride = false;
    await LogWriter.initForTesting(Directory('${sandbox.path}/logs'));
  });

  tearDown(() async {
    PathProviderPlatform.instance = originalPathProvider;
    DownloadService.debugIsIOSOverride = null;
    await LogWriter.resetForTesting();
    if (sandbox.existsSync()) sandbox.deleteSync(recursive: true);
  });

  Future<SharedPreferences> freshPrefs() async {
    SharedPreferences.setMockInitialValues({});
    return SharedPreferences.getInstance();
  }

  testWidgets('失败后重启可从已有字节继续下载并完成文件', (tester) async {
    await _pumpApp(tester);
    final adapter = _ResumableAdapter(bytes);
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final service = DownloadService.forTesting(dio);
    final prefs = await freshPrefs();
    final notifier = DownloadNotifier(prefs, downloadService: service);
    late DownloadItem? first;
    await tester.runAsync(() async {
      first = await notifier.startDownload(
        url: 'https://example.org/archive.bin',
        suggestedFilename: 'archive.bin',
      );
    });
    expect(first?.status, DownloadItemStatus.failed);
    expect(first?.validator, '"v1"');
    expect(first?.partPath, isNotNull);
    expect(File(first!.partPath!).lengthSync(), 400);
    notifier.dispose();

    final restored = DownloadNotifier(prefs, downloadService: service);
    addTearDown(restored.dispose);
    expect(restored.state.single.status, DownloadItemStatus.failed);
    await tester.runAsync(() => restored.retry(restored.state.single));
    final item = restored.state.single;
    expect(item.status, DownloadItemStatus.completed);
    expect(item.progress, 1.0);
    expect(item.partPath, isNull);
    expect(File(item.savePath).readAsBytesSync(), bytes);
    expect(adapter.requests, hasLength(2));
    expect(_header(adapter.requests[1], 'range'), 'bytes=400-');
    expect(_header(adapter.requests[1], 'if-range'), '"v1"');
    expect(_header(adapter.requests[1], 'accept-encoding'), 'identity');
  });

  testWidgets('服务端忽略 Range 时从头覆盖，不拼接旧内容', (tester) async {
    await _pumpApp(tester);
    final adapter = _ResumableAdapter(bytes);
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final service = DownloadService.forTesting(dio);
    final prefs = await freshPrefs();
    final notifier = DownloadNotifier(prefs, downloadService: service);
    addTearDown(notifier.dispose);
    late DownloadItem? first;
    await tester.runAsync(() async {
      first = await notifier.startDownload(
        url: 'https://example.org/archive.bin',
        suggestedFilename: 'archive.bin',
      );
    });
    expect(first?.status, DownloadItemStatus.failed);
    adapter.supportRange = false;
    await tester.runAsync(() => notifier.retry(notifier.state.single));
    final item = notifier.state.single;
    expect(item.status, DownloadItemStatus.completed);
    expect(File(item.savePath).readAsBytesSync(), bytes);
    expect(_header(adapter.requests[1], 'range'), 'bytes=400-');
  });

  testWidgets('插件传输入口失败后复用条目续传并校验摘要', (tester) async {
    await _pumpApp(tester);
    final sha = sha256.convert(bytes).toString();
    final adapter = _ResumableAdapter(bytes);
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final service = DownloadService.forTesting(dio);
    final prefs = await freshPrefs();
    var fetches = 0;
    final seen = <({int? from, String? ifRange})>[];
    final notifier = DownloadNotifier(
      prefs,
      downloadService: service,
      transportFetcher: (transport) => transport == DownloadTransport.plugin
          ? (uri, {from, ifRange, cancelToken}) async {
              fetches++;
              seen.add((from: from, ifRange: ifRange));
              final start = from ?? 0;
              final status = from == null ? 200 : 206;
              Stream<List<int>> body() async* {
                final remaining = bytes.sublist(start);
                if (fetches == 1) {
                  yield Uint8List.fromList(remaining.sublist(0, 400));
                  throw const SocketException('connection reset');
                }
                yield Uint8List.fromList(remaining);
              }

              return DownloadStreamResponse(
                status: status,
                headers: {
                  'etag': '"plugin-v1"',
                  'content-length': '${bytes.length - start}',
                  if (status == 206)
                    'content-range':
                        'bytes $start-${bytes.length - 1}/${bytes.length}',
                },
                body: body(),
              );
            }
          : null,
    );
    addTearDown(notifier.dispose);
    late DownloadItem? item;
    await tester.runAsync(() async {
      item = await notifier.downloadResumable(
        url: 'https://example.org/plugin.fluxplugin',
        fileName: 'plugin.fluxplugin',
        transport: DownloadTransport.plugin,
        expectedSha256: sha,
      );
    });
    expect(item?.status, DownloadItemStatus.failed);
    expect(item?.transport, DownloadTransport.plugin);
    late DownloadItem? reused;
    await tester.runAsync(() async {
      reused = await notifier.downloadResumable(
        url: 'https://example.org/plugin.fluxplugin',
        fileName: 'plugin.fluxplugin',
        transport: DownloadTransport.plugin,
        expectedSha256: sha,
      );
    });
    expect(reused?.id, item?.id);
    expect(reused?.status, DownloadItemStatus.completed);
    expect(File(reused!.savePath).readAsBytesSync(), bytes);
    expect(fetches, 2);
    expect(seen[1].from, 400);
    expect(seen[1].ifRange, '"plugin-v1"');
  });
}
