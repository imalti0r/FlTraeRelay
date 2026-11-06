// parity_real.dart - 用上游真实 C++ 程序输出的基准值比对 Dart 实现。
// 基准由 tool/parity_harness.cpp 编译执行生成（见 build/parity_baseline.txt）。
//
// 用法：dart run tool/parity_real.dart
import 'dart:convert';
import 'dart:io';

import '../lib/core/crypto_x.dart';
import '../lib/core/saas.dart' as saas;

var _passes = 0;
var _failures = 0;

void check(String label, String actual, String expected) {
  if (actual == expected) {
    _passes++;
  } else {
    _failures++;
    print('FAIL $label\n  dart    : $actual\n  cpp     : $expected');
  }
}

void main() {
  // 基准文件由仓库根目录的 parity_harness.exe 生成。
  final candidates = [
    File('../build/parity_baseline.txt'),
    File('build/parity_baseline.txt'),
  ];
  final f = candidates.firstWhere((x) => x.existsSync(), orElse: () => candidates.first);
  if (!f.existsSync()) {
    stderr.writeln('缺少基准文件 build/parity_baseline.txt');
    exit(2);
  }
  final lines = f.readAsLinesSync().where((l) => l.contains('\t')).toList();

  for (final line in lines) {
    final idx = line.indexOf('\t');
    final key = line.substring(0, idx);
    final expected = line.substring(idx + 1);
    if (key.startsWith('checkin:')) {
      final uid = key.substring('checkin:'.length);
      String actual;
      try {
        actual = checkinDeviceId(uid);
      } catch (e) {
        actual = 'THROW:$e';
      }
      // C++ 的异常文案是 "Missing checkin user ID"；只比对"是否抛异常"。
      if (expected.startsWith('THROW:')) {
        check(key, actual.startsWith('THROW:') ? expected : actual, expected);
      } else {
        check(key, actual, expected);
      }
    } else if (key.startsWith('b64:')) {
      // C++ base64Encode 带填充；Dart 的 base64UrlNoPad 去填充，这里比原始 base64。
      final s = key.substring('b64:'.length);
      check(key, base64Encode(utf8.encode(s)), expected);
    } else if (key.startsWith('host:')) {
      final h = key.substring('host:'.length);
      String actual;
      try {
        actual = saas.checkedHost(h);
      } catch (e) {
        actual = 'THROW:${e is StateError ? e.message : e}';
      }
      if (expected.startsWith('THROW:')) {
        check(key, actual.startsWith('THROW:') ? expected : actual, expected);
      } else {
        check(key, actual, expected);
      }
    } else if (key.startsWith('amt_')) {
      final Map<String, Map<String, dynamic>> cases = {
        'amt_err_personal': {'error': 'boom'},
        'amt_err_paygo': {'error': 'boom'},
        'sum_err': {'error': 'boom'},
        'amt_num_personal': {'planQuota': 1234.5678},
        'amt_num_paygo': {'planQuota': 1234.5678},
        'sum_num': {'planQuota': 1234.5678},
        'amt_zero_personal': {'planQuota': 0},
        'sum_zero': {'planQuota': 0},
        'amt_empty_personal': <String, dynamic>{},
        'amt_empty_paygo': <String, dynamic>{},
        'sum_empty': <String, dynamic>{},
      };
      final u = cases[key]!;
      final actual = key.startsWith('sum_') ? saas.summary(u) : saas.amountText(u, key.endsWith('paygo'));
      check(key, actual, expected);
    }
  }

  print('\n通过 $_passes 项，失败 $_failures 项');
  if (_failures > 0) exit(1);
}
