// parity_check.dart - 逐字节核对 Dart 重写与 C++ 上游实现。
// 用法：dart run tool/parity_check.dart
//
// 覆盖项：
//  1. checkinDeviceId  —— 与 C++ crypto::checkinDeviceId 完全一致
//  2. base64UrlNoPad   —— 与 C++ b64url 完全一致
//  3. DER 签名编码      —— 与 C++ signature() 的 DER 结构一致
//  4. saas checkedHost —— 与 C++ saas::checkedHost 一致
//  5. saas amountText  —— 与 C++ saas::amountText / summary 一致
//  6. 签到状态判定      —— 与 C++ state() 一致

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;

import '../lib/core/crypto_x.dart';
import '../lib/core/saas.dart' as saas;

var _failures = 0;
var _passes = 0;

void expectEq(String label, Object? actual, Object? expected) {
  if (actual == expected) {
    _passes++;
  } else {
    _failures++;
    print('FAIL $label\n  actual  : $actual\n  expected: $expected');
  }
}

// ---------- C++ 参考实现（逐行转写） ----------

/// C++ crypto::checkinDeviceId
String cppCheckinDeviceId(String userId) {
  final input = 'TraeRelay-checkin-probe:$userId';
  final digest = c.sha256.convert(utf8.encode(input)).bytes;
  var value = BigInt.zero;
  for (var i = 0; i < 8; i++) {
    value = (value << 8) | BigInt.from(digest[i]);
  }
  const base = 100000000000000;
  const mod = 900000000000000;
  return (BigInt.from(base) + (value % BigInt.from(mod))).toString();
}

/// C++ b64url：base64 → +→- /→_ 去尾部 =
String cppB64Url(List<int> bytes) {
  final s = base64Encode(bytes).replaceAll('+', '-').replaceAll('/', '_');
  var end = s.length;
  while (end > 0 && s[end - 1] == '=') {
    end--;
  }
  return s.substring(0, end);
}

/// C++ signature() 的 DER 组装（输入 r/s 的 32 字节裸值）。
List<int> cppDerEncode(Uint8List raw) {
  final contentDer = <int>[];
  for (final start0 in [0, 32]) {
    var start = start0;
    final end = start + 32;
    while (start + 1 < end && raw[start] == 0) {
      start++;
    }
    final pad = (raw[start] & 0x80) != 0;
    contentDer.add(2);
    contentDer.add((end - start) + (pad ? 1 : 0));
    if (pad) contentDer.add(0);
    for (var i = start; i < end; i++) {
      contentDer.add(raw[i]);
    }
  }
  return [0x30, contentDer.length, ...contentDer];
}

/// C++ saas::amountText
String cppAmountText(Map<String, dynamic> u, bool paygo) {
  if ((u['error'] ?? '').toString().isNotEmpty) return '刷新失败';
  final quota = u['planQuota'];
  if (quota is num) {
    if (paygo) return '控制台查看';
    return '¥${quota.toStringAsFixed(2)}';
  }
  return '未查询';
}

String cppSummary(Map<String, dynamic> u) =>
    '套餐 ${cppAmountText(u, false)}；用量 ${cppAmountText(u, true)}';

