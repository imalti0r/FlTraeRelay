// web_login.dart - 网页登录（OAuth PKCE + 本地回调服务器 + 设备密钥签名）。
// 对应 C++ src/accounts/WebLogin.cpp。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:pointycastle/ecc/api.dart';
import 'package:pointycastle/ecc/curves/secp256r1.dart';
import 'package:pointycastle/signers/ecdsa_signer.dart';
import 'package:pointycastle/digests/sha256.dart';
import 'package:pointycastle/random/fortuna_random.dart';
import 'package:pointycastle/api.dart'
    show PrivateKeyParameter, ParametersWithRandom, KeyParameter;

import 'auth.dart';
import 'crypto_x.dart';
import 'saas.dart' as saas;
import 'storage.dart' show parseExpiry;

const String _api = 'https://api.trae.cn';
const String _client = 'ono9krqynydwx5';
const String _exchangePath = '/trae/api/v3/oauth/ExchangeToken';

/// 当前登录尝试的可变状态。
class _Attempt {
  final AuthData auth = AuthData();
  String verifier = '';
  String traceId = '';
  int port = 0;
  bool completed = false;
  final DateTime started = DateTime.now();
}

class WebLoginResult {
  WebLoginResult({required this.account, required this.error});
  final Account? account;
  final String error;
  bool get ok => account != null && error.isEmpty;
}

/// 网页登录会话管理器（单例语义，与 C++ webLogin 命名空间等价）。
class WebLogin {
  /// 当前提示文案（UI 展示）。
  String message = '';

  bool get busy => _pending;

  bool _pending = false;
  HttpServer? _server;
  Timer? _timer;

  /// 构造设备密钥与设备信息（对应 createDevice）。
  void _createDevice(AuthData auth) {
    final domain = ECCurve_secp256r1();
    final rng = Random.secure();
    final n = domain.n;

    BigInt d;
    do {
      d = BigInt.parse(
        _hex(rng, 32),
        radix: 16,
      );
    } while (d <= BigInt.zero || d >= n);

    final q = (domain.G * d)!;
    final x = q.x!.toBigInteger()!;
    final y = q.y!.toBigInteger()!;

    // 私钥：本项目自定义格式（32 字节标量的 base64），仅 Dart 版读写。
    auth.devicePrivateBlob = base64Encode(_bigIntToBytes(d, 32));

    // 公钥：SPKI DER（与 C++ 的固定前缀 + 0x04 + X + Y 完全一致）。
    final der = <int>[
      0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
      0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
      0x04,
      ..._bigIntToBytes(x, 32),
      ..._bigIntToBytes(y, 32),
    ];
    final b64 = base64Encode(der);
    final pem = StringBuffer('-----BEGIN PUBLIC KEY-----\n');
    for (var i = 0; i < b64.length; i += 64) {
      pem.write('${b64.substring(i, i + 64 > b64.length ? b64.length : i + 64)}\n');
    }
    pem.write('-----END PUBLIC KEY-----\n');

    auth.deviceInfo = {
      'DeviceID': genUuid(),
      'MachineID': sha512Hex(utf8.encode(genUuid())),
      'PlatformCode': 'IDE_PC',
      'DeviceType': 'PC',
      'DeviceName': 'TraeRelay',
      'DeviceModel': '',
      'DeviceBrand': '',
      'DeviceCPU': '',
      'OSInfo': 'Windows',
      'OSVersion': '',
      'ClientVersion': _version,
      'DevicePublicKey': pem.toString(),
    };
    auth.clientId = _client;
    auth.host = _api;
  }

  /// 设备签名（对应 signature）：ECDSA-P256/SHA256 → DER → base64。
  String _signature(AuthData auth, String content) {
    if (auth.devicePrivateBlob.isEmpty) {
      throw StateError('设备私钥缺失');
    }
    Uint8List blob;
    try {
      blob = base64Decode(auth.devicePrivateBlob);
    } catch (_) {
      throw StateError('设备私钥格式错误');
    }
    if (blob.length < 32) throw StateError('设备私钥读取失败');
    final d = BigInt.parse(_toHex(blob.sublist(0, 32)), radix: 16);
    if (d <= BigInt.zero) throw StateError('设备私钥读取失败');

    final domain = ECCurve_secp256r1();
    final signer = ECDSASigner(SHA256Digest());
    // pointycastle 的 SecureRandom() 依赖全局注册表，未注册时抛
    // RegistryFactoryException；必须显式注入 FortunaRandom 随机源。
    final rnd = FortunaRandom()
      ..seed(KeyParameter(Uint8List.fromList(
          List<int>.generate(32, (_) => Random.secure().nextInt(256)))));
    signer.init(
        true,
        ParametersWithRandom(
            PrivateKeyParameter(ECPrivateKey(d, domain)), rnd));
    final sig = signer.generateSignature(
            Uint8List.fromList(utf8.encode(content))) as ECSignature;
    return base64Encode(_derEncodeSignature(sig.r, sig.s));
  }

