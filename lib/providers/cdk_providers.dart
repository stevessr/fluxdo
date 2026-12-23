import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/cdk_user_info.dart';
import '../services/account_manager.dart';
import '../services/auth_session.dart';
import '../services/cdk_oauth_service.dart';
import '../services/network/exceptions/oauth_exception.dart';
import 'core_providers.dart';

final cdkOAuthServiceProvider = Provider((ref) => CdkOAuthService());

final cdkUserInfoProvider =
    AsyncNotifierProvider<CdkUserInfoNotifier, CdkUserInfo?>(() {
      return CdkUserInfoNotifier();
    });

class CdkUserInfoNotifier extends AsyncNotifier<CdkUserInfo?> {
  static const String _cacheKey = 'cdk_user_info';

  /// 开关状态的存储键。元宇宙页与卡片都按这个键读写。
  static const String enabledKey = 'cdk_enabled';
  static const String cachedUsernameKey = 'cdk_user_info_username';

  // 防止 build() 与 refresh() 在同一账号内并发触发同接口；future 同时绑定
  // username + AuthSession generation，切换账号后绝不复用旧请求。
  Future<CdkUserInfo?>? _inFlightFetch;
  String? _inFlightUsername;
  int? _inFlightGeneration;
  int _requestGeneration = 0;

  // 记录当前业务会话内已由服务端 user-info 实时核验过的账号；
  // 断网回退的历史缓存仅用于界面展示，不能作为领取提交前的身份凭证。
  String? _verifiedUsername;
  int? _verifiedAuthGeneration;
  int? _verifiedRequestGeneration;

  static String scopedKey(String baseKey, String username) =>
      AccountManager.accountScopedKey(baseKey, username);

  /// 读取账号作用域下的启用开关。
  ///
  /// 作用域键存在时只认作用域键；缺失时兼容旧版本写入的全局键，避免升级后
  /// 已开启的服务被当成未开启。首次 build 会把旧全局键迁移到作用域键。
  static bool isEnabled(SharedPreferences prefs, String? username) {
    if (username == null || username.isEmpty) {
      return prefs.getBool(enabledKey) ?? false;
    }
    final scoped = prefs.getBool(scopedKey(enabledKey, username));
    if (scoped != null) return scoped;
    final legacyUser = prefs.getString(cachedUsernameKey);
    if (legacyUser != null && legacyUser != username) return false;
    return prefs.getBool(enabledKey) ?? false;
  }

  /// 当前账号是否有可直接放行客户端的缓存身份（兼容旧全局键）。
  static bool hasCachedUsername(SharedPreferences prefs, String username) {
    final scoped = prefs.getString(scopedKey(cachedUsernameKey, username));
    if (scoped != null) return scoped == username;
    return prefs.getString(cachedUsernameKey) == username;
  }

  bool isLiveVerifiedFor(String username) =>
      _verifiedUsername == username &&
      _verifiedAuthGeneration == AuthSession().generation &&
      _verifiedRequestGeneration == _requestGeneration;

  void _clearLiveVerification() {
    _verifiedUsername = null;
    _verifiedAuthGeneration = null;
    _verifiedRequestGeneration = null;
  }

  Future<String?> _currentUsername() async {
    // currentUserProvider 已解析出身份（含明确的未登录 null）时直接使用，
    // 避免在账号切换/测试环境里额外触发安全存储的平台通道读取。
    final state = ref.read(currentUserProvider);
    if (state.hasValue) return state.value?.username;
    final stored = await ref
        .read(discourseServiceProvider)
        .getCurrentUsername();
    if (stored != null && stored.isNotEmpty) return stored;
    // 安全存储为空（未登录或测试环境）时退回 currentUser provider 的
    // 已加载值；已登录账号仍以安全存储为准，避免切换窗口内旧值泄漏。
    return (await ref.read(currentUserProvider.future))?.username;
  }

