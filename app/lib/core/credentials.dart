// credentials.dart - 凭据库：DPAPI 加密的账号凭据 + index.json 索引。
// 对应 C++ src/accounts/Credentials.cpp。
//
// 目录布局（与 C++ 一致，落在数据目录下）：
//   auth/index.json        索引（source/active/rows，明文 JSON）
//   auth/<id>.dpapi        单个账号的加密凭据（CryptProtectData，当前 Windows 用户）
//
// 与 C++ 的差异：C++ 把 auth/ 放在 exeDir()，这里放在 %APPDATA%\FlTraeRelay。

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'auth.dart';
import 'crypto_x.dart';
import 'request_device.dart';
import 'saas.dart' as saas;
import 'storage.dart' show parseExpiry;

// ---------- DPAPI（CryptProtectData / CryptUnprotectData） ----------

final _crypt32 = DynamicLibrary.open('crypt32.dll');
final _kernel32 = DynamicLibrary.open('kernel32.dll');

final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _CryptProtectN = Int32 Function(
    Pointer<_DataBlob> pDataIn, Pointer<Utf16> szDesc, Pointer<Uint32> pOptEntropy,
    Pointer<Uint32> pReserved, Pointer<Uint32> pPrompt, Uint32 dwFlags, Pointer<_DataBlob> pDataOut);
typedef _CryptProtectD = int Function(Pointer<_DataBlob> pDataIn, Pointer<Utf16> szDesc,
    Pointer<Uint32> pOptEntropy, Pointer<Uint32> pReserved, Pointer<Uint32> pPrompt, int dwFlags,
    Pointer<_DataBlob> pDataOut);

final _cryptProtectData = _crypt32.lookupFunction<_CryptProtectN, _CryptProtectD>('CryptProtectData');
final _cryptUnprotectData =
    _crypt32.lookupFunction<_CryptProtectN, _CryptProtectD>('CryptUnprotectData');

typedef _LocalFreeN = Pointer<Uint8> Function(Pointer<Uint8> hMem);
typedef _LocalFreeD = Pointer<Uint8> Function(Pointer<Uint8> hMem);
final _localFree = _kernel32.lookupFunction<_LocalFreeN, _LocalFreeD>('LocalFree');

const int _cryptProtectUiForbidden = 0x1;

/// DPAPI 加密 / 解密。失败抛异常（对应 C++ protect）。
Uint8List _dpapi(Uint8List bytes, bool decrypt) {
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
        ? _cryptUnprotectData(inBlob, nullptr, nullptr, nullptr, nullptr,
            _cryptProtectUiForbidden, outBlob)
        : _cryptProtectData(inBlob, desc, nullptr, nullptr, nullptr,
            _cryptProtectUiForbidden, outBlob);
    if (desc != nullptr) calloc.free(desc);

    if (ok == 0) {
      throw StateError('无法解密或加密凭据，请使用保存时的 Windows 用户');
    }
    final n = outBlob.ref.cbData;
    final out = Uint8List(n);
    final p = outBlob.ref.pbData;
    for (var i = 0; i < n; i++) {
      out[i] = p[i];
    }
    // 清零并释放
    for (var i = 0; i < n; i++) {
      p[i] = 0;
    }
    _localFree(p);
    return out;
  } finally {
    calloc.free(inBlob);
    calloc.free(outBlob);
    calloc.free(data);
  }
}

// ---------- 凭据行（UI 展示） ----------

/// 对应 C++ struct CredentialRow。
class CredentialRow {
  String id = '';
  String name = '';
  String source = '';
  String creditError = '';
  int acquired = 0;
  int creditTime = 0;
  double credits = -1;
  bool enabled = false;
  bool enterprise = false;
  bool autoCheckin = false;
  int checkinDay = 0;
  int checkinResult = 2;
  String tenantName = '';
  Map<String, dynamic> enterpriseUsage = {};

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'source': source,
        'creditError': creditError,
        'acquired': acquired,
        'creditTime': creditTime,
        'credits': credits,
        'enabled': enabled,
        'enterprise': enterprise,
        'autoCheckin': autoCheckin,
        'checkinDay': checkinDay,
        'checkinResult': checkinResult,
        'tenantName': tenantName,
        'enterpriseUsage': enterpriseUsage,
      };
}