  /// ECDSA 签名 → ASN.1 DER SEQUENCE（对应 C++ 手工编码逻辑）。
  Uint8List _derEncodeSignature(BigInt r, BigInt s) {
    List<int> encode(BigInt v) {
      var bytes = _bigIntToBytes(v, 32);
      // 去掉前导 0，至少保留 1 字节
      var start = 0;
      while (start + 1 < bytes.length && bytes[start] == 0) {
        start++;
      }
      final trimmed = bytes.sublist(start);
      final needPad = (trimmed.first & 0x80) != 0;
      return [0x02, trimmed.length + (needPad ? 1 : 0), if (needPad) 0, ...trimmed];
    }

    final body = <int>[...encode(r), ...encode(s)];
    return Uint8List.fromList([0x30, body.length, ...body]);
  }

  /// 登录接口 POST（对应 webLogin::post）。
  Future<Map<String, dynamic>> _post(
      String path, Map<String, dynamic> body, {String token = ''}) async {
    final client = http.Client();
    try {
      final r = await client
          .post(Uri.parse('$_api$path'),
              headers: {'Content-Type': 'application/json', 'x-cloudide-token': token},
              body: jsonEncode(body))
          .timeout(const Duration(seconds: 30));
      if (r.statusCode != 200) {
        throw StateError('登录接口请求失败，HTTP ${r.statusCode}');
      }
      dynamic j;
      try {
        j = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
      } catch (_) {
        throw StateError('登录接口响应格式错误');
      }
      if (j is! Map) throw StateError('登录接口响应格式错误');
      final meta = j['ResponseMetadata'];
      if (meta is Map && meta['Error'] != null && meta['Error'] != false) {
        throw StateError('授权被服务器拒绝，请重新登录');
      }
      final v = j['Result'];
      if (v is! Map) throw StateError('登录接口未返回凭据');
      return v.map((k, val) => MapEntry(k.toString(), val));
    } finally {
      client.close();
    }
  }

  void _applyToken(AuthData a, Map<String, dynamic> v) {
    final token = (v['Token'] ?? '').toString();
    if (token.isEmpty) throw StateError('未取得有效登录令牌');
    a.accessToken = token;
    final rt = (v['RefreshToken'] ?? '').toString();
    if (rt.isNotEmpty) a.refreshToken = rt;
    final expiry = v['TokenExpireAt'];
    if (expiry is String) {
      a.expiredRaw = expiry;
    } else if (expiry is num) {
      a.expiredRaw = expiry.toInt().toString();
    }
    a.expiredTs = parseExpiry(a.expiredRaw);
  }

  String _version = '3.4.0';

  /// 设置 IDE 版本（写入 DeviceInfo.ClientVersion 与请求体）。
  void setIdeVersion(String v) {
    if (v.isNotEmpty) _version = v;
  }

  /// 刷新网页登录凭据（对应 webLogin::refresh）。
  Future<String> refresh(AuthData auth) async {
    final stamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final nonce = genUuid().replaceAll('-', '');
    final c = auth.clientId.isEmpty ? _client : auth.clientId;
    final sig = _signature(auth,
        'POST\n$_exchangePath\n$c\n${auth.refreshToken}\n$stamp\n$nonce');
    final body = <String, dynamic>{
      'ClientID': c,
      'ClientSecret': '',
      'RefreshToken': auth.refreshToken,
      'DeviceInfo': auth.deviceInfo,
      'DeviceProof': {
        'Signature': sig,
        'Timestamp': stamp,
        'Nonce': nonce,
      },
      'IDEVersion': _version,
    };
    _applyToken(auth, await _post(_exchangePath, body, token: auth.accessToken));
    return '';
  }

  /// 停止登录（关闭回调服务器与超时计时器）。
  void stop() {
    _pending = false;
    _timer?.cancel();
    _timer = null;
    try {
      _server?.close(force: true);
    } catch (_) {}
    _server = null;
  }

  // ---------- 测试入口（不改变生产路径） ----------

  /// 暴露 createDevice 供互操作测试调用。
  static void debugCreateDevice(AuthData auth) {
    final wl = WebLogin();
    wl._createDevice(auth);
  }

  /// 暴露 _signature 供互操作测试调用。
  static String debugSignature(AuthData auth, String content) {
    final wl = WebLogin();
    return wl._signature(auth, content);
  }

