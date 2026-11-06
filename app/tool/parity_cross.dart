// parity_cross.dart - Dart ↔ C++ 加密互操作验证。
//
// 验证双向：
//   1. C++ 生成密钥 → Dart 用同一标量签名 → C++ 验证（证明 Dart 签名格式与算法正确）
//   2. Dart 生成密钥 → Dart 签名 → C++ 验证
//   3. C++ DPAPI 加密 → Dart 解密；Dart 加密 → C++ 解密
//
// 用法：dart run tool/parity_cross.dart
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as c;
import 'package:ffi/ffi.dart';
import 'package:pointycastle/api.dart'
    show PrivateKeyParameter, ParametersWithRandom, KeyParameter;
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/secp256r1.dart';
import 'package:pointycastle/random/fortuna_random.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';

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

String _hex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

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

/// 与 web_login.dart 相同的 DER 编码。
List<int> derEncode(BigInt r, BigInt s) {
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

/// 与 web_login.dart 相同的签名流程（32 字节标量 → DER base64）。
String dartSign(Uint8List scalar, String content) {
  final d = BigInt.parse(_hex(scalar), radix: 16);
  final domain = ECCurve_secp256r1();
  final signer = ECDSASigner(SHA256Digest());
  // 必须显式提供随机源：pointycastle 的 SecureRandom() 依赖全局注册表，
  // 未注册时会抛 RegistryFactoryException。
  final rnd = FortunaRandom()
    ..seed(KeyParameter(Uint8List.fromList(
        List<int>.generate(32, (_) => Random.secure().nextInt(256)))));
  signer.init(
      true,
      ParametersWithRandom(
          PrivateKeyParameter(ECPrivateKey(d, domain)), rnd));
  final sig = signer.generateSignature(
      Uint8List.fromList(utf8.encode(content))) as ECSignature;
  return base64Encode(derEncode(sig.r, sig.s));
}

/// 与 web_login.dart 相同的公钥推导（SPKI DER base64）。
String dartPubDer(Uint8List scalar) {
  final d = BigInt.parse(_hex(scalar), radix: 16);
  final domain = ECCurve_secp256r1();
  final q = (domain.G * d)!;
  final x = q.x!.toBigInteger()!;
  final y = q.y!.toBigInteger()!;
  final der = <int>[
    0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
    0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
    0x04,
    ..._bigIntToBytes(x, 32),
    ..._bigIntToBytes(y, 32),
  ];
  return base64Encode(der);
}

// ---------- DPAPI（与 credentials.dart 相同） ----------

final _crypt32 = DynamicLibrary.open('crypt32.dll');
final _kernel32 = DynamicLibrary.open('kernel32.dll');

final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _CryptN = Int32 Function(Pointer<_DataBlob> pIn, Pointer<Utf16> szDesc,
    Pointer<Uint32> pEnt, Pointer<Uint32> pRes, Pointer<Uint32> pPrompt, Uint32 flags,
    Pointer<_DataBlob> pOut);
typedef _CryptD = int Function(Pointer<_DataBlob> pIn, Pointer<Utf16> szDesc,
    Pointer<Uint32> pEnt, Pointer<Uint32> pRes, Pointer<Uint32> pPrompt, int flags,
    Pointer<_DataBlob> pOut);

final _protect = _crypt32.lookupFunction<_CryptN, _CryptD>('CryptProtectData');
final _unprotect = _crypt32.lookupFunction<_CryptN, _CryptD>('CryptUnprotectData');
typedef _FreeN = Pointer<Uint8> Function(Pointer<Uint8>);
typedef _FreeD = Pointer<Uint8> Function(Pointer<Uint8>);
final _localFree = _kernel32.lookupFunction<_FreeN, _FreeD>('LocalFree');

Uint8List dpapi(Uint8List bytes, bool decrypt) {
  final inBlob = calloc<_DataBlob>();
  final outBlob = calloc<_DataBlob>();
  final data = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
  try {
    for (var i = 0; i < bytes.length; i++) {
      data[i] = bytes[i];
    }
    inBlob.ref
      ..cbData = bytes.length
      ..pbData = data;
    final desc = decrypt ? nullptr : 'TraeRelay account'.toNativeUtf16();
    final ok = decrypt
        ? _unprotect(inBlob, nullptr, nullptr, nullptr, nullptr, 0x1, outBlob)
        : _protect(inBlob, desc, nullptr, nullptr, nullptr, 0x1, outBlob);
    if (desc != nullptr) calloc.free(desc);
    if (ok == 0) throw StateError('DPAPI 失败');
    final n = outBlob.ref.cbData;
    final out = Uint8List(n);
    for (var i = 0; i < n; i++) {
      out[i] = outBlob.ref.pbData[i];
    }
    _localFree(outBlob.ref.pbData);
    return out;
  } finally {
    calloc.free(inBlob);
    calloc.free(outBlob);
    calloc.free(data);
  }
}

void main() {
  // 1. C++ 生成密钥 → Dart 用同标量签名 → C++ 验证
  final gen = runCpp(['genkey']);
  final lines = gen.split(RegExp(r'\r?\n')).where((l) => l.isNotEmpty).toList();
  final privLine = lines.firstWhere((l) => l.startsWith('priv='));
  final pubLine = lines.firstWhere((l) => l.startsWith('pub='));
  final cppPriv = base64Decode(privLine.substring(5));
  final cppPub = pubLine.substring(4);

  const content = 'POST\n/trae/api/v3/oauth/ExchangeToken\nono9krqynydwx5\nrt-abc\n1750000000\nnonce123';
  final dartSig = dartSign(cppPriv, content);
  final verifyOut = runCpp(['verify', cppPub, content, dartSig]);
  check('C++ 验证 Dart 签名', verifyOut == 'verify=OK', verifyOut);

  // Dart 推导的公钥应与 C++ 导出的公钥逐字节一致
  final dartPub = dartPubDer(cppPriv);
  check('Dart 推导公钥 == C++ 导出公钥', dartPub == cppPub,
      '\n  dart: $dartPub\n  cpp : $cppPub');

  // 2. C++ 自签自验（基准自检）
  final cppSign = runCpp(['sign', content]);
  final cppLines = cppSign.split(RegExp(r'\r?\n')).where((l) => l.isNotEmpty).toList();
  final cppSigB64 = cppLines.firstWhere((l) => l.startsWith('sig=')).substring(4);
  final cppSignPub = cppLines.firstWhere((l) => l.startsWith('pub=')).substring(4);
  final selfVerify = runCpp(['verify', cppSignPub, content, cppSigB64]);
  check('C++ 自签自验', selfVerify == 'verify=OK', selfVerify);

  // 3. Dart 随机标量 → Dart 签名 → C++ 验证
  final rng = Random.secure();
  final scalar = Uint8List.fromList(List<int>.generate(32, (_) => rng.nextInt(256)));
  final d = BigInt.parse(_hex(scalar), radix: 16);
  if (d > BigInt.zero) {
    final pub = dartPubDer(scalar);
    final sig = dartSign(scalar, content);
    final out = runCpp(['verify', pub, content, sig]);
    check('C++ 验证 Dart 自生成密钥签名', out == 'verify=OK', out);
  }

  // 4. DPAPI 双向
  const plain = '{"userId":"abc","token":"xyz","host":"https://api.trae.cn"}';
  final cppDpapi = runCpp(['protect', plain]);
  final cppCipher = cppDpapi.substring(6);
  final dartPlain = utf8.decode(dpapi(base64Decode(cppCipher), true));
  check('Dart 解密 C++ DPAPI 密文', dartPlain == plain, dartPlain);

  final dartCipher = base64Encode(dpapi(Uint8List.fromList(utf8.encode(plain)), false));
  final cppPlain = runCpp(['unprotect', dartCipher]);
  check('C++ 解密 Dart DPAPI 密文', cppPlain == 'plain=$plain', cppPlain);

  // 5. 往返：Dart 加密 → Dart 解密
  final roundTrip = utf8.decode(dpapi(dpapi(Uint8List.fromList(utf8.encode(plain)), false), true));
  check('Dart DPAPI 往返', roundTrip == plain);

  print('\n通过 $_passes 项，失败 $_failures 项');
  if (_failures > 0) exit(1);
}