/// 凭据库单例（对应 C++ credentials 命名空间）。
class CredentialStore {
  CredentialStore(this.baseDir, {RequestDevice? device}) : device = device ?? RequestDevice();
  final RequestDevice device;

  /// 数据目录（%APPDATA%\FlTraeRelay）。
  final String baseDir;

  Map<String, dynamic> _registry = {
    'source': 'default',
    'active': '',
    'rows': <dynamic>[],
  };
  bool _initialized = false;
  bool _healthy = true;
  String notice = '';
  bool refreshing = false;

  String get root => '$baseDir${Platform.pathSeparator}auth';

  String _indexPath() => '$root${Platform.pathSeparator}index.json';

  String source() => (_registry['source'] ?? 'default').toString();

  bool get healthy => _healthy;

  List<dynamic> get _rows {
    final r = _registry['rows'];
    return r is List ? r : const [];
  }

  String _str(dynamic j, String key) {
    if (j is! Map) return '';
    final v = j[key];
    return v is String ? v : '';
  }

  int _int(dynamic j, String key, [int def = 0]) {
    if (j is! Map) return def;
    final v = j[key];
    return v is num ? v.toInt() : def;
  }

  double _double(dynamic j, String key, [double def = -1]) {
    if (j is! Map) return def;
    final v = j[key];
    return v is num ? v.toDouble() : def;
  }

  bool _bool(dynamic j, String key, [bool def = false]) {
    if (j is! Map) return def;
    final v = j[key];
    return v is bool ? v : def;
  }

  /// 自动签到资格（对应 autoCheckinEnabled）：网页来源 + 非企业 + 开关为真。
  bool _autoCheckinEnabled(dynamic row) =>
      _str(row, 'source') == 'web' &&
      _str(row, 'accountType') != 'saas' &&
      _bool(row, 'autoCheckin', true);

  /// 今日是否需要签到（对应 checkinDue）。
  bool _checkinDue(dynamic row, int day, int now) {
    if (_str(row, 'accountType') == 'saas') return false;
    final src = _str(row, 'source');
    if (src == 'web') {
      if (!_autoCheckinEnabled(row)) return false;
    } else if (src != 'default' ||
        _str(_registry, 'source') != 'default' ||
        _str(row, 'id') != _str(_registry, 'active')) {
      return false;
    }
    final savedDay = _int(row, 'checkinDay');
    final result = _int(row, 'checkinResult', 2);
    if (savedDay == day && (result == 0 || result == 1 || result == -2 || result == -3)) {
      return false;
    }
    return savedDay != day || _int(row, 'checkinRetryAt') <= now;
  }

  void _migrateLegacyDirectory() {
    final legacy = '$baseDir${Platform.pathSeparator}credentials';
    if (Directory(root).existsSync() || !Directory(legacy).existsSync()) return;
    try {
      Directory(legacy).renameSync(root);
    } catch (_) {
      throw StateError('旧凭据目录迁移到 auth 失败，请关闭其他实例后重试');
    }
  }

  /// 凭据文件路径（id 只允许 0-9a-f-）。
  String _vault(String id) {
    if (id.isEmpty || RegExp(r'^[0-9a-f-]+$').hasMatch(id) == false) {
      throw StateError('凭据标识无效');
    }
    return '$root${Platform.pathSeparator}$id.dpapi';
  }

  /// 原子写入（对应 atomicWrite）：先写 .tmp 再替换。
  void _atomicWrite(String path, List<int> bytes) {
    final f = File(path);
    f.parent.createSync(recursive: true);
    final tmp = File('$path.tmp');
    tmp.writeAsBytesSync(bytes, flush: true);
    if (f.existsSync()) f.deleteSync();
    tmp.renameSync(path);
  }