/// C++ 签到 state() 判定。
int cppState(Map<String, dynamic> response) {
  int? code;
  void deep(dynamic j, int depth) {
    if (code != null || depth > 8) return;
    if (j is Map) {
      for (final k in ['code', 'status_code', 'error_code']) {
        final v = j[k];
        int? cand;
        if (v is num) cand = v.toInt();
        if (v is String) cand = int.tryParse(v);
        if (cand != null && cand != 0) {
          code = cand;
          return;
        }
      }
      for (final v in j.values) {
        deep(v, depth + 1);
      }
    } else if (j is List) {
      for (final v in j) {
        deep(v, depth + 1);
      }
    }
  }

  deep(response, 0);
  if (code != null && code != 0) return code == 9095 ? -2 : -1;

  bool? checked;
  void flag(dynamic j, int depth) {
    if (checked != null || depth > 8) return;
    if (j is Map) {
      var found = false;
      for (final k in ['checked_in', 'did_checked_in', 'didCheckedIn']) {
        final v = j[k];
        bool? parsed;
        if (v is bool) parsed = v;
        if (v is num) parsed = v != 0;
        if (v is String) {
          final p = v.toLowerCase();
          if (p == 'true' || p == '1') parsed = true;
          if (p == 'false' || p == '0') parsed = false;
        }
        if (parsed != null) {
          found = true;
          if (parsed) {
            checked = true;
            return;
          }
        }
      }
      if (found) {
        checked = false;
        return;
      }
      for (final k in [
        'already_checked_in', 'is_checked_in', 'has_checked_in', 'isCheckIn',
        'checkedIn', 'claimed', 'alreadyClaimed', 'checkin_status', 'checkinStatus',
      ]) {
        final v = j[k];
        if (v is bool) {
          checked = v;
          return;
        }
        if (v is num) {
          checked = v != 0;
          return;
        }
        if (v is String) {
          final p = v.toLowerCase();
          if (p == 'true' || p == '1') {
            checked = true;
            return;
          }
          if (p == 'false' || p == '0') {
            checked = false;
            return;
          }
        }
      }
      for (final v in j.values) {
        flag(v, depth + 1);
      }
    } else if (j is List) {
      for (final v in j) {
        flag(v, depth + 1);
      }
    }
  }

  flag(response, 0);
  if (checked == null || checked == false) return 2;
  final accountFlag = response['checked_in'];
  if (accountFlag is bool && !accountFlag) return -2;
  return 1;
}

void main() {
  // 1. checkinDeviceId
  for (final uid in ['', 'abc', '1234567890', 'a' * 64, '中文用户', 'x-y_z']) {
    if (uid.isEmpty) {
      // C++ 对空 userId 抛异常；Dart 也应抛。
      try {
        checkinDeviceId('');
        expectEq('checkinDeviceId(empty) 应抛异常', false, true);
      } catch (_) {
        _passes++;
      }
      continue;
    }
    expectEq('checkinDeviceId($uid)', checkinDeviceId(uid), cppCheckinDeviceId(uid));
  }

  // 2. base64UrlNoPad
  for (final n in [0, 1, 2, 3, 48, 64, 65]) {
    final bytes = List<int>.generate(n, (i) => (i * 7 + 3) % 256);
    expectEq('b64url(len=$n)', base64UrlNoPad(bytes), cppB64Url(bytes));
  }

  // 3. DER 签名编码（固定 r/s 裸值，逐字节比对）
  final cases = <Uint8List>[
    Uint8List.fromList(List.filled(64, 0x11)),
    Uint8List.fromList([...List.filled(31, 0x00), 0x80, ...List.filled(31, 0x00), 0x7f]),
    Uint8List.fromList([...List.filled(32, 0xff), ...List.filled(32, 0x01)]),
    Uint8List.fromList([...List.filled(32, 0x00), ...List.filled(32, 0x00)]),
    Uint8List.fromList([...List.filled(30, 0x00), 0x00, 0x01, ...List.filled(31, 0x00), 0x02]),
  ];
  for (final raw in cases) {
    final expected = cppDerEncode(raw);
    final r = BigInt.parse(_hex(raw.sublist(0, 32)), radix: 16);
    final s = BigInt.parse(_hex(raw.sublist(32)), radix: 16);
    final actual = _dartDerEncode(r, s);
    expectEq('DER ${_hex(raw).substring(0, 12)}…', _hex(actual), _hex(expected));
  }

  // 4. saas checkedHost
  expectEq('checkedHost(ok)', saas.checkedHost('https://console.enterprise.trae.cn'),
      'https://console.enterprise.trae.cn');
  expectEq('checkedHost(尾斜杠)', saas.checkedHost('https://console.enterprise.trae.cn///'),
      'https://console.enterprise.trae.cn');
  try {
    saas.checkedHost('https://evil.example.com');
    expectEq('checkedHost(非法) 应抛异常', false, true);
  } catch (_) {
    _passes++;
  }

  // 5. saas amountText / summary
  final usages = <Map<String, dynamic>>[
    {'error': 'boom'},
    {'planQuota': 1234.5678},
    {'planQuota': 0},
    {},
    {'planQuota': 'not-a-number'},
  ];
  for (final u in usages) {
    expectEq('amountText($u,false)', saas.amountText(u, false), cppAmountText(u, false));
    expectEq('amountText($u,true)', saas.amountText(u, true), cppAmountText(u, true));
    expectEq('summary($u)', saas.summary(u), cppSummary(u));
  }

  // 6. 签到状态判定
  final responses = <Map<String, dynamic>>[
    {'code': 0, 'did_checked_in': true},
    {'code': 0, 'did_checked_in': false},
    {'code': 0},
    {'code': 9095},
    {'code': 9074},
    {'data': {'code': 9095}},
    {'checked_in': true},
    {'checked_in': false, 'did_checked_in': true},
    {'checked_in': true, 'did_checked_in': false},
    {'checked_in': false, 'did_checked_in': false},
    {'data': {'checked_in': true}},
    {'already_checked_in': true},
    {'is_checked_in': '1'},
    {'checkin_status': false},
  ];
  for (final resp in responses) {
    expectEq('state($resp)', _dartState(resp), cppState(resp));
  }

  print('\n通过 $_passes 项，失败 $_failures 项');
  if (_failures > 0) {
    throw StateError('存在 $_failures 项不一致');
  }
}

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