  /// 开始网页登录。成功返回账号（调用方负责持久化）。
  /// [save] 保存账号并返回错误文案（空串表示成功）。
  Future<WebLoginResult> start(
      Future<String> Function(Account account) save) async {
    if (_pending) {
      return WebLoginResult(account: null, error: '请先完成已打开的网页登录');
    }
    stop();

    final attempt = _Attempt();
    try {
      _createDevice(attempt.auth);
      attempt.traceId = genUuid();
      final verifierBytes = Uint8List.fromList(
          List<int>.generate(48, (_) => Random.secure().nextInt(256)));
      attempt.verifier = base64UrlNoPad(verifierBytes);
      final challenge = base64UrlNoPad(sha256Bytes(utf8.encode(attempt.verifier)));

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _server = server;
      attempt.port = server.port;

      // 30 分钟超时。
      _timer = Timer(const Duration(minutes: 30), () {
        if (_pending) {
          _pending = false;
          message = '登录已超时，请重新打开网页登录';
          stop();
        }
      });

      _pending = true;
      message = '等待官方网页登录，30 分钟内有效';

      // 异步处理回调请求（不阻塞 start 的返回）。
      unawaited(_serve(server, attempt, save));

      final params = <String, String>{
        'login_version': '1',
        'auth_from': 'trae',
        'login_channel': 'native_ide',
        'plugin_version': '2.3.90286',
        'auth_type': 'local',
        'client_id': _client,
        'redirect': '0',
        'login_trace_id': attempt.traceId,
        'auth_callback_url': 'http://127.0.0.1:${attempt.port}/authorize',
        'machine_id': (attempt.auth.deviceInfo['MachineID'] ?? '').toString(),
        'device_id': (attempt.auth.deviceInfo['DeviceID'] ?? '').toString(),
        'x_app_version': _version,
        'x_app_type': 'stable',
        'x_device_type': 'Windows',
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
      };
      params['x_device_id'] = params['device_id']!;
      params['x_machine_id'] = params['machine_id']!;

      final sb = StringBuffer('https://www.trae.cn/authorization?');
      params.forEach((k, v) {
        sb.write('$k=${Uri.encodeComponent(v)}&');
      });
      final url = sb.toString();

      try {
        // Windows：用 cmd /c start 打开默认浏览器（不阻塞）。
        await Process.run('cmd', ['/c', 'start', '', url]);
      } catch (e) {
        stop();
        return WebLoginResult(account: null, error: '无法打开默认浏览器: $e');
      }
      return WebLoginResult(account: null, error: '');
    } catch (e) {
      stop();
      return WebLoginResult(account: null, error: '$e');
    }
  }

  Future<void> _serve(HttpServer server, _Attempt attempt,
      Future<String> Function(Account account) save) async {
    try {
      await for (final req in server) {
        await _handle(req, attempt, save);
        if (attempt.completed) break;
      }
    } catch (_) {
      // 服务器关闭或请求异常：结束
    }
  }