  Future<void> _migrateLegacy(SharedPreferences prefs, String username) async {
    final scopedEnabledKey = scopedKey(enabledKey, username);
    final cacheKey = scopedKey(_cacheKey, username);
    final cacheUserKey = scopedKey(cachedUsernameKey, username);
    if (prefs.containsKey(scopedEnabledKey) ||
        prefs.containsKey(cacheKey) ||
        prefs.containsKey(cacheUserKey)) {
      return;
    }

    // 历史版本只有一份全局值；首次看到当前账号时迁移一次，之后只读
    // scoped key，避免旧全局值继续污染其它账号。
    final legacyUser = prefs.getString(cachedUsernameKey);
    final legacyCacheUserMatches = legacyUser == null || legacyUser == username;
    if (legacyCacheUserMatches) {
      final legacyEnabled = prefs.getBool(enabledKey);
      final legacyCache = prefs.getString(_cacheKey);
      if (legacyEnabled != null) {
        await prefs.setBool(scopedEnabledKey, legacyEnabled);
      }
      if (legacyCache != null) await prefs.setString(cacheKey, legacyCache);
      if (legacyUser != null) await prefs.setString(cacheUserKey, username);
    }
    await Future.wait([
      prefs.remove(enabledKey),
      prefs.remove(_cacheKey),
      prefs.remove(cachedUsernameKey),
    ]);
  }

  @override
  Future<CdkUserInfo?> build() async {
    _clearLiveVerification();
    final authGeneration = AuthSession().generation;
    final requestGeneration = _requestGeneration;
    final service = ref.read(cdkOAuthServiceProvider);
    ref.onDispose(() {
      _requestGeneration++;
      _inFlightFetch = null;
      _inFlightUsername = null;
      _inFlightGeneration = null;
      _clearLiveVerification();
      service.cancelPendingRequests();
    });
    final prefs = await SharedPreferences.getInstance();
    // watch username 使切换后重新读取，但 identity 以安全存储为准，避免
    // currentUser provider 的旧值在切换窗口内泄漏 CDK 内容。
    ref.watch(currentUserProvider.select((value) => value.value?.username));
    final username = await _currentUsername();
    if (!AuthSession().isValid(authGeneration) ||
        requestGeneration != _requestGeneration ||
        username == null ||
        username.isEmpty) {
      return null;
    }
    await _migrateLegacy(prefs, username);
    if (!AuthSession().isValid(authGeneration) ||
        requestGeneration != _requestGeneration ||
        await _currentUsername() != username) {
      return null;
    }
    final enabled = prefs.getBool(scopedKey(enabledKey, username)) ?? false;
    if (!enabled) return null;

    CdkUserInfo? cachedInfo;
    final cached = prefs.getString(scopedKey(_cacheKey, username));
    if (cached != null) {
      try {
        final cachedUser = prefs.getString(
          scopedKey(cachedUsernameKey, username),
        );
        if (cachedUser == username) {
          final decoded = CdkUserInfo.fromJson(
            jsonDecode(cached) as Map<String, dynamic>,
          );
          if (decoded.username == username) cachedInfo = decoded;
        }
      } catch (_) {
        // 缓存损坏，忽略
      }
    }

    try {
      return await _fetchUserInfo(username, authGeneration, requestGeneration);
    } on OAuthExpiredException catch (_) {
      if (!ref.mounted ||
          requestGeneration != _requestGeneration ||
          !AuthSession().isValid(authGeneration)) {
        return null;
      }
      _clearLiveVerification();
      // 授权过期：清除缓存，让错误状态透传到 UI
      await _clearCache(prefs, username);
      rethrow;
    } catch (e) {
      if (!ref.mounted ||
          requestGeneration != _requestGeneration ||
          !AuthSession().isValid(authGeneration)) {
        return null;
      }
      if (OAuthErrorPolicy.isCfChallenge(e)) rethrow;
      if (cachedInfo != null) return cachedInfo;
      rethrow;
    }
  }

  Future<CdkUserInfo?> _fetchUserInfo(
    String username,
    int authGeneration,
    int requestGeneration,
  ) {
    if (_inFlightFetch != null &&
        _inFlightUsername == username &&
        _inFlightGeneration == authGeneration) {
      return _inFlightFetch!;
    }
    // 发起新一轮在线查询时立即作废旧核验标记，确保在途刷新未返回前
    // 领取核验必须等待本次最新结果，若返回 401 则同步拦截领取。
    _clearLiveVerification();
    late final Future<CdkUserInfo?> request;
    request = _doFetchUserInfo(username, authGeneration, requestGeneration)
        .whenComplete(() {
          if (identical(_inFlightFetch, request)) {
            _inFlightFetch = null;
            _inFlightUsername = null;
            _inFlightGeneration = null;
          }
        });
    _inFlightFetch = request;
    _inFlightUsername = username;
    _inFlightGeneration = authGeneration;
    return request;
  }

