import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_assets.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_icons.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_installer.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_manifest.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_network.dart';
import 'package:fluxdo/modules/metaverse/plugin/metaverse_plugin_store.dart';
import 'package:fluxdo/modules/metaverse/plugin/ui/metaverse_widget_library.dart';
import 'package:fluxdo/services/storage/secret_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  test('读取旧磁盘修订并能固定读取同时携带素材和图标的新修订', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final root = await Directory.systemTemp.createTemp('metaverse-assets-');
    addTearDown(() => root.delete(recursive: true));
    final store = MetaversePluginStore(
      preferences: preferences,
      secretStore: InMemorySecretStore(),
      rootDirectory: () async => root,
    );
    final manifest = MetaversePluginManifest.parse(_manifest());
    final dir = await Directory('${root.path}/${manifest.id}').create();
    const code = (ui: 'import fluxdo; widget Page = Gap();', script: '');
    final png = base64.encode(_png());
    final assets = MetaversePluginAssetSet.parse({'zebra': png, 'art': png});
    const svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'
        '<rect width="24" height="24" fill="currentColor"/></svg>';
    final icons = MetaversePluginIconSet.parse({
      'local:art': {'svg': svg, 'monochrome': true},
    });

    final revisions = <String>[];
    for (final (hasAssets, hasIcons) in [(false, false), (true, false), (false, true)]) {
      // 用合并前的磁盘格式生成文件和摘要，不依赖新版写入逻辑。
      final encoded = jsonEncode({
        'ui': code.ui,
        'script': code.script,
        if (hasAssets) 'assets': {'zebra': png, 'art': png},
        if (hasIcons) 'icons': {
          'local:art': {'svg': svg, 'monochrome': true},
        },
      });
      final revision = sha256.convert(utf8.encode(encoded)).toString();
      revisions.add(revision);
      await File('${dir.path}/code-$revision.json').writeAsString(encoded);
      final bundle = await store.readCodeBundle(manifest.id, revision: revision);
      expect(bundle.code, code);
      expect(bundle.assets, hasAssets ? assets : const MetaversePluginAssetSet.empty());
      expect(bundle.icons, hasIcons ? icons : const MetaversePluginIconSet.empty());
    }

    await store.saveIndex([
      InstalledMetaversePlugin(manifest: manifest, source: 'local', codeRevision: revisions[1]),
    ]);
    final revision = MetaversePluginStore.revisionOf(code, assets: assets, icons: icons);
    expect(revisions, isNot(contains(revision)));
    await store.writeCode(manifest.id, code, assets: assets, icons: icons);

    final installed = await store.readCodeBundle(manifest.id);
    expect(installed.assets, assets);
    expect(installed.icons.isEmpty, isTrue);
    final mixed = await store.readCodeBundle(manifest.id, revision: revision);
    expect(mixed, (code: code, assets: assets, icons: icons));
  });
}
