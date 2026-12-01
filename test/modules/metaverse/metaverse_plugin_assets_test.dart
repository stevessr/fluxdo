import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_assets.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_installer.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_network.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_store.dart';
import 'package:fluxdo/modules/metaverse/plugin/ui/metaverse_widget_library.dart';

class _FailingNetwork implements MetaversePluginNetwork {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Uint8List _png() => Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 1, 2, 3, 4,
]);

Map<String, Object?> _manifest() => {
  'schema': 12, 'apiVersion': 2,
  'id': 'com.example.art', 'name': '素材示例', 'version': '1.0.0',
  'author': '示例作者', 'script': 'main.js', 'ui': 'ui.rfwtxt',
  'permissions': {'network': []},
  'pages': [
    {'id': 'main', 'title': '主页', 'widget': 'Page'},
  ],
};

void main() {
  test('解析合法素材并生成可引用名称', () {
    final set = MetaversePluginAssetSet.parse({
      'banner': base64.encode(_png()),
    });
    expect(set.length, 1);
    expect(set.resolve('banner'), isNotNull);
    expect(set.resolve('missing'), isNull);
    expect(MetaversePluginAssetSet.urlScheme, 'asset:');
  });

  test('名称、数量、体积与内容嗅探越界即拒绝', () {
    final png = base64.encode(_png());
    // 名称非法
    expect(
      () => MetaversePluginAssetSet.parse({'Banner!': png}),
      throwsFormatException,
    );
    // 文本伪装图片
    expect(
      () => MetaversePluginAssetSet.parse({
        'note': base64.encode(utf8.encode('hello world')),
      }),
      throwsFormatException,
    );
    // 数量超限
    expect(
      () => MetaversePluginAssetSet.parse({
        for (var i = 0; i < 33; i++) 'a$i': png,
      }),
      throwsFormatException,
    );
    // 单文件超限
    final big = Uint8List.fromList([..._png(), ...Uint8List(513 * 1024)]);
    expect(
      () => MetaversePluginAssetSet.parse({'big': base64.encode(big)}),
      throwsFormatException,
    );
  });

  test('JSON 往返保持字节一致', () {
    final set = MetaversePluginAssetSet.parse({'art': base64.encode(_png())});
    final restored = MetaversePluginAssetSet.fromJson(set.toJson());
    expect(restored, set);
    expect(restored.resolve('art'), set.resolve('art'));
  });

  test('安装器读取包内 assets 并校验非法值', () async {
    final manifest = _manifest();
    final stream = Stream<List<int>>.value(
      utf8.encode(jsonEncode({
        'manifest': manifest,
        'files': {
          'ui.rfwtxt': 'import fluxdo; widget Page = Gap();',
          'main.js': "fluxdo.on('page.open', () => {});",
        },
        'assets': {'banner': base64.encode(_png())},
      })),
    );
    final installer = MetaversePluginInstaller(network: _FailingNetwork());
    final package = await installer.importBundle(stream);
    expect(package.assets.length, 1);
    expect(package.assets.resolve('banner'), isNotNull);

    final bad = Stream<List<int>>.value(
      utf8.encode(jsonEncode({
        'manifest': manifest,
        'files': {
          'ui.rfwtxt': 'import fluxdo; widget Page = Gap();',
          'main.js': "fluxdo.on('page.open', () => {});",
        },
        'assets': {'evil': base64.encode(utf8.encode('<script>'))},
      })),
    );
    await expectLater(
      installer.importBundle(bad),
      throwsA(isA<MetaversePluginInstallException>()),
    );
  });

  test('界面只把 asset: 前缀识别为自带素材', () {
    expect(metaverseAssetNameOf('asset:banner'), 'banner');
    expect(metaverseAssetNameOf('asset:logo_v2.svg'), 'logo_v2.svg');
    expect(metaverseAssetNameOf('https://example.com/a.png'), isNull);
    expect(metaverseAssetNameOf('asset:../secret'), isNull);
    expect(metaverseAssetNameOf('asset:'), isNull);
    expect(metaverseAssetNameOf('asset:Logo'), isNull);
  });

  test('素材纳入代码版本摘要，写入后可按修订读回', () async {
    final code = (ui: 'import fluxdo; widget Page = Gap();', script: '');
    final assets = MetaversePluginAssetSet.parse({'art': base64.encode(_png())});
    final withAssets = MetaversePluginStore.revisionOf(code, assets);
    expect(withAssets, isNot(MetaversePluginStore.revisionOf(code)));
    expect(
      MetaversePluginStore.revisionOf(code, assets),
      MetaversePluginStore.revisionOf(code, MetaversePluginAssetSet.fromJson(assets.toJson())),
    );
    expect(assets, MetaversePluginAssetSet.fromJson(assets.toJson()));
  });
}