  Future<CdkUserInfo?> _doFetchUserInfo(
    String username,
    int authGeneration,
    int requestGeneration,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    if (!AuthSession().isValid(authGeneration) ||
        requestGeneration != _requestGeneration ||
        await _currentUsername() != username ||
        !(prefs.getBool(scopedKey(enabledKey, username)) ?? false)) {
      return null;
    }

    final currentUser = await ref.read(currentUserProvider.future);
    if (!AuthSession().isValid(authGeneration) ||
        requestGeneration != _requestGeneration ||
        currentUser?.username != username ||
        await _currentUsername() != username) {
      return null;
    }

    // 统一从 provider 取服务实例：测试覆盖与请求取消都经此通道。
    final userInfo = await ref
        .read(cdkOAuthServiceProvider)
        .getUserInfo(expectedUsername: username);
    if (!AuthSession().isValid(authGeneration) ||
        requestGeneration != _requestGeneration ||
        await _currentUsername() != username ||
        !(prefs.getBool(scopedKey(enabledKey, username)) ?? false)) {
      return null;
    }
    if (userInfo != null && userInfo.username == username) {
      _verifiedUsername = userInfo.username;
      _verifiedAuthGeneration = authGeneration;
      _verifiedRequestGeneration = requestGeneration;
      await prefs.setString(
        scopedKey(_cacheKey, username),
        jsonEncode(userInfo.toJson()),
      );
      await prefs.setString(scopedKey(cachedUsernameKey, username), username);
      return userInfo;
    }
    // 服务端回了另一个账号的数据时，宁可丢弃也不让它落缓存。
    return null;
  }

  Future<void> _recordExpired(
    OAuthExpiredException error,
    StackTrace st, {
    required int expectedGeneration,
    required String? username,
  }) async {
    if (!ref.mounted || expectedGeneration != _requestGeneration) return;
    _clearLiveVerification();
    final prefs = await SharedPreferences.getInstance();
    if (!ref.mounted || expectedGeneration != _requestGeneration) return;
    if (username != null && username.isNotEmpty) {
      await _clearCache(prefs, username);
    } else {
      await _clearLegacyCache(prefs);
    }
    if (ref.mounted && expectedGeneration == _requestGeneration) {
      state = AsyncValue.error(error, st);
    }
  }

  /// 提交领取前确保当前业务会话已由服务端实时确认归属 [expectedUsername]。
  ///
  /// 优先等待任何在途查询完成；若在途查询返回 401 或失败则直接阻断领取。
  /// 若等待期间发生了新的授权或会话切换（代次推进），旧查询的结果只阻断本次旧领取，
  /// 不回写清空新授权已确认的缓存、核验标记或状态。
  Future<void> verifyLiveSession(String expectedUsername) async {
    final entryGeneration = _requestGeneration;
    final entryAuthGeneration = AuthSession().generation;
    final inFlight = _inFlightFetch;
    if (inFlight != null) {
      try {
        await inFlight;
      } on OAuthExpiredException catch (e, st) {
        await _recordExpired(
          e,
          st,
          expectedGeneration: entryGeneration,
          username: expectedUsername,
        );
        rethrow;
      }
      if (!ref.mounted ||
          entryGeneration != _requestGeneration ||
          !AuthSession().isValid(entryAuthGeneration)) {
        throw const OAuthExpiredException(serviceName: 'CDK');
      }
    }
    if (isLiveVerifiedFor(expectedUsername)) return;

    final generation = _requestGeneration;
    final authGeneration = AuthSession().generation;
    final prefs = await SharedPreferences.getInstance();
    await _migrateLegacy(prefs, expectedUsername);
    if (!ref.mounted ||
        generation != _requestGeneration ||
        !AuthSession().isValid(authGeneration)) {
      throw const OAuthExpiredException(serviceName: 'CDK');
    }
    if (!ref.mounted ||
        generation != _requestGeneration ||
        !AuthSession().isValid(authGeneration) ||
        await _currentUsername() != expectedUsername ||
        !(prefs.getBool(scopedKey(enabledKey, expectedUsername)) ?? false)) {
      throw const OAuthExpiredException(serviceName: 'CDK');
    }
    try {
      final info = await _fetchUserInfo(
        expectedUsername,
        authGeneration,
        generation,
      );
      if (!ref.mounted ||
          generation != _requestGeneration ||
          !AuthSession().isValid(authGeneration) ||
          await _currentUsername() != expectedUsername ||
          !(prefs.getBool(scopedKey(enabledKey, expectedUsername)) ?? false) ||
          info?.username != expectedUsername ||
          !isLiveVerifiedFor(expectedUsername)) {
        throw const OAuthExpiredException(serviceName: 'CDK');
      }
      state = AsyncValue.data(info);
    } on OAuthExpiredException catch (e, st) {
      await _recordExpired(
        e,
        st,
        expectedGeneration: generation,
        username: expectedUsername,
      );
      rethrow;
    }
  }

