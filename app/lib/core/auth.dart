// auth.dart - 账号与凭据数据模型（对应 C++ accounts/Storage.h 的 AuthData/Account）。

class AuthData {
  /// 凭据库内的标识与代次（对应 C++ credentialId / credentialGeneration）。
  String credentialId = '';
  String credentialGeneration = '';

  /// 网页登录生成的 P-256 设备私钥（CNG blob，base64）；仅随 DPAPI 落盘。
  String devicePrivateBlob = '';
  Map<String, dynamic> deviceInfo = {};

  String accessToken = '';
  String refreshToken = '';
  String userId = '';
  String expiredRaw = '';
  int expiredTs = 0; // 秒级时间戳，0 = 未知
  String host = '';
  String clientId = '';

  // 企业 SaaS 身份
  String tenantId = '';
  String tenantName = '';
  String loginScope = '';

  // providerSpecificData / commonParams 中的身份字段
  final Map<String, String> psd = {};
  Map<String, dynamic> raw = {};

  bool get empty => accessToken.isEmpty;

  /// 与 C++ `AuthData::isSaas()` 完全一致：
  /// scope == "saas" 且 loginScope 为空或等于 "saas"。
  bool get isSaas =>
      psd['scope'] == 'saas' && (loginScope.isEmpty || loginScope == 'saas');

  /// 企业账号的 scope 字段（psd 与 raw.account 均可）。
  String get scope {
    final direct = psd['scope'] ?? '';
    if (direct.isNotEmpty) return direct;
    final account = raw['account'];
    if (account is Map) {
      final v = account['scope'];
      if (v is String) return v;
    }
    return '';
  }

  String? psdValue(List<String> keys) {
    for (final k in keys) {
      final v = psd[k];
      if (v != null && v.isNotEmpty) return v;
    }
    return null;
  }
}

class TraeEdition {
  const TraeEdition({required this.id, required this.userDir, required this.label});
  final String id; // cn | solo | work | sg | solo-sg
  final String userDir; // %APPDATA%\<dist>\User
  final String label;
}

class Account {
  AuthData auth = AuthData();
  String machineId = '';
  String deviceId = '';
  String editionId = '';
  String nickname = '';

  /// 企业账号的额度/用量（CNY），与个人积分分开（对应 enterpriseUsage）。
  Map<String, dynamic> enterpriseUsage = {};

  // 运行时状态
  double credits = -1; // -1 = 未知
  int payIdentity = 0; // 0=Free, >0=会员（-1 未知）
  int active = 0; // 当前并发数
  int queued = 0; // 上游排队会话数
  int lastUsedTs = 0;
  int lastRequestTsMs = 0;
  bool creditsFresh = false;

  /// 积分刷新代次与时间（对应 creditsUpdated / creditsCheckedAt）。
  int creditsUpdated = 0;
  int creditsCheckedAt = 0;

  /// 已被凭据切换淘汰（对应 retired）：退役账号不再接受请求。
  bool retired = false;

  /// 凭据已变更待落盘（由 ensureFreshToken 置位）。
  bool credentialDirty = false;

  /// 到期时间（秒级，0=未知）——调度"到期优先"按它排序
  int get expiredTs => auth.expiredTs;

  /// 唯一标识：发行版 + userId（同名账号去重用）。
  String get id => '$editionId:${auth.userId}';

  bool get isSaas => auth.isSaas;
}
