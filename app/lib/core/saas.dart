// saas.dart - 企业 SaaS 账号：身份校验、令牌交换、额度查询。
// 对应 C++ src/accounts/Saas.cpp（仅支持国内公共 SaaS 部署）。

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'auth.dart';
import 'storage.dart' show parseExpiry;

/// 唯一受支持的企业 API host（与上游 checkedHost 一致）。
const String kSaasHost = 'https://console.enterprise.trae.cn';

String _str(dynamic j, String key) {
  if (j is! Map) return '';
  final v = j[key];
  if (v is String) return v;
  if (v is num) return v.toInt().toString();
  return '';
}

dynamic _obj(dynamic j, String key) {
  if (j is! Map) return <String, dynamic>{};
  final v = j[key];
  return v is Map ? v : <String, dynamic>{};
}

/// 只接受国内公共 SaaS host，否则抛错（对应 checkedHost）。
String checkedHost(String input) {
  var host = input;
  while (host.isNotEmpty && host.endsWith('/')) {
    host = host.substring(0, host.length - 1);
  }
  if (host != kSaasHost) {
    throw StateError('当前仅支持 TRAE 国内公共 SaaS 企业账号');
  }
  return host;
}

/// 企业接口 POST：统一鉴权头 + code 校验。
Future<Map<String, dynamic>> _post(
    AuthData auth, String path, Map<String, dynamic> body,
    {http.Client? client, Duration timeout = const Duration(seconds: 30)}) async {
  final c = client ?? http.Client();
  final headers = <String, String>{
    'Content-Type': 'application/json',
    'x-cloudide-token': auth.accessToken,
    'Authorization': 'Cloud-IDE-JWT ${auth.accessToken}',
    'x-uid': auth.userId,
  };
  http.Response r;
  try {
    r = await c
        .post(Uri.parse('${checkedHost(auth.host)}$path'),
            headers: headers, body: jsonEncode(body))
        .timeout(timeout);
  } catch (e) {
    throw StateError('企业接口请求失败，$e');
  } finally {
    if (client == null) c.close();
  }
  if (r.statusCode != 200) {
    throw StateError('企业接口请求失败，HTTP ${r.statusCode}');
  }
  dynamic j;
  try {
    j = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
  } catch (_) {
    throw StateError('企业接口响应格式错误');
  }
  if (j is! Map || j['code'] is! num) {
    throw StateError('企业接口响应格式错误');
  }
  final code = (j['code'] as num).toInt();
  if (code != 0) {
    final seg = path.substring(path.lastIndexOf('/') + 1);
    throw StateError('企业接口 $seg 拒绝请求，错误码 $code');
  }
  return j.map((k, v) => MapEntry(k.toString(), v));
}

void _applyToken(AuthData auth, dynamic token) {
  final value = _str(token, 'Token');
  final expiry = _str(token, 'TokenExpireAt');
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  if (value.isEmpty || parseExpiry(expiry) <= now) {
    throw StateError('企业授权令牌无效或已过期，请重新登录');
  }
  auth.accessToken = value;
  auth.expiredRaw = expiry;
  auth.expiredTs = parseExpiry(expiry);
  final rt = _str(token, 'RefreshToken');
  if (rt.isNotEmpty) auth.refreshToken = rt;
}

/// 从 auth.raw.account 恢复企业身份（对应 restoreIdentity）。
void restoreIdentity(AuthData auth) {
  final account = _obj(auth.raw, 'account');
  if (account is Map && account.containsKey('scope')) {
    final s = _str(account, 'scope');
    if (s.isNotEmpty) auth.psd['scope'] = s;
  }
  auth.loginScope = _str(account, 'loginScope');
  auth.tenantId = _str(account, 'tenant_id');
  auth.tenantName = _str(account, 'tenant_name');
  if (auth.scope == 'saas') {
    if (!auth.isSaas) {
      throw StateError('当前仅支持 SaaS 企业账号，暂不支持私有部署');
    }
    final boot = _obj(account, 'saasBootConfig');
    final host = _str(boot, 'apiHost');
    auth.host = checkedHost(host.isEmpty ? auth.host : host);
    if (auth.tenantId.isEmpty) {
      throw StateError('企业凭据缺少企业 ID，请重新登录');
    }
  }
}

