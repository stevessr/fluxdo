import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo/modules/metaverse/builtin/linux_do_balance_services.dart';
import 'package:fluxdo/modules/metaverse/builtin/stevessr_generator_service.dart';
import 'package:fluxdo/modules/metaverse/metaverse_registry.dart';
import 'package:fluxdo/models/user.dart';
import 'package:fluxdo/providers/core_providers.dart';
import 'package:fluxdo/providers/theme_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Anonymous extends CurrentUserNotifier {
  @override
  User? build() => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(prefs),
        currentUserProvider.overrideWith(_Anonymous.new),
      ],
    );
    addTearDown(container.dispose);
  });

  test('内置生成器作为官方服务注册，不属于第三方', () {
    const service = StevessrGeneratorMetaverseService();
    expect(service.id, 'stevessr_generator');
    expect(service.isThirdParty, isFalse);
    expect(service.canRemove, isFalse);
    expect(service.linkRules, isEmpty);
    expect(
      builtinMetaverseServices.whereType<StevessrGeneratorMetaverseService>(),
      hasLength(1),
    );
  });

  test('服务开关按账号作用域持久化，停用后回到未开启', () async {
    const service = StevessrGeneratorMetaverseService();
    expect(service.isEnabled(container), isFalse);

    await setMetaverseServiceEnabled(
      container,
      StevessrGeneratorMetaverseService.enabledKey,
      true,
    );
    expect(service.isEnabled(container), isTrue);

    await service.disable(container);
    expect(service.isEnabled(container), isFalse);
  });
}
