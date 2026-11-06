// parity_checkin.dart - 用 C++ 真实状态机基准比对 Dart 的签到判定。
// 基准：build/parity_checkin_baseline.txt（由 tool/parity_checkin.cpp 生成）
//
// 用法：dart run tool/parity_checkin.dart
import 'dart:convert';
import 'dart:io';

var _passes = 0;
var _failures = 0;

void check(String label, String actual, String expected) {
  if (actual == expected) {
    _passes++;
  } else {
    _failures++;
    print('FAIL $label\n  dart: $actual\n  cpp : $expected');
  }
}

// ---------- 与 account_pool.dart 完全相同的判定逻辑 ----------

bool _parseBool(dynamic v, List<bool> out) {
  if (v is bool) {
    out[0] = v;
    return true;
  }
  if (v is num) {
    out[0] = v != 0;
    return true;
  }
  if (v is String) {
    final s = v.toLowerCase();
    if (s == 'true' || s == '1') {
      out[0] = true;
      return true;
    }
    if (s == 'false' || s == '0') {
      out[0] = false;
      return true;
    }
  }
  return false;
}

bool findCheckinFlagDeep(dynamic j, List<bool> value, [int depth = 0]) {
  if (depth > 8) return false;
  if (j is Map) {
    var found = false;
    for (final key in ['checked_in', 'did_checked_in', 'didCheckedIn']) {
      final v = j[key];
      final parsed = [false];
      if (_parseBool(v, parsed)) {
        found = true;
        if (parsed[0]) {
          value[0] = true;
          return true;
        }
      }
    }
    if (found) {
      value[0] = false;
      return true;
    }
    for (final key in [
      'already_checked_in', 'is_checked_in', 'has_checked_in', 'isCheckIn',
      'checkedIn', 'claimed', 'alreadyClaimed', 'checkin_status', 'checkinStatus',
    ]) {
      final v = j[key];
      final parsed = [false];
      if (_parseBool(v, parsed)) {
        value[0] = parsed[0];
        return true;
      }
    }
    for (final v in j.values) {
      if (v is Map || v is List) {
        final child = [false];
        if (findCheckinFlagDeep(v, child, depth + 1)) {
          value[0] = child[0];
          return true;
        }
      }
    }
    return false;
  }
  if (j is List) {
    for (final v in j) {
      if (v is Map || v is List) {
        final child = [false];
        if (findCheckinFlagDeep(v, child, depth + 1)) {
          value[0] = child[0];
          return true;
        }
      }
    }
  }
  return false;
}

bool findCodeDeep(dynamic j, List<int> code, [int depth = 0]) {
  if (depth > 8) return false;
  if (j is Map) {
    for (final key in ['code', 'status_code', 'error_code']) {
      final v = j[key];
      int? candidate;
      if (v is num) candidate = v.toInt();
      if (v is String) candidate = int.tryParse(v);
      if (candidate != null && candidate != 0) {
        code[0] = candidate;
        return true;
      }
    }
    for (final v in j.values) {
      if (v is Map || v is List) {
        if (findCodeDeep(v, code, depth + 1)) return true;
      }
    }
  }
  if (j is List) {
    for (final v in j) {
      if (v is Map || v is List) {
        if (findCodeDeep(v, code, depth + 1)) return true;
      }
    }
  }
  return false;
}

int state(Map<String, dynamic> response) {
  final code = [0];
  if (findCodeDeep(response, code) && code[0] != 0) {
    return code[0] == 9095 ? -2 : -1;
  }
  final checked = [false];
  if (!findCheckinFlagDeep(response, checked)) return -1;
  if (!checked[0]) return 2;
  final accountFlag = response['checked_in'];
  if (accountFlag is bool && !accountFlag) return -2;
  return 1;
}

void main() {
  final candidates = [
    File('../build/parity_checkin_baseline.txt'),
    File('build/parity_checkin_baseline.txt'),
  ];
  final f = candidates.firstWhere((x) => x.existsSync(), orElse: () => candidates.first);
  if (!f.existsSync()) {
    stderr.writeln('缺少 build/parity_checkin_baseline.txt');
    exit(2);
  }

  for (final line in f.readAsLinesSync()) {
    if (!line.contains('\t')) continue;
    final idx = line.indexOf('\t');
    final json = line.substring(0, idx);
    final expected = line.substring(idx + 1).trim();
    dynamic decoded;
    try {
      decoded = jsonDecode(json);
    } catch (e) {
      check(json, 'PARSE_FAIL', expected);
      continue;
    }
    final actual = state(decoded is Map<String, dynamic>
        ? decoded
        : (decoded as Map).map((k, v) => MapEntry(k.toString(), v)));
    check(json, '$actual', expected);
  }

  print('\n通过 $_passes 项，失败 $_failures 项');
  if (_failures > 0) exit(1);
}