/// 向服务器确认企业身份，并回写 auth 与 raw.account（对应 verifyIdentity）。
Future<void> verifyIdentity(AuthData auth, {http.Client? client}) async {
  final request = <String, dynamic>{
    'Attributes': ['currency_pricing'],
  };
  final j = await _post(auth, '/cloudide/api/v3/trae/GetUserInfo', request,
      client: client);
  final data = _obj(j, 'Data');
  final user = _obj(data, 'UserInfo');
  final uid = _str(user, 'UserID');
  final tenant = _str(user, 'TenantID');
  if (_str(user, 'Scope') != 'saas' || uid.isEmpty || tenant.isEmpty) {
    throw StateError('服务器未确认 SaaS 企业身份');
  }
  if ((auth.userId.isNotEmpty && auth.userId != uid) ||
      (auth.tenantId.isNotEmpty && auth.tenantId != tenant)) {
    throw StateError('企业授权身份发生变化，请重新登录');
  }
  auth.host = checkedHost(_str(_obj(j, 'HostInfo'), 'Api'));
  auth.userId = uid;

  final account = <String, dynamic>{
    'scope': 'saas',
    'loginScope': 'saas',
    'tenant_id': tenant,
    'tenant_name': _str(_obj(data, 'TenantInfoBase'), 'TenantName'),
    'username': _str(user, 'Name'),
    'saasBootConfig': {'apiHost': auth.host},
    // 只持久化身份/计费字段，绝不写入服务器完整 UserInfo（含 Password）。
    'currencyPricing': _obj(_obj(j, 'Attributes'), 'currency_pricing')['Enable'] == true,
  };
  auth.raw['account'] = account;
  auth.psd['scope'] = 'saas';
  auth.loginScope = 'saas';
  auth.tenantId = tenant;
  auth.tenantName = account['tenant_name'] as String;
}

/// 企业刷新令牌（对应 refreshToken）：ExchangeToken 后必须重新校验身份。
Future<void> refreshToken(AuthData auth, {http.Client? client}) async {
  if (auth.refreshToken.isEmpty) {
    throw StateError('企业刷新凭据缺失，请重新登录');
  }
  final body = <String, dynamic>{
    'RefreshToken': auth.refreshToken,
    'ClientSecret': '-',
    'UserID': '',
  };
  final j = await _post(auth, '/cloudide/api/v3/trae/oauth/ExchangeToken', body,
      client: client);
  _applyToken(auth, _obj(j, 'Data'));
  await verifyIdentity(auth, client: client);
}

/// 接收网页登录回调的企业凭据（对应 acceptCredential）。
/// 只信任 host + refreshToken，随后在可信端点上交换并校验身份。
Future<void> acceptCredential(AuthData auth, Map<String, dynamic> callback,
    {http.Client? client}) async {
  auth.host = checkedHost(_str(callback, 'host'));
  auth.refreshToken = _str(callback, 'refreshToken');
  if (auth.refreshToken.isEmpty) {
    throw StateError('企业授权缺少刷新凭据');
  }
  auth.accessToken = '';
  auth.devicePrivateBlob = '';
  await refreshToken(auth, client: client);
}

/// 查询企业额度并写入 account.enterpriseUsage（对应 refreshUsage）。
Future<void> refreshUsage(Account account, {http.Client? client}) async {
  await verifyIdentity(account.auth, client: client);
  final accountRaw = _obj(account.auth.raw, 'account');
  if (accountRaw is! Map || accountRaw['currencyPricing'] != true) {
    throw StateError('当前企业套餐未启用金额计费，暂不显示金额额度');
  }
  final j = await _post(account.auth, '/trae/gtm/tob/api/v1/config/plan_attribute',
      {'attributes': <String>[]},
      client: client);
  final plan = _obj(j, 'Data');
  final attributes = plan['Attributes'];
  dynamic quota;
  if (attributes is List) {
    for (final a in attributes) {
      if (_str(a, 'Attribute') == 'currency_pricing' && (a is Map && a['Enable'] == true)) {
        quota = a['Value'];
      }
    }
  }
  if (quota is! num) {
    throw StateError('企业套餐未返回金额额度');
  }
  account.enterpriseUsage = {
    'unit': 'CNY',
    'planQuota': quota,
    'detailAvailable': false,
    'detailsUrl': 'https://console.enterprise.trae.cn/personal/usage',
    'periodStart': plan['StartTime'] ?? 0,
    'periodEnd': plan['EndTime'] ?? 0,
    'checkedAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
  };
  account.credits = -1;
  account.creditsCheckedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  account.creditsUpdated += 1;
}

/// 企业额度快照（对应 usage()）。
Map<String, dynamic> usage(Account account) => account.enterpriseUsage;

/// 金额文案（对应 amountText）。
String amountText(Map<String, dynamic> u, bool paygo) {
  if ((u['error'] ?? '').toString().isNotEmpty) return '刷新失败';
  final quota = u['planQuota'];
  if (quota is num) {
    if (paygo) return '控制台查看';
    return '¥${quota.toStringAsFixed(2)}';
  }
  return '未查询';
}

/// 概览文案（对应 summary）。
String summary(Map<String, dynamic> u) =>
    '套餐 ${amountText(u, false)}；用量 ${amountText(u, true)}';
