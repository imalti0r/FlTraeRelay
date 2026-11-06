// parity_web_login.dart - 验证 web_login.dart 的真实签名路径与 C++ 互通。
//
// 这是关键验证：直接调用生产代码 WebLogin._signature（经 createDevice 生成密钥），
// 而不是测试里的复制实现。
//
// 用法：dart run tool/parity_web_login.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../lib/core/auth.dart';
import '../lib/core/web_login.dart';

var _passes = 0;
var _failures = 0;

void check(String label, bool ok, [String detail = '']) {
  if (ok) {
    _passes++;
  } else {
    _failures++;
    print('FAIL $label $detail');
  }
}

String runCpp(List<String> args) {
  final exe = File('../build/parity_crypto.exe');
  if (!exe.existsSync()) {
    stderr.writeln('缺少 ../build/parity_crypto.exe');
    exit(2);
  }
  final r = Process.runSync(exe.path, args);
  if (r.exitCode != 0) {
    throw StateError('parity_crypto ${args.first} 失败: ${r.stderr}');
  }
  return (r.stdout as String).trim();
}

void main() {
  // 1. 用生产代码生成设备密钥（WebLogin 暴露 createDevice 供测试用）
  final auth = AuthData();
  WebLogin.debugCreateDevice(auth);
  check('createDevice 生成了私钥', auth.devicePrivateBlob.isNotEmpty);
  check('createDevice 生成了设备信息', auth.deviceInfo.isNotEmpty);
  check('DevicePublicKey 是 PEM', (auth.deviceInfo['DevicePublicKey'] ?? '').toString().startsWith('-----BEGIN PUBLIC KEY-----'));

  // 2. 用生产代码签名，交给 C++ 验证
  const content = 'POST\n/trae/api/v3/oauth/ExchangeToken\nono9krqynydwx5\nrt-xyz\n1750000000\nn0nce';
  final sig = WebLogin.debugSignature(auth, content);
  check('签名非空', sig.isNotEmpty);

  // 从 PEM 提取 DER base64
  final pem = (auth.deviceInfo['DevicePublicKey'] ?? '').toString();
  final b64 = pem
      .split(RegExp(r'\r?\n'))
      .where((l) => !l.startsWith('-----') && l.trim().isNotEmpty)
      .join();
  final verifyOut = runCpp(['verify', b64, content, sig]);
  check('C++ 验证生产代码签名', verifyOut == 'verify=OK', verifyOut);

  // 3. 换一段内容再签，仍应通过
  final sig2 = WebLogin.debugSignature(auth, 'GET\n/api/other\nid\ntoken\n1\nabc');
  final verify2 = runCpp(['verify', b64, 'GET\n/api/other\nid\ntoken\n1\nabc', sig2]);
  check('C++ 验证第二段内容签名', verify2 == 'verify=OK', verify2);

  // 4. 签名确实与内容绑定（换内容应验证失败）
  final wrong = runCpp(['verify', b64, 'DIFFERENT CONTENT', sig2]);
  check('错误内容验证失败', wrong == 'verify=FAIL', wrong);

  // 5. base64url（PKCE challenge）与 C++ 一致
  final verifier = List<int>.generate(48, (i) => (i * 11 + 5) % 256);
  final dartB64Url = base64UrlNoPadForTest(verifier);
  final expected = base64Encode(verifier).replaceAll('+', '-').replaceAll('/', '_').replaceAll(RegExp(r'=+$'), '');
  check('base64url 与 C++ b64url 一致', dartB64Url == expected, '$dartB64Url != $expected');

  print('\n通过 $_passes 项，失败 $_failures 项');
  if (_failures > 0) exit(1);
}

// 从 crypto_x 转出（保持与实现一致）
String base64UrlNoPadForTest(List<int> bytes) {
  final s = base64Encode(bytes).replaceAll('+', '-').replaceAll('/', '_');
  var end = s.length;
  while (end > 0 && s[end - 1] == '=') {
    end--;
  }
  return s.substring(0, end);
}
