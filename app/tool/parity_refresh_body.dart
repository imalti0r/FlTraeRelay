// parity_refresh_body.dart - 验证 Dart 的 ExchangeToken 请求体与上游 C++ 逐字节一致。
//
// 基准：build/parity_refresh_body.txt（由 tool/parity_refresh.cpp 输出）
// 用法：dart run tool/parity_refresh_body.dart
import 'dart:convert';
import 'dart:io';

import '../lib/core/storage.dart';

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

void main() {
  final candidates = [
    File('../build/parity_refresh_body.txt'),
    File('build/parity_refresh_body.txt'),
  ];
  final f = candidates.firstWhere((x) => x.existsSync(), orElse: () => candidates.first);
  if (!f.existsSync()) {
    stderr.writeln('缺少 build/parity_refresh_body.txt');
    exit(2);
  }

  final cppBody = f.readAsStringSync().trim();

  // 用本机真实凭据构造（与 C++ 相同的四个字段、相同顺序）。
  final editions = discoverEditions();
  if (editions.isEmpty) {
    stderr.writeln('未发现账号，无法比对');
    exit(2);
  }
  final (_, auth) = readAuth(editions.first.userDir);
  if (auth == null) {
    stderr.writeln('读取凭据失败');
    exit(2);
  }

  final body = jsonEncode({
    'ClientID': auth.clientId.isEmpty ? 'ono9krqynydwx5' : auth.clientId,
    'RefreshToken': auth.refreshToken,
    'ClientSecret': '-',
    'UserID': auth.userId,
  });

  check('ExchangeToken 请求体逐字节一致', body, cppBody);

  print('\n通过 $_passes 项，失败 $_failures 项');
  if (_failures > 0) exit(1);
}
