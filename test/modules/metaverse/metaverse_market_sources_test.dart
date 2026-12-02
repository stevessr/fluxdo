import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/modules/metaverse/market/metaverse_market_catalog.dart';
import 'package:fluxdo/modules/metaverse/market/metaverse_market_provider.dart';
import 'package:fluxdo/providers/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<ProviderContainer> _container(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  final prefs = await SharedPreferences.getInstance();
  final container = ProviderContainer(
    overrides: [sharedPreferencesProvider.overrideWithValue(prefs)],
  );
  addTearDown(container.dispose);
  return container;
}

String _sources(List<MetaverseMarketSource> sources) => jsonEncode([
  for (final source in sources) source.toJson(),
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('首次使用同时收录官方目录和本 fork 目录', () async {
    final container = await _container({});
    final market = container.read(metaverseMarketProvider);
    expect(
      market.sources.map((s) => s.url),
      [MetaverseMarketSource.defaultUrl, MetaverseMarketSource.forkUrl],
    );
    expect(market.sources.every((s) => s.enabled), isTrue);
    expect(market.sources.last.displayName, 'stevessr/fluxdo-plugins');
  });

  test('未改动旧单默认源时迁移为双目录', () async {
    final container = await _container({
      'metaverse_market_sources_v1': _sources(const [
        MetaverseMarketSource(MetaverseMarketSource.defaultUrl),
      ]),
    });
    expect(
      container.read(metaverseMarketProvider).sources.map((s) => s.url),
      [MetaverseMarketSource.defaultUrl, MetaverseMarketSource.forkUrl],
    );
  });

  test('用户调整过市场源后迁移不重新加入已移除的目录', () async {
    final container = await _container({
      'metaverse_market_sources_v1': _sources(const [
        MetaverseMarketSource('https://example.org/index.json'),
      ]),
    });
    expect(
      container.read(metaverseMarketProvider).sources.map((s) => s.url),
      ['https://example.org/index.json'],
    );
  });

  test('已保存的 v2 目录配置优先于默认值', () async {
    final container = await _container({
      'metaverse_market_sources_v2': _sources(const [
        MetaverseMarketSource(
          MetaverseMarketSource.forkUrl,
          enabled: false,
        ),
      ]),
    });
    final sources = container.read(metaverseMarketProvider).sources;
    expect(sources.map((s) => s.url), [MetaverseMarketSource.forkUrl]);
    expect(sources.single.enabled, isFalse);
  });
}