  void _commit(Map<String, dynamic> next) {
    if (!_healthy) {
      throw StateError('凭据目录损坏，请先恢复 index.json，已停止覆盖');
    }
    _atomicWrite(_indexPath(), utf8.encode(const JsonEncoder.withIndent('  ').convert(next)));
    _registry = next;
  }

  /// 打包账号凭据（对应 pack）。
  Map<String, dynamic> _pack(Account a) {
    final j = <String, dynamic>{
      ...(a.auth.raw),
      'generation': a.auth.credentialGeneration,
      'token': a.auth.accessToken,
      'refreshToken': a.auth.refreshToken,
      'userId': a.auth.userId,
      'expiredAt': a.auth.expiredRaw,
      'host': a.auth.host,
      'clientId': a.auth.clientId,
      'privateBlob': a.auth.devicePrivateBlob,
      'deviceInfo': a.auth.deviceInfo,
      'machineId': a.machineId,
      'deviceId': a.deviceId,
      'editionId': a.editionId,
    };
    return j;
  }

  void _writeAccount(Account a) {
    final text = jsonEncode(_pack(a));
    final enc = _dpapi(Uint8List.fromList(utf8.encode(text)), false);
    _atomicWrite(_vault(a.auth.credentialId), enc);
  }

  /// 从索引行加载账号（对应 load）。
  Account _load(dynamic row) {
    final id = _str(row, 'id');
    final f = File(_vault(id));
    if (!f.existsSync()) throw StateError('无法读取凭据文件');
    final plain = _dpapi(Uint8List.fromList(f.readAsBytesSync()), true);
    dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(plain, allowMalformed: true));
    } catch (_) {
      throw StateError('凭据内容损坏');
    }
    if (decoded is! Map) throw StateError('凭据内容损坏');

    final auth = AuthData()
      ..raw = decoded.map((k, v) => MapEntry(k.toString(), v))
      ..credentialId = id
      ..credentialGeneration = _str(row, 'generation')
      ..accessToken = _str(decoded, 'token')
      ..refreshToken = _str(decoded, 'refreshToken')
      ..userId = _str(decoded, 'userId')
      ..expiredRaw = _str(decoded, 'expiredAt')
      ..host = _str(decoded, 'host')
      ..clientId = _str(decoded, 'clientId')
      ..devicePrivateBlob = _str(decoded, 'privateBlob');
    auth.expiredTs = parseExpiry(auth.expiredRaw);
    final di = decoded['deviceInfo'];
    if (di is Map) {
      auth.deviceInfo = di.map((k, v) => MapEntry(k.toString(), v));
    }

    final a = Account()
      ..auth = auth
      ..machineId = _str(decoded, 'machineId')
      ..deviceId = _str(decoded, 'deviceId')
      ..editionId = _str(decoded, 'editionId')
      ..nickname = _str(row, 'name')
      ..credits = _double(row, 'credits', -1);

    saas.restoreIdentity(auth);
    final eu = row is Map ? row['enterpriseUsage'] : null;
    if (eu is Map) {
      a.enterpriseUsage = eu.map((k, v) => MapEntry(k.toString(), v));
    }
    if (a.auth.accessToken.isEmpty) {
      throw StateError('凭据缺少 token，请重新登录');
    }
    return a;
  }

  int _find(String id) {
    for (var i = 0; i < _rows.length; i++) {
      if (_str(_rows[i], 'id') == id) return i;
    }
    return -1;
  }

  /// 指纹去重（对应 fingerprint）。
  String _fingerprint(Account a) {
    final saasPart = a.auth.isSaas ? '|saas|${a.auth.tenantId}' : '';
    return sha512Hex(utf8.encode('${a.auth.userId}|${a.editionId}$saasPart'));
  }

  // ---------- 对外 API ----------

  /// 先读取完整索引，由账号池逐个准备设备，单个账号失败不影响索引。
  void initialize() {
    if (_initialized) return;
    _initialized = true;
    try {
      _migrateLegacyDirectory();
      final f = File(_indexPath());
      if (f.existsSync()) {
        dynamic j;
        try {
          j = jsonDecode(f.readAsStringSync());
        } catch (_) {
          throw StateError('凭据索引损坏，未加载账号');
        }
        if (j is! Map || j['rows'] is! List) {
          throw StateError('凭据索引损坏，未加载账号');
        }
        final src = _str(j, 'source');
        if (src != 'default' && src != 'web') {
          throw StateError('凭据索引损坏，未加载账号');
        }
        _registry = j.map((k, v) => MapEntry(k.toString(), v));
      }
    } catch (e) {
      _healthy = false;
      notice = e is StateError ? e.message : '$e';
    }
  }

  String displayName(Account a) {
    final i = _find(a.auth.credentialId);
    return i >= 0 ? _str(_rows[i], 'name') : a.nickname;
  }

  String message() => notice;

  bool get busy => refreshing;

  /// 当前来源的凭据行（对应 rows）。
  List<CredentialRow> rowsFor(List<Account> accounts) {
    final out = <CredentialRow>[];
    final src = source();
    for (final r in _rows) {
      if (_str(r, 'source') != src) continue;
      final active = accounts.where((a) => a.auth.credentialId == _str(r, 'id')).firstOrNull;
      final v = CredentialRow()
        ..id = _str(r, 'id')
        ..name = _str(r, 'name')
        ..enterprise = _str(r, 'accountType') == 'saas'
        ..autoCheckin = _autoCheckinEnabled(r)
        ..checkinDay = _int(r, 'checkinDay')
        ..checkinResult = _int(r, 'checkinResult', 2)
        ..tenantName = _str(r, 'tenantName')
        ..source = _str(r, 'source')
        ..acquired = _int(r, 'acquired')
        ..credits = _double(r, 'credits', -1)
        ..creditTime = _int(r, 'creditTime')
        ..creditError = _str(r, 'creditError')
        ..enabled = _str(_registry, 'active') == _str(r, 'id') && active != null;
      final eu = r is Map ? r['enterpriseUsage'] : null;
      if (eu is Map) v.enterpriseUsage = eu.map((k, val) => MapEntry(k.toString(), val));
      if (v.enabled && active != null) {
        v.enterprise = active.auth.isSaas;
        v.tenantName = active.auth.tenantName;
        v.enterpriseUsage = saas.usage(active);
        v.credits = active.credits;
        if (active.creditsCheckedAt > v.creditTime) {
          v.creditTime = active.creditsCheckedAt;
          v.creditError = '';
        }
      }
      out.add(v);
    }
    return out;
  }

  /// 加入/更新一个账号（对应 add）。
  Future<bool> add(Account a, String src, {required bool Function(Account? account, void Function() commit) onReplaceActive}) async {
    try {
      if (!_healthy) return false;
      final original = _registry;
      final next = Map<String, dynamic>.from(_registry);
      final rows = List<dynamic>.from(_rows);
      next['rows'] = rows;

      final fingerprint = _fingerprint(a);
      var existing = -1;
      for (var i = 0; i < rows.length; i++) {
        if (_str(rows[i], 'fingerprint') == fingerprint && _str(rows[i], 'source') == src) {
          existing = i;
          break;
        }
      }
      final row = existing >= 0
          ? Map<String, dynamic>.from(rows[existing] as Map)
          : <String, dynamic>{};
      final id = existing >= 0 ? _str(row, 'id') : genUuid();
      if (!a.auth.isSaas) {
        if (existing >= 0) {
          final previous = _load(row);
          a.auth.raw['requestDevice'] = previous.auth.raw['requestDevice'] ?? <String, dynamic>{};
          if (src == 'default' && RequestDevice.validId(previous.deviceId)) {
            a.deviceId = previous.deviceId;
          }
        }
        await device.ensure(a, local: src == 'default');
        if (!identical(original, _registry)) throw StateError('凭据已变更，请重试');
      }
      a.auth.credentialId = id;
      a.auth.credentialGeneration = genUuid();

      row
        ..['id'] = id
        ..['generation'] = a.auth.credentialGeneration
        ..['source'] = src
        ..['accountType'] = a.auth.isSaas ? 'saas' : 'personal'
        ..['tenantName'] = a.auth.tenantName
        ..['enterpriseUsage'] = <String, dynamic>{}
        ..['fingerprint'] = fingerprint;
      if (_str(row, 'name').isEmpty) {
        row['name'] = a.nickname;
      } else {
        a.nickname = _str(row, 'name');
      }
      if (existing < 0 || src == 'web') {
        row['acquired'] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      }
      row
        ..['credits'] = -1
        ..['creditTime'] = 0
        ..['creditError'] = '';
      if (!row.containsKey('autoCheckin')) {
        row['autoCheckin'] = _autoCheckinEnabled(row);
      }
      if (existing >= 0) {
        rows[existing] = row;
      } else {
        rows.add(row);
      }

      if (_str(_registry, 'active') == id) {
        return onReplaceActive(a, () {
          _writeAccount(a);
          _commit(next);
        });
      }
      _writeAccount(a);
      _commit(next);
      return true;
    } catch (e) {
      notice = e is StateError ? e.message : '$e';
      return false;
    }
  }

  /// 切换来源（对应 setSource）。
  bool setSource(String src, {required bool Function(Account? account, void Function() commit) onReplaceActive}) {
    if (src != 'default' && src != 'web') return false;
    if (source() == src) return true;
    final next = Map<String, dynamic>.from(_registry)..['source'] = src;
    return _switchTo('', next, onReplaceActive: onReplaceActive);
  }

  /// 启用某个凭据（对应 enable）。
  Future<bool> enable(String id, {required bool Function(Account? account, void Function() commit) onReplaceActive}) async {
    final i = _find(id);
    if (i < 0 || _str(_rows[i], 'source') != source()) {
      notice = '请选择当前来源中的账号';
      return false;
    }
    try {
      final src = source();
      final account = await loadById(id);
      if (source() != src) throw StateError('凭据来源已切换，请重试');
      return _switchTo(id, Map.of(_registry), account: account, onReplaceActive: onReplaceActive);
    } catch (e) {
      notice = e is StateError ? e.message : '$e';
      return false;
    }
  }

  bool _switchTo(String id, Map<String, dynamic> next,
      {Account? account, required bool Function(Account? account, void Function() commit) onReplaceActive}) {
    try {
      next['active'] = id;
      if (!onReplaceActive(account, () => _commit(next))) {
        notice = '当前账号仍有请求，请等请求结束后再切换或删除';
        return false;
      }
      return true;
    } catch (e) {
      notice = e is StateError ? e.message : '$e';
      return false;
    }
  }

  /// 删除凭据（对应 remove）。
  bool remove(String id, {required bool Function(Account? account, void Function() commit) onReplaceActive}) {
    final idx = _find(id);
    if (idx < 0) {
      notice = '账号已删除';
      return false;
    }
    final next = Map<String, dynamic>.from(_registry);
    final rows = <dynamic>[];
    for (var i = 0; i < _rows.length; i++) {
      if (i != idx) rows.add(_rows[i]);
    }
    next['rows'] = rows;
    try {
      if (_str(_registry, 'active') == id) {
        if (!_switchTo('', next, onReplaceActive: onReplaceActive)) return false;
      } else {
        _commit(next);
      }
      final f = File(_vault(id));
      if (f.existsSync()) f.deleteSync();
      return true;
    } catch (e) {
      notice = e is StateError ? e.message : '$e';
      return false;
    }
  }

  /// 重命名（对应 rename）。
  bool rename(String id, String name) {
    try {
      final i = _find(id);
      if (i < 0 || name.trim().isEmpty || utf8.encode(name).length > 200) {
        notice = '名称不能为空，最多 200 字节';
        return false;
      }
      final next = Map<String, dynamic>.from(_registry);
      final rows = List<dynamic>.from(_rows);
      final row = Map<String, dynamic>.from(rows[i] as Map)..['name'] = name;
      rows[i] = row;
      next['rows'] = rows;
      _commit(next);
      return true;
    } catch (e) {
      notice = e is StateError ? e.message : '$e';
      return false;
    }
  }

  /// 令牌刷新后落盘（对应 persist）。
  bool persist(Account a) {
    if (a.auth.credentialId.isEmpty) return true;
    final i = _find(a.auth.credentialId);
    if (i < 0 || _str(_rows[i], 'generation') != a.auth.credentialGeneration) return true;
    try {
      _writeAccount(a);
      return true;
    } catch (e) {
      notice = e is StateError ? e.message : '$e';
      return false;
    }
  }

  /// 网页登录凭据刷新（对应 refreshWeb）。
  Future<String> refreshWeb(AuthData auth, dynamic webLogin) async {
    return await webLogin.refresh(auth) as String;
  }

  /// 批量刷新积分（对应 refreshAll）：回调由调用方提供。
  Future<void> refreshAll({
    required List<CredentialRow> Function() list,
    required Future<void> Function(Account) refreshCredits,
    required Future<Account> Function(String id) loadById,
    required Account? Function(String id) activeById,
  }) async {
    if (refreshing) return;
    refreshing = true;
    try {
      for (final r in list()) {
        final i = _find(r.id);
        if (i < 0) continue;
        final a = activeById(r.id) ?? await loadById(r.id);
        final before = a.creditsUpdated;
        await refreshCredits(a);
        final j = _find(r.id);
        if (j < 0) continue;
        final next = Map<String, dynamic>.from(_registry);
        final rows = List<dynamic>.from(_rows);
        final row = Map<String, dynamic>.from(rows[j] as Map)
          ..['credits'] = a.credits
          ..['accountType'] = a.auth.isSaas ? 'saas' : 'personal'
          ..['tenantName'] = a.auth.tenantName
          ..['enterpriseUsage'] = saas.usage(a);
        if (a.creditsUpdated > before) {
          row['creditTime'] = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        }
        row['creditError'] = a.creditsUpdated == before ? '刷新失败' : '';
        rows[j] = row;
        next['rows'] = rows;
        _commit(next);
      }
      notice = '';
    } catch (e) {
      notice = e is StateError ? e.message : '$e';
    } finally {
      refreshing = false;
    }
  }

  /// 开启网页登录（对应 startLogin）。
  Future<String> startLogin(Future<String> Function(Account) save, dynamic webLogin) async {
    if (refreshing) return '正在处理账号任务，请稍后重试';
    if (source() != 'web') return '请先选择网页登录凭据';
    final r = await webLogin.start(save) as dynamic;
    return (r.error as String?) ?? '';
  }

  void stopLogin(dynamic webLogin) => webLogin.stop();

  // ---------- 签到状态 ----------

  static int checkinDay() {
    final now = DateTime.now();
    return now.year * 10000 + now.month * 100 + now.day;
  }

  /// 设置某账号的自动签到开关（对应 setAutoCheckin）。
  bool setAutoCheckin(String id, bool enabled) {
    try {
      final i = _find(id);
      if (i < 0) throw StateError('账号已删除');
      final account = _load(_rows[i]);
      if (_str(_rows[i], 'source') != 'web' || account.auth.isSaas) {
        throw StateError('每日自动签到仅适用于网页登录的个人账号');
      }
      final next = Map<String, dynamic>.from(_registry);
      final rows = List<dynamic>.from(_rows);
      final row = Map<String, dynamic>.from(rows[i] as Map)..['autoCheckin'] = enabled;
      rows[i] = row;
      next['rows'] = rows;
      _commit(next);
      return true;
    } catch (e) {
      notice = e is StateError ? e.message : '$e';
      return false;
    }
  }

  /// 是否有到期待签到的账号（对应 hasDueCheckin）。
  bool hasDueCheckin(int day, int now) {
    if (day < 0 || busy) return false;
    if (!_healthy) return false;
    for (final r in _rows) {
      if (_checkinDue(r, day, now)) return true;
    }
    return false;
  }

  /// 已保存的签到结果（对应 savedCheckinResult）。
  int savedCheckinResult(String id, int day) {
    final i = _find(id);
    if (i < 0 || _int(_rows[i], 'checkinDay') != day) return 2;
    return _int(_rows[i], 'checkinResult', 2);
  }

  /// 保存签到结果（对应 saveCheckinResult）。
  void saveCheckinResult(Account account, int day, int result) {
    final i = _find(account.auth.credentialId);
    if (i < 0 || _str(_rows[i], 'generation') != account.auth.credentialGeneration) return;
    final next = Map<String, dynamic>.from(_registry);
    final rows = List<dynamic>.from(_rows);
    final row = Map<String, dynamic>.from(rows[i] as Map)
      ..['checkinDay'] = day
      ..['checkinResult'] = result
      ..['checkinRetryAt'] = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 15 * 60;
    if (account.creditsCheckedAt > 0) {
      row
        ..['credits'] = account.credits
        ..['creditTime'] = account.creditsCheckedAt
        ..['creditError'] = '';
    }
    rows[i] = row;
    next['rows'] = rows;
    _commit(next);
  }

  /// 执行到期的自动签到（对应 runAutoCheckins）。
  Future<void> runAutoCheckins({
    required bool Function() shouldStop,
    required Future<Account> Function(String id) loadById,
    required Account? Function(String id) activeById,
    required Future<int> Function(Account account) doCheckin,
    required Future<void> Function(Account account) refreshCredits,
    dynamic webLogin,
  }) async {
    if (webLogin != null && (webLogin.busy as bool)) return;
    if (refreshing) return;
    refreshing = true;
    try {
      final ids = <String>[];
      final day = checkinDay();
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      for (final r in _rows) {
        if (_checkinDue(r, day, now)) ids.add(_str(r, 'id'));
      }
      final results = <String, int>{};
      for (final id in ids) {
        if (shouldStop()) break;
        final today = checkinDay();
        try {
          final i = _find(id);
          if (i < 0 || !_checkinDue(_rows[i], today, DateTime.now().millisecondsSinceEpoch ~/ 1000)) {
            continue;
          }
          final account = activeById(id) ?? await loadById(id);
          if (account.auth.isSaas || account.auth.userId.isEmpty) {
            saveCheckinResult(account, today, -1);
            continue;
          }
          final key = '${account.editionId}:${account.auth.userId}';
          final prior = results[key];
          final result = prior ?? await doCheckin(account);
          if (prior != null && result >= 0) {
            await refreshCredits(account);
          }
          results[key] = result;
          saveCheckinResult(account, today, result);
        } catch (_) {
          // 单个账号失效不阻塞其他账号；持久化失败也要阻止频繁重试。
          final i = _find(id);
          if (i >= 0) {
            final next = Map<String, dynamic>.from(_registry);
            final rows = List<dynamic>.from(_rows);
            final row = Map<String, dynamic>.from(rows[i] as Map)
              ..['checkinDay'] = today
              ..['checkinResult'] = -1
              ..['checkinRetryAt'] = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 15 * 60;
            rows[i] = row;
            next['rows'] = rows;
            try {
              _commit(next);
            } catch (_) {}
          }
        }
      }
    } finally {
      refreshing = false;
    }
  }

  /// 全部凭据行（跨来源，供内部使用）。
  List<CredentialRow> allRows() => rowsFor(const []);

  /// 读取某个凭据对应的账号（供批量刷新使用）。
  Future<Account> loadById(String id) async {
    final i = _find(id);
    if (i < 0) throw StateError('凭据不存在');
    final row = _rows[i];
    final account = _load(row);
    final changed = await device.ensure(account, local: _str(row, 'source') == 'default');
    final current = _find(id);
    if (current < 0 || _str(_rows[current], 'generation') != account.auth.credentialGeneration) {
      throw StateError('凭据已变更，请重试');
    }
    if (changed) _writeAccount(account);
    return account;
  }
}