  Future<void> _handle(HttpRequest req, _Attempt attempt,
      Future<String> Function(Account account) save) async {
    final res = req.response;
    res.headers
      ..set('Cache-Control', 'no-store')
      ..set('Referrer-Policy', 'no-referrer');

    if (req.method == 'OPTIONS') {
      res.statusCode = 204;
      await res.close();
      return;
    }

    final host = req.headers.value('host');
    if (host != '127.0.0.1:${attempt.port}' ||
        req.method != 'GET' ||
        req.uri.path != '/authorize' ||
        req.uri.query.length > 65536) {
      res.statusCode = 400;
      res.headers.contentType = ContentType.text;
      res.write('Invalid callback');
      await res.close();
      return;
    }

    if (attempt.completed ||
        !_pending ||
        DateTime.now().difference(attempt.started) > const Duration(minutes: 30)) {
      res.statusCode = 410;
      res.headers.contentType = ContentType.text;
      res.write('Login expired');
      await res.close();
      return;
    }

    try {
      final fields = _callbackFields(req.uri.query);
      final scope = (fields['scope'] ?? '').toString();
      Map<String, dynamic> user;

      if (scope == 'saas') {
        if ((fields['loginTraceID'] ?? '').toString() != attempt.traceId) {
          throw StateError('企业授权会话不匹配，请重新登录');
        }
        await saas.acceptCredential(attempt.auth, fields);
        final account = attempt.auth.raw['account'];
        user = {
          'Name': (account is Map ? account['username'] : null) ?? '企业账号',
        };
      } else {
        if (scope.isNotEmpty && scope != 'trae' && scope != 'marscode') {
          throw StateError('当前仅支持个人账号和 SaaS 企业账号');
        }
        final code = _getCode(req.uri.query);
        if (code.isEmpty) throw StateError('未收到授权码，请重新登录');
        _applyToken(
          attempt.auth,
          await _post(_exchangePath, {
            'ClientID': _client,
            'AuthCode': code,
            'CodeVerifier': attempt.verifier,
            'DeviceInfo': attempt.auth.deviceInfo,
            'IDEVersion': _version,
          }),
        );
        final info = await _post('/cloudide/api/v3/trae/GetUserInfo',
            {'ReqSource': 'IDE', 'IDEVersion': _version},
            token: attempt.auth.accessToken);
        attempt.auth.userId = (info['UserID'] ?? '').toString();
        if (attempt.auth.userId.isEmpty) {
          throw StateError('账号查询未通过验证');
        }
        user = info;
      }

      final account = Account()
        ..auth = attempt.auth
        ..machineId = (attempt.auth.deviceInfo['MachineID'] ?? '').toString()
        ..deviceId = (attempt.auth.deviceInfo['DeviceID'] ?? '').toString()
        ..editionId = 'cn';

      final rawNick =
          (user['Username'] ?? user['Name'] ?? '').toString();
      account.nickname = rawNick.isNotEmpty ? rawNick : _nicknameFor(account.auth.userId);

      final err = await save(account);
      if (err.isNotEmpty) throw StateError(err);

      attempt.completed = true;
      message = '网页登录成功，凭据已保存；请在列表中启用账号';
      res.statusCode = 200;
      res.headers.contentType = ContentType('text', 'html', charset: 'utf-8');
      res.write("<meta charset='utf-8'><h1>登录成功</h1>"
          '<p>凭据已加密保存，请返回 FlTraeRelay 启用账号。</p>');
      await res.close();
      _pending = false;
      stop();
    } catch (e) {
      message = e is StateError ? e.message : '$e';
      res.statusCode = 400;
      res.headers.contentType = ContentType('text', 'html', charset: 'utf-8');
      res.write("<meta charset='utf-8'><h1>登录未完成</h1>"
          '<p>请返回 FlTraeRelay 查看提示并重新登录。</p>');
      await res.close();
      _pending = false;
    }
  }

  static String _nicknameFor(String userId) =>
      'Trae-${userId.length > 4 ? userId.substring(userId.length - 4) : userId}';

  /// 解析回调 query（对应 callbackFields）：重复 key 直接报错。
  Map<String, dynamic> _callbackFields(String query) {
    final out = <String, dynamic>{};
    var pos = 0;
    while (pos < query.length) {
      var end = query.indexOf('&', pos);
      if (end < 0) end = query.length;
      final pair = query.substring(pos, end);
      final eq = pair.indexOf('=');
      if (eq >= 0) {
        final key = _decode(pair.substring(0, eq));
        if (out.containsKey(key)) {
          throw StateError('重复的授权回调参数');
        }
        out[key] = _decode(pair.substring(eq + 1));
      }
      if (end >= query.length) break;
      pos = end + 1;
    }
    return out;
  }

  /// 从回调 query 里取 authCodeInfo.AuthCode（对应 getCode）。
  String _getCode(String query) {
    for (final q in [query, _decode(query)]) {
      var pos = 0;
      while (pos < q.length) {
        var end = q.indexOf('&', pos);
        if (end < 0) end = q.length;
        final pair = q.substring(pos, end);
        final eq = pair.indexOf('=');
        if (eq >= 0 && _decode(pair.substring(0, eq)) == 'authCodeInfo') {
          try {
            final j = jsonDecode(_decode(pair.substring(eq + 1)));
            if (j is Map) return (j['AuthCode'] ?? '').toString();
          } catch (_) {}
        }
        if (end >= q.length) break;
        pos = end + 1;
      }
    }
    return '';
  }

  /// 百分号解码（对应 decode）：+ 视作空格。
  static String _decode(String s) {
    final out = StringBuffer();
    int digit(String c) {
      final code = c.codeUnitAt(0);
      if (code >= 0x30 && code <= 0x39) return code - 0x30;
      if (code >= 0x61 && code <= 0x66) return code - 0x61 + 10;
      if (code >= 0x41 && code <= 0x46) return code - 0x41 + 10;
      return -1;
    }

    for (var i = 0; i < s.length; i++) {
      final c = s[i];
      if (c == '%' && i + 2 < s.length) {
        final a = digit(s[i + 1]);
        final b = digit(s[i + 2]);
        if (a >= 0 && b >= 0) {
          out.writeCharCode(a * 16 + b);
          i += 2;
          continue;
        }
      }
      out.write(c == '+' ? ' ' : c);
    }
    return out.toString();
  }
}

// ---------- 数值/编码辅助 ----------

String _hex(Random rng, int bytes) {
  final sb = StringBuffer();
  for (var i = 0; i < bytes; i++) {
    sb.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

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
