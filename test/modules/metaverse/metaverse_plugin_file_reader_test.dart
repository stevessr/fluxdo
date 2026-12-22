import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_file_queue.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_file_reader.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_file_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final contentUri = Uri.parse('content://documents/document/123');
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(MetaversePluginFileReader.channel, null);
  });

  Future<File> temporaryFile() async {
    final directory = await Directory.systemTemp.createTemp(
      'fluxdo_plugin_file_',
    );
    addTearDown(() => directory.delete(recursive: true));
    return File('${directory.path}/插件 #1.fluxplugin');
  }

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  ]) {
    test('授权资源包经平台暂存后分块读取并清理 $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      final uri = platform == TargetPlatform.android
          ? contentUri
          : Uri.parse('file:///Documents/%E6%8F%92%E4%BB%B6.fluxplugin');
      final file = await temporaryFile();
      const header = [0x50, 0x4B, 0x03, 0x04];
      const size = 3 * 1024 * 1024;
      final handle = await file.open(mode: FileMode.write);
      try {
        await handle.writeFrom(header);
        await handle.truncate(size);
      } finally {
        await handle.close();
      }
      messenger.setMockMethodCallHandler(MetaversePluginFileReader.channel, (
        call,
      ) async {
        expect(call.method, 'copyFileToCache');
        expect(call.arguments, uri.toString());
        return file.path;
      });
      var length = 0;
      var chunkCount = 0;
      await for (final chunk in MetaversePluginFileReader.read(uri)) {
        if (chunkCount == 0) expect(chunk.take(header.length), header);
        length += chunk.length;
        chunkCount++;
      }
      expect(length, size);
      expect(chunkCount, greaterThan(1));
      expect(await file.exists(), isFalse);
    });
  }

  test('旧 runner 未实现暂存时沿用字节接口', () async {
    final methods = <String>[];
    messenger.setMockMethodCallHandler(MetaversePluginFileReader.channel, (
      call,
    ) async {
      methods.add(call.method);
      expect(call.arguments, contentUri.toString());
      if (call.method == 'copyFileToCache') throw MissingPluginException();
      expect(call.method, 'readFile');
      return Uint8List.fromList([1, 2, 3]);
    });
    expect(await MetaversePluginFileReader.read(contentUri).single, [1, 2, 3]);
    expect(methods, ['copyFileToCache', 'readFile']);
  });

  test('读取过首块后取消会清理暂存文件', () async {
    final file = await temporaryFile();
    await file.writeAsBytes([1, 2, 3]);
    messenger.setMockMethodCallHandler(
      MetaversePluginFileReader.channel,
      (_) async => file.path,
    );
    expect(await MetaversePluginFileReader.read(contentUri).first, [1, 2, 3]);
    expect(await file.exists(), isFalse);
  });

  test('复制期间取消会清理稍后返回的暂存文件', () async {
    final file = await temporaryFile();
    await file.writeAsBytes([1, 2, 3]);
    final copying = Completer<void>();
    final response = Completer<String>();
    messenger.setMockMethodCallHandler(MetaversePluginFileReader.channel, (
      _,
    ) async {
      copying.complete();
      return response.future;
    });
    final subscription = MetaversePluginFileReader.read(contentUri)
        .listen((_) => fail('取消后不应交付字节'));
    await copying.future;
    final cancelled = subscription.cancel();
    response.complete(file.path);
    await cancelled;
    expect(await file.exists(), isFalse);
  });

  test('暂存文件已消失时传播读取错误', () async {
    final file = await temporaryFile();
    messenger.setMockMethodCallHandler(
      MetaversePluginFileReader.channel,
      (_) async => file.path,
    );
    await expectLater(
      MetaversePluginFileReader.read(contentUri).drain<void>(),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('平台拒绝权限时向安装队列传播错误', () async {
    messenger.setMockMethodCallHandler(MetaversePluginFileReader.channel, (
      call,
    ) async {
      expect(call.method, 'copyFileToCache');
      throw PlatformException(code: 'plugin_file_read', message: 'denied');
    });
    await expectLater(
      MetaversePluginFileReader.read(contentUri).drain<void>(),
      throwsA(isA<PlatformException>()),
    );
  });

  test('桌面文件使用本地流，中文、空格及井号路径可读取', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final dir = await Directory.systemTemp.createTemp('fluxdo_plugin_file_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/插件 #1.fluxplugin');
    await file.writeAsBytes([1, 2, 3]);
    final bytes = await MetaversePluginFileReader.read(file.uri)
        .expand((value) => value)
        .toList();
    expect(bytes, [1, 2, 3]);
    expect(await file.exists(), isTrue);
  });

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    test('Apple 平台携带 token 透传结构化暂存参数，支持并发双读与读中 release ($platform)', () async {
      debugDefaultTargetPlatformOverride = platform;
      final uri = Uri.parse(
        'file:///Documents/%E6%B5%8B%E8%AF%95%20100%25.fluxplugin',
      );
      const token = 'tok-concurrent-1';
      final firstFile = await temporaryFile();
      final secondFile = await temporaryFile();
      await firstFile.writeAsBytes([10, 20]);
      await secondFile.writeAsBytes([30, 40]);
      final pendingCopies = <Completer<String>>[];
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(MetaversePluginFileReader.channel, (
        call,
      ) async {
        calls.add(call);
        if (call.method == 'copyFileToCache') {
          expect(call.arguments, {'uri': uri.toString(), 'token': token});
          final completer = Completer<String>();
          pendingCopies.add(completer);
          return completer.future;
        }
        if (call.method == 'releaseFile') {
          expect(call.arguments, {'uri': uri.toString(), 'token': token});
          return null;
        }
        return null;
      });

      final firstRead = MetaversePluginFileReader.read(
        uri,
        token: token,
      ).single;
      final secondRead = MetaversePluginFileReader.read(
        uri,
        token: token,
      ).single;
      await Future<void>.delayed(Duration.zero);
      expect(pendingCopies, hasLength(2));

      // 读中触发 releaseFile，两个在途暂存各自完成并取得完整字节。
      await MetaversePluginFileService.releaseFileForPlatform(
        MetaversePluginFileEntry(uri: uri, token: token),
      );
      pendingCopies[0].complete(firstFile.path);
      pendingCopies[1].complete(secondFile.path);
      expect(await firstRead, [10, 20]);
      expect(await secondRead, [30, 40]);
      expect(calls.map((c) => c.method).toList(), [
        'copyFileToCache',
        'copyFileToCache',
        'releaseFile',
      ]);
      expect(await firstFile.exists(), isFalse);
      expect(await secondFile.exists(), isFalse);
    });
  }

  test('Android content URI 即使传入 token 仍沿用原有纯 URI 字符串协议', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final uri = Uri.parse('content://documents/document/99');
    final file = await temporaryFile();
    await file.writeAsBytes([7, 8]);
    messenger.setMockMethodCallHandler(MetaversePluginFileReader.channel, (
      call,
    ) async {
      expect(call.method, 'copyFileToCache');
      expect(call.arguments, uri.toString());
      return file.path;
    });
    expect(
      await MetaversePluginFileReader.read(uri, token: 'ignored').single,
      [7, 8],
    );
    expect(await file.exists(), isFalse);
  });
}