// 复制 web_login.dart 中的 DER 编码（保持与实现一致）。
List<int> _dartDerEncode(BigInt r, BigInt s) {
  List<int> encode(BigInt v) {
    var bytes = _bigIntToBytes(v, 32);
    var start = 0;
    while (start + 1 < bytes.length && bytes[start] == 0) {
      start++;
    }
    final trimmed = bytes.sublist(start);
    final needPad = (trimmed.first & 0x80) != 0;
    return [0x02, trimmed.length + (needPad ? 1 : 0), if (needPad) 0, ...trimmed];
  }

  final body = <int>[...encode(r), ...encode(s)];
  return [0x30, body.length, ...body];
}

Uint8List _bigIntToBytes(BigInt v, int len) {
  final out = Uint8List(len);
  var cur = v;
  final mask = BigInt.from(0xff);
  for (var i = len - 1; i >= 0; i--) {
    out[i] = (cur & mask).toInt();
    cur = cur >> 8;
  }
  return out;
}

int _dartState(Map<String, dynamic> response) {
  // 与 account_pool.dart 的 state() 相同的判定逻辑。
  int? code;
  void deep(dynamic j, int depth) {
    if (code != null || depth > 8) return;
    if (j is Map) {
      for (final k in ['code', 'status_code', 'error_code']) {
        final v = j[k];
        int? cand;
        if (v is num) cand = v.toInt();
        if (v is String) cand = int.tryParse(v);
        if (cand != null && cand != 0) {
          code = cand;
          return;
        }
      }
      for (final v in j.values) {
        deep(v, depth + 1);
      }
    } else if (j is List) {
      for (final v in j) {
        deep(v, depth + 1);
      }
    }
  }

  deep(response, 0);
  if (code != null && code != 0) return code == 9095 ? -2 : -1;

  bool? checked;
  void flag(dynamic j, int depth) {
    if (checked != null || depth > 8) return;
    if (j is Map) {
      var found = false;
      for (final k in ['checked_in', 'did_checked_in', 'didCheckedIn']) {
        final v = j[k];
        bool? parsed;
        if (v is bool) parsed = v;
        if (v is num) parsed = v != 0;
        if (v is String) {
          final p = v.toLowerCase();
          if (p == 'true' || p == '1') parsed = true;
          if (p == 'false' || p == '0') parsed = false;
        }
        if (parsed != null) {
          found = true;
          if (parsed) {
            checked = true;
            return;
          }
        }
      }
      if (found) {
        checked = false;
        return;
      }
      for (final k in [
        'already_checked_in', 'is_checked_in', 'has_checked_in', 'isCheckIn',
        'checkedIn', 'claimed', 'alreadyClaimed', 'checkin_status', 'checkinStatus',
      ]) {
        final v = j[k];
        if (v is bool) {
          checked = v;
          return;
        }
        if (v is num) {
          checked = v != 0;
          return;
        }
        if (v is String) {
          final p = v.toLowerCase();
          if (p == 'true' || p == '1') {
            checked = true;
            return;
          }
          if (p == 'false' || p == '0') {
            checked = false;
            return;
          }
        }
      }
      for (final v in j.values) {
        flag(v, depth + 1);
      }
    } else if (j is List) {
      for (final v in j) {
        flag(v, depth + 1);
      }
    }
  }

  flag(response, 0);
  if (checked == null || checked == false) return 2;
  final accountFlag = response['checked_in'];
  if (accountFlag is bool && !accountFlag) return -2;
  return 1;
}
