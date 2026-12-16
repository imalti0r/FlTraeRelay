import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:http/http.dart' as http;

import 'auth.dart';
import 'crypto_x.dart';
import 'storage.dart';

/// 请求设备与 OAuth 签名设备分开保存，见上游 RequestDevice.cpp。
class RequestDevice {
  RequestDevice({
    this.client,
    this.osVersion = windowsVersion,
    this.lookup = localId,
  });
  final http.Client? client;
  final String Function() osVersion;
  final String Function(String) lookup;
  String ideVersion = '';

  static bool validId(Object? id) =>
      id is String &&
      RegExp(r'^[0-9]{1,20}$').hasMatch(id) &&
      id.contains(RegExp('[1-9]'));

  static String localId(String edition) {
    for (final ed in discoverEditions()) {
      if (ed.id != edition) continue;
      final id = readAhaDeviceId(ed.userDir);
      if (validId(id)) return id;
    }
    return '';
  }

  static String windowsVersion() {
    final read = DynamicLibrary.open('ntdll.dll')
        .lookupFunction<
          Int32 Function(Pointer<Uint32>),
          int Function(Pointer<Uint32>)
        >('RtlGetVersion');
    // OSVERSIONINFOW 的前四项分别为结构大小、主版本、次版本和构建号。
    final v = calloc<Uint32>(69);
    try {
      v[0] = 276;
      if (read(v) != 0) throw StateError('读取 Windows 版本失败');
      return '${v[1]}.${v[2]}.${v[3]}';
    } finally {
      calloc.free(v);
    }
  }

  Future<Map<String, dynamic>> _request(
    http.Client transport,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    final uri = Uri.parse('https://log.snssdk.com/service/2/$path');
    const headers = {
      'Content-Type': 'application/json',
      'User-Agent': 'TraeClient/TTNet',
    };
    final response =
        await (body == null
                ? transport.get(uri, headers: headers)
                : transport.post(uri, headers: headers, body: jsonEncode(body)))
            .timeout(const Duration(seconds: 30));
    if (response.statusCode ~/ 100 != 2) {
      throw StateError('设备注册服务请求失败，HTTP ${response.statusCode}');
    }
    try {
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      if (data is Map<String, dynamic>) return data;
    } on FormatException {
      // 与非对象响应统一处理。
    }
    throw StateError('设备注册服务响应格式错误');
  }

  Future<bool> ensure(Account account, {required bool local}) async {
    if (account.auth.isSaas) return false;
    final raw = account.auth.raw['requestDevice'];
    final p = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
    final registered = validId(p['deviceId']) && validId(p['installId']);
    if (registered && p['activated'] == true) {
      final changed = account.deviceId != p['deviceId'];
      account.deviceId = p['deviceId'];
      return changed;
    }
    if (account.auth.userId.isEmpty) throw StateError('设备注册缺少账号标识');
    if (local && p.isEmpty) {
      if (validId(account.deviceId)) return false;
      final id = lookup(account.editionId);
      if (validId(id)) {
        account.deviceId = id;
        return true;
      }
    }
    if (p['pcUuid'] is! String || (p['pcUuid'] as String).isEmpty) {
      final s = sha512Hex(
        utf8.encode(
          'TraeRelay/request-device/v1|${account.editionId}|${account.auth.userId}',
        ),
      );
      p['pcUuid'] =
          '${s.substring(0, 8)}-${s.substring(8, 12)}-4${s.substring(13, 16)}-8${s.substring(17, 20)}-${s.substring(20, 32)}';
      p['mac'] = [
        '02',
        for (var i = 32; i < 42; i += 2) s.substring(i, i + 2),
      ].join(':');
    }
    final version = ideVersion.isEmpty ? '3.4.32' : ideVersion;
    if (!RegExp(r'^[0-9.]+$').hasMatch(version)) {
      throw StateError('设备注册需要数字点分格式的 IDE 版本');
    }
    final os = osVersion();
    final query =
        '?aid=787976&channel=stable&os=Windows&os_version=$os'
        '&device_platform=PC&version_code=$version&pc_uuid=${Uri.encodeComponent(p["pcUuid"])}&pc_serial=';
    final transport = client ?? http.Client();
    try {
      if (!registered) {
        final result = await _request(
          transport,
          'desktop/device_register/$query',
          {
            'header': {
              'device_id': 0,
              'install_id': 0,
              'aid': 787976,
              'os': 'Windows',
              'device_platform': 'PC',
              'mc': p['mac'],
              'channel': 'stable',
              'package': 'com.trae.app',
              'language': 'zh-CN',
              'app_version': version,
              'os_version': os,
              'device_model': 'PC',
              'time_zone': 8,
              'tz_name': 'Asia/Shanghai',
              'tz_offset': 28800,
              'app_region': 'CN',
              'app_language': 'zh-CN',
              'display_name': 'Trae CN',
              'pc_uuid': p['pcUuid'],
              'pc_serial': '',
            },
            'magic_tag': 'ss_app_log',
            '_gen_time': DateTime.now().millisecondsSinceEpoch,
          },
        );
        p['deviceId'] = result['device_id_str'];
        p['installId'] = result['install_id_str'];
        if (!validId(p['deviceId']) || !validId(p['installId'])) {
          throw StateError('设备注册未返回有效的设备 ID');
        }
      }
      final active = await _request(
        transport,
        'app_alert_check/$query&app_name=Trae%20CN&device_id=${p["deviceId"]}&iid=${p["installId"]}',
      );
      if (active['message'] != 'success' && active['is_activated'] != true) {
        throw StateError('设备激活失败，请稍后重试');
      }
      p['activated'] = true;
      account.auth.raw['requestDevice'] = p;
      account.deviceId = p['deviceId'];
      return true;
    } finally {
      if (client == null) transport.close();
    }
  }
}
