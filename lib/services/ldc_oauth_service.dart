import 'package:dio/dio.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/s.dart';
import '../models/ldc_user_info.dart';
import 'auth_session.dart';
import 'linux_do_connect_oauth_service.dart';
import 'network/exceptions/oauth_exception.dart';

/// LDC（credit.linux.do）授权。
class LdcOAuthService extends LinuxDoConnectOAuthService {
  static const String baseUrl = 'https://credit.linux.do';

  LdcOAuthService({super.dio, super.sessionClient})
    : super(
        baseUrl: baseUrl,
        serviceName: 'LDC',
        confirmTitle: (context) => context.l10n.auth_ldcConfirmTitle,
        confirmMessage: (context) => context.l10n.auth_ldcConfirmMessage,
      );

  Future<LdcUserInfo?> getUserInfo({String? expectedUsername}) async {
    try {
      return LdcUserInfo.fromJson(
        await getUserInfoData(expectedUsername: expectedUsername),
      );
    } on DioException catch (e) {
      // 业务会话失效时该站点可能直接回 403，按授权过期处理，让上层清缓存
      // 并提示重新授权，而不是当成普通网络错误保留旧数据。
      final statusCode = e.response?.statusCode;
      if (statusCode == 401 || statusCode == 403) {
        throw OAuthExpiredException(serviceName: 'LDC', statusCode: statusCode);
      }
      rethrow;
    }
  }

  @override
  Future<bool> authorize(BuildContext context) async {
    final generation = AuthSession().generation;
    final authorized = await super.authorize(context);
    // 授权过程中切换了账号时，不能把上一个账号的授权结果当成成功。
    return authorized && AuthSession().isValid(generation);
  }
}
