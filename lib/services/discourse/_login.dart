part of 'discourse_service.dart';

/// 原生用户名/密码登录相关能力。
///
/// 当前主路径由轻量 WebView 直接访问 Discourse JSON API，并根据服务端响应按需
/// 处理 Cloudflare、hCaptcha 与二步验证；这里的 dio 方法仅作为兼容兜底。
mixin _LoginMixin on _DiscourseServiceBase, _AuthMixin {
  /// 用 hcaptcha token 换 h_captcha_temp_id cookie。
  /// caller 必须先通过 hcaptcha mini webview 让用户人机交互拿到 token。
  @Deprecated(
    '改用 WebView 内 JS 全流程登录 (showWebViewLoginDialog); '
    'dio GET /session/csrf 实测被 CF 当 bot 403 (TLS 指纹), 仅留兜底',
  )
  Future<bool> verifyHcaptchaToken(String hcaptchaToken) async {
    try {
      await _dio.post<dynamic>(
        '/hcaptcha/create.json',
        data: {'token': hcaptchaToken},
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
      return true;
    } on DioException catch (e) {
      debugPrint(
        '[DiscourseLogin] hcaptcha verify 失败: ${e.type} ${e.response?.statusCode} ${e.message}',
      );
      return false;
    }
  }

  /// 用户名/邮箱 + 密码登录。
  ///
  /// 调用约定:
  /// - 调用前必须先 [verifyHcaptchaToken] 让 server 写 h_captcha_temp_id cookie
  /// - 首次返 [LoginErrorKind.secondFactorRequired] 时由 caller 弹 TOTP 对话框
  ///   拿 6 位 code, 再次调本方法带 [secondFactorToken]
  @Deprecated(
    '改用 WebView 内 JS 全流程登录 (showWebViewLoginDialog); '
    'dio CSRF 依赖 GET /session/csrf, 而它被 CF 403, 仅留兜底',
  )
  Future<LoginResult> loginWithPassword({
    required String identifier,
    required String password,
    String? secondFactorToken,
    int secondFactorMethod = 1,
  }) async {
    // 与 Discourse 前端保持一致：即使首次尚未填写验证码，也传默认 method=1。
    // 这样启用 2FA 的账号会返回带能力标志的 invalid_second_factor，
    // 而不是缺少 method 导致的模糊 invalid_second_factor_method。
    final data = <String, String>{
      'login': identifier,
      'password': password,
      'second_factor_method': secondFactorMethod.toString(),
    };
    if (secondFactorToken != null && secondFactorToken.isNotEmpty) {
      data['second_factor_token'] = secondFactorToken;
    }

    final Response<dynamic> resp;
    try {
      resp = await _dio.post<dynamic>(
        '/session.json',
        data: data,
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
    } on DioException catch (e) {
      debugPrint(
        '[DiscourseLogin] session POST 失败: ${e.type} ${e.response?.statusCode}',
      );
      return LoginResult.error(
        LoginErrorKind.network,
        message: e.message ?? '网络异常',
      );
    }

    final body = resp.data is Map
        ? Map<String, dynamic>.from(resp.data as Map)
        : null;
    if (body == null) {
      return LoginResult.error(
        LoginErrorKind.unknown,
        message: 'Discourse 返回非 JSON: HTTP ${resp.statusCode}',
      );
    }

    // 服务端把所有失败都用 200 + {error, reason} 表达
    final reason = body['reason']?.toString();
    if (reason != null) return _parseLoginError(reason, body);
    if (body['error'] != null && body['user'] == null) {
      if (_hasSecondFactorOptions(body)) {
        return _secondFactorFailure(body);
      }
      return LoginResult.error(
        LoginErrorKind.unknown,
        message: body['error']?.toString(),
      );
    }

    // 成功路径 — 收口
    await finalizeNativeLoginSuccess(identifier);
    return const LoginResult.success();
  }

  bool _hasSecondFactorOptions(Map<String, dynamic> body) {
    return body['totp_enabled'] == true ||
        body['backup_enabled'] == true ||
        body['security_key_enabled'] == true;
  }

  LoginResult _secondFactorFailure(Map<String, dynamic> body) {
    return LoginResult.error(
      LoginErrorKind.secondFactorRequired,
      message: body['error']?.toString(),
      totpEnabled: body['totp_enabled'] == true,
      securityKeyEnabled: body['security_key_enabled'] == true,
      backupEnabled: body['backup_enabled'] == true,
    );
  }

  LoginResult _parseLoginError(String reason, Map<String, dynamic> body) {
    switch (reason) {
      case 'invalid_second_factor':
      // Discourse 3.1 重构二步验证后移除了旧挑战契约:已启用 2FA 的账号
      // 在登录请求未带 second_factor_method 时不再返回挑战包
      // (reason=second_factor),而是直接拒绝并返回该 reason。
      // 语义等同"需要二步验证"——由 caller 弹验证码框后带全参数重发
      // (second_factor_token + second_factor_method=1)。
      case 'invalid_second_factor_method':
      case 'not_enabled_second_factor_method':
      case 'second_factor':
        return _secondFactorFailure(body);
      case 'invalid_credentials':
        return LoginResult.error(
          LoginErrorKind.invalidCredentials,
          message: body['error']?.toString(),
        );
      case 'not_activated':
        return LoginResult.error(
          LoginErrorKind.notActivated,
          message: body['error']?.toString(),
          sentToEmail: body['sent_to_email']?.toString(),
          currentEmail: body['current_email']?.toString(),
        );
      case 'not_approved':
        return LoginResult.error(
          LoginErrorKind.notApproved,
          message: body['error']?.toString(),
        );
      case 'expired':
        return LoginResult.error(
          LoginErrorKind.passwordExpired,
          message: body['error']?.toString(),
        );
      default:
        return LoginResult.error(
          LoginErrorKind.unknown,
          message: body['error']?.toString() ?? 'reason=$reason',
        );
    }
  }

  /// 解析 WebView 内 JS 全流程登录 POST /session.json 的响应体 (字符串)。
  ///
  /// 与 [loginWithPassword] 的响应解析逻辑一致, 但**不发 dio、不做收尾** ——
  /// 收尾由调用方在 cookie 同步落 jar 后显式调 [finalizeNativeLoginSuccess]。
  /// Discourse 把成功/失败都用 HTTP 200 + JSON body 表达 ([status] 仅用于
  /// 非 JSON 时的错误消息)。
  LoginResult parseSessionJsonBody(int status, String body) {
    Map<String, dynamic>? map;
    bool isBadCsrf = false;
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        map = Map<String, dynamic>.from(decoded);
      } else if (status == 403 &&
          decoded is List &&
          decoded.any((item) => item.toString() == 'BAD CSRF')) {
        isBadCsrf = true;
      }
    } catch (_) {
      map = null;
    }
    if (isBadCsrf) {
      return const LoginResult.error(
        LoginErrorKind.unknown,
        message: '会话校验失败 (BAD CSRF)，请重试',
      );
    }
    if (map == null) {
      return LoginResult.error(
        LoginErrorKind.unknown,
        message: 'Discourse 返回非 JSON: HTTP $status',
      );
    }

    final reason = map['reason']?.toString();
    if (reason != null) return _parseLoginError(reason, map);
    if (map['error'] != null && map['user'] == null) {
      if (_hasSecondFactorOptions(map)) {
        return _secondFactorFailure(map);
      }
      return LoginResult.error(
        LoginErrorKind.unknown,
        message: map['error']?.toString(),
      );
    }
    return const LoginResult.success();
  }

  /// 收口对齐 webview_login_page 的 _finalizeLoginBeforeExit + _finalizeLoginBootstrap:
  /// AuthSession.advance → 从 jar 拿 _t → saveUsername/setToken → LoginReadyCoordinator
  /// →（普通登录时）广播登录成功。
  ///
  /// WebView JS 全流程登录成功后, 由 login_page 在 dialog 已把会话 cookie
  /// syncFromWebView 落 jar 之后显式调用 (public)。dio 版 [loginWithPassword]
  /// 成功路径也复用它。
  @override
  Future<void> finalizeNativeLoginSuccess(
    String identifier, {
    bool notifyAuthState = true,
    bool notifyBeforePreload = false,
    User? confirmedUser,
  }) async {
    final loginGeneration = AuthSession().advance();
    // 登录成功后会话 Cookie 已轮换，清空登录前残留的旧 CSRF token，
    // 确保后续写请求使用与新 _forum_session 对应的 CSRF。
    _cookieSync.clearCsrfToken();

    final token = await _cookieJar.getTToken() ?? '';
    if (token.isEmpty) {
      debugPrint('[DiscourseLogin] 警告: 登录成功但 jar 没拿到 _t');
    }

    await saveUsername(identifier, requestGeneration: loginGeneration);
    if (!AuthSession().isValid(loginGeneration)) {
      debugPrint('[DiscourseLogin] 登录收尾期间会话已切换，丢弃旧收尾: $identifier');
      return;
    }
    if (token.isEmpty) {
      // No authenticated state may be published without a committed _t.
      return;
    }
    setToken(token);
    final forceBrowserSessionSync = !WebViewSessionCookieRefreshService.instance
        .hasFreshSyncForToken(token);

    // First clear guest-mode synchronously in onLoginSuccess, then publish
    // currentUserNotifier. Observers must never see the new user while the
    // account manager still reports a guest profile.
    void publishLogin(String committedToken) {
      if (!AuthSession().isValid(loginGeneration)) return;
      onLoginSuccess(
        committedToken,
        forceBrowserSessionSync: forceBrowserSessionSync,
        notifyAuthState: notifyAuthState,
      );
      if (confirmedUser != null &&
          confirmedUser.username.toLowerCase() == identifier.toLowerCase()) {
        currentUserNotifier.value = confirmedUser;
      }
    }

    // API-key OTP already established the session and /session/current.json
    // verified its identity. Do not hold the UI on network preload (up to 8s).
    // The new generation is committed before announcing the login.
    if (notifyBeforePreload) {
      LoginReadyCoordinator(
        hydrateFromHtml: PreloadedDataService().hydrateFromHtml,
        refreshPreloadedData: PreloadedDataService().refresh,
        notifyLoginReady: publishLogin,
      ).finalizeImmediately(
        token: token,
        onRefreshError: (error, _) {
          debugPrint('[DiscourseLogin] 后台预加载失败(不影响登录): $error');
        },
      );
      return;
    }

    var loginReadyNotified = false;
    try {
      await LoginReadyCoordinator(
            hydrateFromHtml: PreloadedDataService().hydrateFromHtml,
            refreshPreloadedData: PreloadedDataService().refresh,
            notifyLoginReady: (t) {
              if (!AuthSession().isValid(loginGeneration)) return;
              loginReadyNotified = true;
              publishLogin(t);
            },
          )
          .finalize(token: token, pageHtml: null)
          .timeout(const Duration(seconds: 8));
    } catch (e) {
      debugPrint('[DiscourseLogin] PreloadedData 收尾失败/超时: $e');
    } finally {
      // 兜底广播, 避免 UI 卡在"同步登录中"
      if (!loginReadyNotified && AuthSession().isValid(loginGeneration)) {
        publishLogin(token);
      }
    }
  }
}

enum LoginErrorKind {
  invalidCredentials,
  secondFactorRequired,
  notActivated,
  notApproved,
  passwordExpired,
  network,
  unknown,
}

/// sealed 风格的登录结果
sealed class LoginResult {
  const LoginResult();

  const factory LoginResult.success() = LoginSuccess;

  const factory LoginResult.error(
    LoginErrorKind kind, {
    String? message,
    bool totpEnabled,
    bool securityKeyEnabled,
    bool backupEnabled,
    String? sentToEmail,
    String? currentEmail,
  }) = LoginFailure;
}

class LoginSuccess extends LoginResult {
  const LoginSuccess();
}

class LoginFailure extends LoginResult {
  const LoginFailure(
    this.kind, {
    this.message,
    this.totpEnabled = false,
    this.securityKeyEnabled = false,
    this.backupEnabled = false,
    this.sentToEmail,
    this.currentEmail,
  });

  final LoginErrorKind kind;
  final String? message;
  final bool totpEnabled;
  final bool securityKeyEnabled;
  final bool backupEnabled;
  final String? sentToEmail;
  final String? currentEmail;
}
