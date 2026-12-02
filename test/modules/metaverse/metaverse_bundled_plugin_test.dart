import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('应用资源不包含第三方插件或独立生成器素材', () async {
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    final assets = manifest.listAssets();
    expect(assets.where((path) => path.startsWith('plugins/')), isEmpty);
    expect(assets.where((path) => path.contains('/images/avater/')), isEmpty);
  });
}