  /// 开启或重新授权完成后，发起一次全新的在线账号核验。
  ///
  /// - 成功确认当前论坛账号的业务信息时返回 `true`；
  /// - 确认途中服务被停用、清空或主站会话切换（代次变更）时返回 `false`；
  /// - 主站未登录、业务会话仍过期（401）、遇到 CF 安全验证或网络故障时抛出对应异常。
  Future<bool> confirmFreshSession() async {
    _requestGeneration++;
    _inFlightFetch = null;
    _inFlightUsername = null;
    _inFlightGeneration = null;
    _clearLiveVerification();
    final generation = _requestGeneration;
    final authGeneration = AuthSession().generation;
    final previousData = state.value;
    // ignore: invalid_use_of_internal_member
    state = const AsyncLoading<CdkUserInfo?>().copyWithPrevious(state);

    bool isCancelled() =>
        !ref.mounted ||
        generation != _requestGeneration ||
        !AuthSession().isValid(authGeneration);

    String? username;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (isCancelled()) return false;
      username = await _currentUsername();
      if (isCancelled()) return false;
      if (username == null || username.isEmpty) {
        if (!isCancelled()) state = const AsyncValue.data(null);
        throw const OAuthExpiredException(serviceName: 'CDK');
      }
      await _migrateLegacy(prefs, username);
      if (isCancelled()) return false;
      if (!(prefs.getBool(scopedKey(enabledKey, username)) ?? false)) {
        return false;
      }
      final currentUser = await ref.read(currentUserProvider.future);
      if (isCancelled() ||
          !(prefs.getBool(scopedKey(enabledKey, username)) ?? false)) {
        return false;
      }
      if (currentUser == null) {
        await _clearCache(prefs, username);
        if (!isCancelled()) state = const AsyncValue.data(null);
        throw const OAuthExpiredException(serviceName: 'CDK');
      }

      final result = await _fetchUserInfo(username, authGeneration, generation);
      if (isCancelled() ||
          !(prefs.getBool(scopedKey(enabledKey, username)) ?? false)) {
        return false;
      }
      if (result == null || result.username != currentUser.username) {
        await _clearCache(prefs, username);
        if (!isCancelled()) {
          state = AsyncValue.error(
            const OAuthExpiredException(serviceName: 'CDK'),
            StackTrace.current,
          );
        }
        throw const OAuthExpiredException(serviceName: 'CDK');
      }
      state = AsyncValue.data(result);
      return true;
    } catch (e, st) {
      if (isCancelled()) return false;
      final prefs = await SharedPreferences.getInstance();
      if (isCancelled()) return false;
      if (username != null &&
          username.isNotEmpty &&
          !(prefs.getBool(scopedKey(enabledKey, username)) ?? false)) {
        return false;
      }
      if (e is OAuthExpiredException) {
        _clearLiveVerification();
        if (username != null && username.isNotEmpty) {
          await _clearCache(prefs, username);
        }
        if (isCancelled()) return false;
        state = AsyncValue.error(e, st);
      } else if (OAuthErrorPolicy.isCfChallenge(e)) {
        // 需要验证时保留缓存，但不把旧数据伪装成本次请求成功。
        // ignore: invalid_use_of_internal_member
        state = AsyncValue<CdkUserInfo?>.error(e, st).copyWithPrevious(state);
      } else if (previousData != null) {
        state = AsyncValue.data(previousData);
      } else {
        state = AsyncValue.error(e, st);
      }
      rethrow;
    }
  }

  Future<void> refresh() async {
    final authGeneration = AuthSession().generation;
    final requestGeneration = _requestGeneration;
    final username = await _currentUsername();
    if (!AuthSession().isValid(authGeneration) ||
        username == null ||
        username.isEmpty) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    await _migrateLegacy(prefs, username);
    if (!AuthSession().isValid(authGeneration) ||
        await _currentUsername() != username) {
      return;
    }
    final previousData = state.value;
    // ignore: invalid_use_of_internal_member
    state = const AsyncLoading<CdkUserInfo?>().copyWithPrevious(state);
    try {
      final result = await _fetchUserInfo(
        username,
        authGeneration,
        requestGeneration,
      );
      if (!AuthSession().isValid(authGeneration) ||
          requestGeneration != _requestGeneration ||
          await _currentUsername() != username) {
        return;
      }
      state = AsyncValue.data(result);
    } catch (e, st) {
      if (!AuthSession().isValid(authGeneration) ||
          requestGeneration != _requestGeneration ||
          await _currentUsername() != username) {
        return;
      }
      if (e is OAuthExpiredException) {
        _clearLiveVerification();
        // 登录态过期：清除缓存并立即反映到 UI
        await _clearCache(prefs, username);
        state = AsyncValue.error(e, st);
      } else if (OAuthErrorPolicy.isCfChallenge(e)) {
        // 需要验证时保留缓存，但不把旧数据伪装成本次请求成功。
        // ignore: invalid_use_of_internal_member
        state = AsyncValue<CdkUserInfo?>.error(e, st).copyWithPrevious(state);
      } else if (previousData != null) {
        // 网络错误等：保留旧数据
        state = AsyncValue.data(previousData);
      } else {
        state = AsyncValue.error(e, st);
      }
    }
  }

  /// 用户已手动通过 CF，取消旧请求并立即重新读取业务会话。
  Future<void> refreshAfterCfVerification() {
    _requestGeneration++;
    _inFlightFetch = null;
    _inFlightUsername = null;
    _inFlightGeneration = null;
    _clearLiveVerification();
    ref.read(cdkOAuthServiceProvider).cancelPendingRequests();
    return refresh();
  }

  Future<void> clear() async {
    final generation = AuthSession().generation;
    final username = await _currentUsername();
    _requestGeneration++;
    _inFlightFetch = null;
    _inFlightUsername = null;
    _inFlightGeneration = null;
    _clearLiveVerification();
    ref.read(cdkOAuthServiceProvider).cancelPendingRequests();
    final prefs = await SharedPreferences.getInstance();
    if (username != null && username.isNotEmpty) {
      await _clearCache(prefs, username);
      if (!AuthSession().isValid(generation) ||
          await _currentUsername() != username) {
        return;
      }
    } else {
      await _clearLegacyCache(prefs);
    }
    state = const AsyncValue.data(null);
  }

  Future<void> disable() async {
    final username = await _currentUsername();
    await _disable(username, checkCurrent: true);
  }

  /// 登出等当前身份已被清空的场景，按登出前的账号清除作用域开关与缓存。
  Future<void> disableForAccount(String username) =>
      _disable(username, checkCurrent: false);

  Future<void> _disable(String? username, {required bool checkCurrent}) async {
    final generation = AuthSession().generation;
    _requestGeneration++;
    _inFlightFetch = null;
    _inFlightUsername = null;
    _inFlightGeneration = null;
    _clearLiveVerification();
    ref.read(cdkOAuthServiceProvider).cancelPendingRequests();
    final prefs = await SharedPreferences.getInstance();
    if (username != null && username.isNotEmpty) {
      await prefs.setBool(scopedKey(enabledKey, username), false);
      await _clearCache(prefs, username);
      if (!AuthSession().isValid(generation) ||
          (checkCurrent && await _currentUsername() != username)) {
        return;
      }
    } else {
      await prefs.setBool(enabledKey, false);
      await _clearLegacyCache(prefs);
      if (!AuthSession().isValid(generation)) return;
    }
    state = const AsyncValue.data(null);
  }

  Future<void> _clearCache(SharedPreferences prefs, String username) async {
    await Future.wait([
      prefs.remove(scopedKey(_cacheKey, username)),
      prefs.remove(scopedKey(cachedUsernameKey, username)),
    ]);
  }

  Future<void> _clearLegacyCache(SharedPreferences prefs) async {
    await Future.wait([
      prefs.remove(_cacheKey),
      prefs.remove(cachedUsernameKey),
    ]);
  }
}
