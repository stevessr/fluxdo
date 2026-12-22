import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/l10n/s.dart';
import 'package:fluxdo/models/download_item.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_downloader.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_installer.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_network.dart';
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

class _StreamAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (options.uri.host == 'github.com') {
      return ResponseBody.fromString(
        '',
        302,
        headers: {
          'location': ['https://cdn.example.com/release.fluxplugin'],
        },
      );
    }
    final range = _header(options, 'range');
    final start = range == null
        ? 0
        : int.parse(RegExp(r'^bytes=(\d+)-$').firstMatch(range)!.group(1)!);
    final payload = List.generate(20, (i) => i).sublist(start);
    return ResponseBody(
      Stream.value(Uint8List.fromList(payload)),
      start > 0 ? 206 : 200,
      headers: {
        'content-range': ['bytes $start-19/20'],
        'etag': ['"v1"'],
        'content-length': ['${20 - start}'],
      },
    );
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

  setUp(() async {
    sandbox = Directory.systemTemp.createTempSync('fluxdo-plugin-dl-');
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

  test('插件网络流式下载跟随重定向并透传 Range 与 If-Range', () async {
    final adapter = _StreamAdapter();
    final network = MetaversePluginNetwork(
      dio: Dio()..httpClientAdapter = adapter,
      useNetworkCore: () => false,
      lookup: (_) async => [InternetAddress('1.2.3.4')],
    );
    addTearDown(network.dispose);
    final response = await network.downloadResourceStream(
      Uri.parse('https://github.com/example/release.fluxplugin'),
      maxBytes: 1024,
      from: 10,
      ifRange: '"v1"',
    );
    expect(response.status, 206);
    expect(response.headers['content-range'], 'bytes 10-19/20');
    final bytes = <int>[];
    await for (final chunk in response.body) {
      bytes.addAll(chunk);
    }
    expect(bytes, List.generate(20, (i) => i).sublist(10));
    expect(adapter.requests, hasLength(2));
    expect(adapter.requests[1].uri.host, 'cdn.example.com');
    expect(_header(adapter.requests[1], 'range'), 'bytes=10-');
    expect(_header(adapter.requests[1], 'if-range'), '"v1"');
    expect(_header(adapter.requests[1], 'accept-encoding'), 'identity');
  });

  testWidgets('插件包下载委托给下载列表并可复用已完成条目', (tester) async {
    await _pumpApp(tester);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final manifest = jsonDecode(
      File('test/fixtures/metaverse/ld-store/plugin.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final bundle = utf8.encode(
      jsonEncode({
        'manifest': manifest,
        'files': {
          'main.js': File('test/fixtures/metaverse/ld-store/main.js')
              .readAsStringSync(),
          'ui.rfwtxt': File('test/fixtures/metaverse/ld-store/ui.rfwtxt')
              .readAsStringSync(),
        },
      }),
    );
    final expected = sha256.convert(bundle).toString();
    var fetches = 0;
    final dio = Dio();
    addTearDown(() => dio.close(force: true));
    final notifier = DownloadNotifier(
      prefs,
      downloadService: DownloadService.forTesting(dio),
      transportFetcher: (transport) => transport == DownloadTransport.plugin
          ? (uri, {from, ifRange, cancelToken}) async {
              fetches++;
              final start = from ?? 0;
              return DownloadStreamResponse(
                status: from == null ? 200 : 206,
                headers: {
                  'content-length': '${bundle.length - start}',
                  if (from != null)
                    'content-range':
                        'bytes $start-${bundle.length - 1}/${bundle.length}',
                },
                body: Stream.value(Uint8List.fromList(bundle.sublist(start))),
              );
            }
          : null,
    );
    addTearDown(notifier.dispose);
    final downloader = MetaversePluginDownloader(
      network: MetaversePluginNetwork(),
      reservedHosts: const [],
      downloads: notifier,
    );
    late MetaversePluginPackage package;
    await tester.runAsync(() async {
      package = (await downloader.downloadBundle(
        uri: Uri.parse('https://example.org/releases/ld-store.fluxplugin'),
        source: 'https://example.org/index.json',
        fileName: 'ld-store.fluxplugin',
        maxBytes: 2 * 1024 * 1024,
        expectedDigest: expected,
      )).package;
    });
    expect(package.manifest.id, manifest['id']);
    final item = notifier.state.single;
    expect(item.status, DownloadItemStatus.completed);
    expect(item.transport, DownloadTransport.plugin);
    expect(item.fileName, 'ld-store.fluxplugin');
    expect(File(item.savePath).readAsBytesSync(), bundle);
    await tester.runAsync(
      () => downloader.downloadBundle(
        uri: Uri.parse('https://example.org/releases/ld-store.fluxplugin'),
        source: 'https://example.org/index.json',
        fileName: 'ld-store.fluxplugin',
        maxBytes: 2 * 1024 * 1024,
        expectedDigest: expected,
      ),
    );
    expect(fetches, 1);
  });
}
