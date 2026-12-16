// account_pool.dart - 账号池：发现、并发闸门、令牌刷新、积分同步、使用记录、签到。
// 对应 C++ src/accounts/AccountPool.cpp。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'account_snapshot.dart';
import 'auth.dart';
import 'credentials.dart';
import 'crypto_x.dart';
import 'model_caps.dart';
import 'model_catalog.dart';
import 'saas.dart' as saas;
import 'storage.dart';
import 'token_refresh.dart';
import 'upstream.dart';
import 'web_login.dart';

/// 一条使用记录（usage/usage-YYYYMMDD.jsonl 的一行）。
class UsageRecord {
  UsageRecord({
    required this.ts,
    required this.account,
    required this.model,
    required this.endpoint,
    required this.input,
    required this.output,
    required this.cache,
    required this.creditsBefore,
    required this.creditsAfter,
    required this.creditsDelta,
    required this.creditsKnown,
    required this.merged,
    required this.ms,
    required this.ok,
    this.enterprise = false,
    this.detail,
  });

  final DateTime ts;
  final String account;
  final String model;
  final String endpoint;
  final int input;
  final int output;
  final int cache;
  final double creditsBefore;
  final double creditsAfter;
  final double creditsDelta;
  final bool creditsKnown;
  final bool merged;
  final int ms;
  final bool ok;

  /// 企业账号：额度是总额而非单次成本（对应 C++ UsageRecord::enterprise）。
  final bool enterprise;

  /// 请求与响应详情（可选）：{ messages: [...], text, reasoning, toolCalls: [...] }
  final Map<String, dynamic>? detail;

  Map<String, dynamic> toJson() {
    final j = <String, dynamic>{
      'ts': _tsFormat(ts),
      'account': account,
      'model': model,
      'ep': endpoint,
      'in': input,
      'out': output,
      'cache': cache,
      'before': creditsBefore,
      'after': creditsAfter,
      'delta': creditsDelta,
      'known': creditsKnown,
      'merged': merged,
      'ms': ms,
      'ok': ok,
      'enterprise': enterprise,
    };
    // detail 大（含完整对话体），独立文件存放：detail.json/<ts>.json，
    // jsonl 里只放指针，避免主记录文件膨胀。
    if (detail != null && detail!.isNotEmpty) {
      j['detail'] = detailFile;
    }
    return j;
  }

  /// 与 jsonl 行一起写入时设置的详情文件名（相对 detail 目录）。
  String detailFile = '';

  static String _tsFormat(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}

class TodayUsage {
  int requests = 0;
  int tokens = 0;
  double credits = 0;
}

/// 待落账的请求（积分差值等补查后回填）。
class _UsagePending {
  _UsagePending(this.account, this.model, this.endpoint, this.input, this.output, this.cache, this.ms,
      [this.detail]);
  final Account account;
  final String model;
  final String endpoint;
  final int input;
  final int output;
  final Map<String, dynamic>? detail;
  final int cache;
  final int ms;
  final DateTime ts = DateTime.now();
  double creditsBefore = 0;
  bool beforeKnown = false;
}

class AccountPool implements AccountProvider {
  AccountPool(this.dataDir) {
    _usageDir = '$dataDir\\usage';
  }

  /// 数据目录（%APPDATA%\FlTraeRelay，账号快照与使用记录都在其下）。
  final String dataDir;
  late String _usageDir;

  final http.Client _client = http.Client();
  final List<Account> _accounts = [];
  late AccountSnapshotStore _snapshots = AccountSnapshotStore(dataDir);

  /// 凭据库（DPAPI 加密 + index.json）。
  late CredentialStore credentials = CredentialStore(dataDir);

  /// 网页登录会话。
  late WebLogin webLogin = WebLogin();

  /// 凭据来源（default = 本机 Trae 登录态，web = 网页登录）。
  String credentialSource = 'default';

  /// 企业额度刷新回调（由 UI 层注入，可选）。
  void Function(Account account)? onEnterpriseUsageUpdated;

  int _rr = 0;
  int _maxConcurrentPerAccount = 2;
  int _minRequestIntervalMs = 0;
  String _poolSelectBy = 'credits';
  final Set<String> _disabledIds = {}; // 停用的账号 id（调度跳过）
  final Set<String> _deletedIds = {};  // 已删除的账号 id（发现跳过）
  String _ideVersion = '';
  String _ideVersionCode = '';
  bool _checkinEnabled = true;
  int _checkinHour = 10;
  int _checkinMinute = 0;
  Timer? _checkinTimer;
  DateTime _lastCheckinDay = DateTime(0);

  final List<_UsagePending> _usagePending = [];
  final List<UsageRecord> _usageCache = [];
  bool _usageCacheLoaded = false;
  DateTime _usageTodayStart = DateTime(0);
  DateTime _usageTodayEnd = DateTime(0);
  int _usageTodayCount = 0;
  int _usageTodayTokens = 0;
  double _usageTodayCredits = 0;

  // ---- AccountProvider ----
  @override
  List<Account> get accounts => List.unmodifiable(_accounts);

  @override
  Future<bool> ensureFreshToken(Account acc) => _ensureFreshToken(acc);

  // ---------- 发现 ----------

  /// 发现账号并合并私有快照：
  /// 1. 扫描当前客户端登录态（最新鲜），每个账号快照到 accounts/ 私有存储；
  /// 2. 加载全部快照——客户端切号后，历史账号从快照恢复，多账号共存；
  /// 3. 合并去重（按 userId），当前登录态覆盖同 userId 的旧快照。
  Future<void> autoDiscover({bool force = false}) async {
    if (_accounts.isNotEmpty && !force) return;
    if (force) _accounts.clear();

    // 凭据库初始化（对应 C++ credentials::initialize）：读取 index.json，
    // 恢复来源与活动账号；索引不存在时按默认目录发现并建索引。
    credentials.initialize();
    if (!credentials.healthy) return;
    credentials.notice = '';
    credentialSource = credentials.source();

    // 网页登录来源：账号全部来自凭据库（DPAPI 加密的 index + vault）。
    if (credentialSource == 'web') {
      _accounts.clear();
      for (final row in credentials.rowsFor(const [])) {
        try {
          final account = await credentials.loadById(row.id);
          if (credentials.source() != 'web') return;
          _accounts.add(account);
        } catch (e) {
          credentials.notice = e is StateError ? e.message : '$e';
        }
      }
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final merged = <String, Account>{};

    // 1) 当前客户端登录态（优先，信息最新）
    for (final ed in discoverEditions()) {
      final (err, auth) = readAuth(ed.userDir);
      if (auth == null) continue;
      final acc = Account()
        ..auth = auth
        ..editionId = ed.id
        ..machineId = readMachineId(ed.userDir)
        ..deviceId = readAhaDeviceId(ed.userDir);
      if (acc.machineId.isEmpty) {
        acc.machineId =
            sha512Hex(utf8.encode('${acc.auth.userId}${acc.auth.accessToken}')).substring(0, 32);
      }
      acc.nickname = _nicknameFor(acc.auth.userId);
      merged[acc.auth.userId] = acc;
      // 快照到私有存储（凭据与设备指纹齐全，切号后可恢复）
      _snapshots.save(
        userId: acc.auth.userId,
        auth: acc.auth,
        machineId: acc.machineId,
        deviceId: acc.deviceId,
        editionId: acc.editionId,
      );
    }

    // 2) 私有快照：恢复历史账号（当前登录态已存在的跳过）
    for (final snap in _snapshots.loadAll()) {
      if (merged.containsKey(snap.userId)) continue;
      final acc = Account()
        ..auth = snap.auth
        ..editionId = snap.editionId
        ..machineId = snap.machineId.isEmpty
            ? sha512Hex(utf8.encode('${snap.auth.userId}${snap.auth.accessToken}')).substring(0, 32)
            : snap.machineId
        ..deviceId = snap.deviceId
        ..nickname = _nicknameFor(snap.userId);
      // 快照里的 token 可能已过期：标一下，acquire 前的 ensureFreshToken 会刷
      if (acc.auth.expiredTs != 0 && acc.auth.expiredTs < now) {
        // 过期账号仍加入池子：刷新成功即可用，失败由调度隔离
      }
      merged[snap.userId] = acc;
    }

    // 3) 应用删除表
    for (final entry in merged.entries.toList()) {
      if (_deletedIds.contains('${entry.value.editionId}:${entry.key}') ||
          _deletedIds.contains(entry.key)) {
        merged.remove(entry.key);
      }
    }

    // 在临时列表上准备设备，避免 active 回调在遍历期间清空多账号池。
    final ready = <Account>[];
    for (final acc in merged.values) {
      if (credentials.source() != 'default') return;
      if (await credentials.add(acc, 'default', onReplaceActive: (_, commit) {
        commit();
        return true;
      })) {
        ready.add(acc);
      }
    }
    if (credentials.source() == 'default') {
      _accounts
        ..clear()
        ..addAll(ready);
    }
  }

  String _nicknameFor(String userId) =>
      'Trae-${userId.length > 4 ? userId.substring(userId.length - 4) : userId}';

  // ---------- 配置推送 ----------

  void updateSettings({
    required int maxConcurrentPerAccount,
    required int minRequestIntervalMs,
    required String poolSelectBy,
    required String ideVersion,
    required String ideVersionCode,
    required bool checkinEnabled,
    required int checkinHour,
    required int checkinMinute,
    Set<String> disabledAccountIds = const {},
    Set<String> deletedAccountIds = const {},
  }) {
    _maxConcurrentPerAccount = maxConcurrentPerAccount.clamp(1, 8);
    _minRequestIntervalMs = minRequestIntervalMs;
    _poolSelectBy = poolSelectBy;
    _disabledIds
      ..clear()
      ..addAll(disabledAccountIds);
    _deletedIds
      ..clear()
      ..addAll(deletedAccountIds);
    _ideVersion = ideVersion;
    credentials.device.ideVersion = ideVersion;
    _ideVersionCode = ideVersionCode;
    _checkinEnabled = checkinEnabled;
    _checkinHour = checkinHour;
    _checkinMinute = checkinMinute;
    _scheduleCheckin();
  }

  // ---------- 并发闸门 ----------

  /// 获取一个可用账号；等待 [timeout]，超时返回 null。
  /// 返回的槽位由调用方 release()；[lease] 为兜底租约——超时未释放则强制
  /// 回收，防止异常/中断路径（客户端断开、上游挂起）永久占用并发槽。
  Future<Account?> acquire(
    [Duration timeout = const Duration(seconds: 30),
    Duration lease = const Duration(minutes: 20)]) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final picked = _tryPick();
      if (picked != null) {
        _leaseTimers[picked]?.cancel();
        _leaseTimers[picked] = Timer(lease, () {
          if (picked.active > 0) {
            picked.active -= 1;
          }
          _leaseTimers.remove(picked);
        });
        return picked;
      }
      if (DateTime.now().isAfter(deadline)) return null;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  final Map<Account, Timer> _leaseTimers = {};

  Account? _tryPick() {
    if (_accounts.isEmpty) return null;
    final now = DateTime.now();
    final avail = [
      ..._accounts.where((a) => !_disabledIds.contains(a.id)),
    ];
    if (avail.isEmpty) return null;
    Account picked;
    switch (_poolSelectBy) {
      case 'roundRobin':
        // 轮询：从 _rr 起找第一个并发未满的
        picked = avail[_rr % avail.length];
        for (var i = 0; i < avail.length; i++) {
          final cand = avail[(_rr + i) % avail.length];
          if (cand.active < _maxConcurrentPerAccount) {
            picked = cand;
            _rr = (_rr + i + 1) % avail.length;
            break;
          }
        }
        break;
      case 'expiry':
        // 到期优先：token 最先过期的先用（未知的排最后），
        // 避免"临期账号额度作废浪费"。
        int expKey(Account a) =>
            a.auth.expiredTs == 0 ? 0x7FFFFFFFFFFFFFFF : a.auth.expiredTs;
        avail.sort((a, b) => expKey(a).compareTo(expKey(b)));
        picked = avail.first;
        break;
      case 'credits':
      default:
        // 余额优先：积分降序，未知(-1)排后
        avail.sort((a, b) => b.credits.compareTo(a.credits));
        picked = avail.first;
        break;
    }
    // 最小请求间隔
    if (_minRequestIntervalMs > 0 && picked.lastRequestTsMs > 0) {
      final gap = now.millisecondsSinceEpoch - picked.lastRequestTsMs;
      if (gap < _minRequestIntervalMs) {
        for (final a in avail) {
          if (!identical(a, picked) && now.millisecondsSinceEpoch - a.lastRequestTsMs >= _minRequestIntervalMs) {
            picked = a;
            break;
          }
        }
      }
    }
    if (picked.active >= _maxConcurrentPerAccount) return null;
    picked.active += 1;
    picked.lastRequestTsMs = now.millisecondsSinceEpoch;
    return picked;
  }

  /// 停用账号（调度立即跳过；正在进行的请求不受影响）。
  void disableAccount(String accountId) => _disabledIds.add(accountId);

  /// 启用账号。
  void enableAccount(String accountId) => _disabledIds.remove(accountId);

  /// 从池中移除账号（重新发现时会按删除表跳过），并删除私有快照。
  void removeAccount(String accountId) {
    _disabledIds.add(accountId);
    _accounts.removeWhere((a) => a.id == accountId);
    final uid = accountId.contains(':') ? accountId.split(':')[1] : accountId;
    _snapshots.delete(uid);
  }

  /// 账号是否被停用。
  bool isDisabled(String accountId) => _disabledIds.contains(accountId);

  void release(Account acc, bool ok, int errorCode) {
    _leaseTimers.remove(acc)?.cancel();
    if (acc.active > 0) acc.active -= 1;
    acc.lastUsedTs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  }

  bool get hasUsableAccount => _accounts.isNotEmpty;

  // ---------- 令牌 ----------

  Future<bool> _ensureFreshToken(Account acc) async {
    if (acc.retired) return false;
    // 凭据变更后先落盘（对应 C++ credentialDirty）。
    if (acc.credentialDirty) {
      if (!credentials.persist(acc)) return false;
      acc.credentialDirty = false;
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (!needsRefresh(acc.auth, now)) {
      return true;
    }
    // 企业账号：走 SaaS ExchangeToken + 身份校验。
    if (acc.auth.isSaas) {
      try {
        await saas.refreshToken(acc.auth, client: _client);
      } catch (_) {
        return acc.auth.expiredTs > now;
      }
      acc.credentialDirty = true;
      if (!credentials.persist(acc)) return false;
      acc.credentialDirty = false;
      return true;
    }
    // 网页登录凭据：走设备签名刷新。
    if (acc.auth.devicePrivateBlob.isNotEmpty) {
      try {
        await webLogin.refresh(acc.auth);
      } catch (_) {
        return acc.auth.expiredTs > now;
      }
      acc.credentialDirty = true;
      if (!credentials.persist(acc)) return false;
      acc.credentialDirty = false;
      return true;
    }
    final rr = await exchangeToken(acc.auth);
    if (!rr.ok || rr.auth == null) {
      return acc.auth.expiredTs == 0 || acc.auth.expiredTs > now;
    }
    acc.auth = rr.auth!;
    acc.credentialDirty = true;
    if (!credentials.persist(acc)) return false;
    acc.credentialDirty = false;
    return true;
  }

  /// 用给定账号替换当前活动账号（对应 AccountPool::replaceActive）。
  /// 有请求在进行时拒绝切换；[commit] 在替换前执行（用于先落盘索引）。
  bool replaceActive(Account? account, [void Function()? commit]) {
    if (_accounts.any((a) => a.active > 0)) return false;
    commit?.call();
    for (final a in _accounts) {
      if (a != account) a.retired = true;
    }
    _accounts.clear();
    if (account != null) _accounts.add(account);
    return true;
  }

  // ---------- 积分 ----------

  String _apiHost(Account acc) {
    var host = 'https://api.trae.cn';
    if (acc.auth.host.startsWith('http')) host = acc.auth.host;
    while (host.endsWith('/')) {
      host = host.substring(0, host.length - 1);
    }
    return host;
  }

  Map<String, String> _ideHeadersFor(Account acc, {bool sse = false}) =>
      ideHeaders(acc, _ideVersion, _ideVersionCode, sse: sse);

  /// 拉会员身份（ide_user_pay_status）。0=Free；-1 未知。
  Future<void> refreshPayIdentity(Account acc) async {
    try {
      final resp = await _client
          .post(Uri.parse('${_apiHost(acc)}/trae/api/v2/pay/ide_user_pay_status'),
              headers: _ideHeadersFor(acc), body: jsonEncode({'trae_client': 'IDE', 'device_id': acc.deviceId}))
          .timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        acc.payIdentity = -1;
        return;
      }
      final j = jsonDecode(utf8.decode(resp.bodyBytes));
      final value = _findPayIdentityDeep(j, 0);
      acc.payIdentity = value;
    } catch (_) {
      acc.payIdentity = -1;
    }
  }

  static int _findPayIdentityDeep(dynamic j, int depth) {
    if (depth > 6) return -1;
    if (j is Map) {
      for (final key in ['pay_identity', 'payIdentity', 'is_member', 'isMember']) {
        final v = j[key];
        if (v is num) return v.toInt();
        if (v is bool) return v ? 1 : 0;
      }
      for (final v in j.values) {
        if (v is Map || v is List) {
          final r = _findPayIdentityDeep(v, depth + 1);
          if (r >= 0) return r;
        }
      }
    } else if (j is List) {
      for (final v in j) {
        if (v is Map || v is List) {
          final r = _findPayIdentityDeep(v, depth + 1);
          if (r >= 0) return r;
        }
      }
    }
    return -1;
  }

  /// usage_summary 深搜：total - consumed 或 remaining。
  static bool _findUsageSummaryDeep(dynamic j, List<double> out, [int depth = 0]) {
    if (depth > 8) return false;
    if (j is Map) {
      final summary = j['usage_summary'];
      if (summary is Map) {
        double? number(dynamic v) {
          if (v is num) return v.toDouble();
          if (v is String) return double.tryParse(v);
          return null;
        }
        final remaining = number(summary['remaining_amount']) ?? number(summary['available_amount']);
        if (remaining != null) {
          out.add(remaining < 0 ? 0 : remaining);
          return true;
        }
        final total = number(summary['total_amount']);
        final consumed = number(summary['consumed_amount']);
        if (total != null && consumed != null) {
          final value = total - consumed;
          out.add(value < 0 ? 0 : value);
          return true;
        }
      }
      for (final v in j.values) {
        if (v is Map || v is List) {
          if (_findUsageSummaryDeep(v, out, depth + 1)) return true;
        }
      }
    } else if (j is List) {
      for (final v in j) {
        if (v is Map || v is List) {
          if (_findUsageSummaryDeep(v, out, depth + 1)) return true;
        }
      }
    }
    return false;
  }

  /// 主动刷新积分（ide_user_ent_usage）。同时把补查队列的积分差值落账。
  Future<bool> refreshCredits([Account? acc]) async {
    final targets = acc != null ? [acc] : [..._accounts];
    var anyOk = false;
    for (final a in targets) {
      if (!await _ensureFreshToken(a)) continue;
      // 企业账号：额度走 SaaS 接口，个人积分恒为未知。
      if (a.auth.isSaas) {
        try {
          await saas.refreshUsage(a, client: _client);
          anyOk = true;
          onEnterpriseUsageUpdated?.call(a);
        } catch (e) {
          a.enterpriseUsage = {
            ...a.enterpriseUsage,
            'error': e is StateError ? e.message : '$e',
          };
        }
        continue;
      }
      await refreshPayIdentity(a);
      final host = _apiHost(a);
      // 使用记录口径：此刻余额即"补查前余额"
      final beforeCredits = a.credits;
      try {
        final resp = await _client
            .post(Uri.parse('$host/trae/api/v2/pay/ide_user_ent_usage'),
                headers: _ideHeadersFor(a),
                body: jsonEncode({'require_usage': true, 'req_source': 0}))
            .timeout(const Duration(seconds: 20));
        if (resp.statusCode != 200) continue;
        final j = jsonDecode(utf8.decode(resp.bodyBytes));
        final out = <double>[];
        if (!_findUsageSummaryDeep(j, out)) continue;
        a.credits = out.first;
        a.creditsFresh = true;
        a.creditsUpdated += 1;
        a.creditsCheckedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        anyOk = true;
        _settlePending(a, beforeCredits, out.first);
      } catch (_) {}
    }
    return anyOk;
  }

  /// 把等待积分回填的记录按"补查前余额 − 补查后余额"落账。
  void _settlePending(Account a, double before, double after) {
    if (_usagePending.isEmpty) return;
    final mine = _usagePending.where((p) => identical(p.account, a)).toList();
    if (mine.isEmpty) return;
    final delta = before - after;
    for (final p in mine) {
      _usagePending.remove(p);
      final rec = UsageRecord(
        ts: p.ts,
        account: a.nickname,
        model: p.model,
        endpoint: p.endpoint,
        input: p.input,
        output: p.output,
        cache: p.cache,
        creditsBefore: before,
        creditsAfter: after,
        creditsDelta: delta,
        creditsKnown: true,
        merged: mine.length > 1,
        ms: p.ms,
        ok: true,
        detail: p.detail,
      );
      _usageAppend(rec);
    }
  }

  /// 上游 usage 事件里同步积分（notify_usage 通常携带新余额）。
  void updateCreditsFromEvent(Account acc, Map<String, dynamic> event) {
    final out = <double>[];
    if (_findUsageSummaryDeep(event, out)) {
      acc.credits = out.first;
      acc.creditsFresh = true;
    }
  }

  /// 请求收尾登记：token 已知，积分差值等补查时落账。
  void usageRecordPending(
      Account acc, ModelCaps model, String endpoint, int input, int output, int cache, int ms,
      [Map<String, dynamic>? detail]) {
    // 企业账号：额度是总额而非单次成本，直接按"无积分"落账（对齐上游 v0.17）。
    if (acc.auth.isSaas) {
      _usageAppend(UsageRecord(
        ts: DateTime.now(),
        account: acc.nickname,
        model: model.configName,
        endpoint: endpoint,
        input: input,
        output: output,
        cache: cache,
        creditsBefore: 0,
        creditsAfter: 0,
        creditsDelta: 0,
        creditsKnown: false,
        enterprise: true,
        merged: false,
        ms: ms,
        ok: true,
        detail: detail,
      ));
      return;
    }
    _usagePending.add(_UsagePending(acc, model.configName, endpoint, input, output, cache, ms, detail));
    // 延迟兜底：10 秒内没有积分回填就先按未知落账，避免记录悬挂
    Future<void>.delayed(const Duration(seconds: 10), () {
      final stuck = _usagePending.where((p) => identical(p.account, acc)).toList();
      for (final p in stuck) {
        _usagePending.remove(p);
        _usageAppend(UsageRecord(
          ts: p.ts,
          account: acc.nickname,
          model: p.model,
          endpoint: p.endpoint,
          input: p.input,
          output: p.output,
          cache: p.cache,
          creditsBefore: 0,
          creditsAfter: 0,
          creditsDelta: 0,
          creditsKnown: false,
          merged: false,
          ms: p.ms,
          ok: true,
          detail: p.detail,
        ));
      }
    });
  }

  // ---------- 使用记录 ----------

  void _usageAppend(UsageRecord r) {
    _ensureUsageDir();
    _usageCache.insert(0, r);
    final day = DateTime(r.ts.year, r.ts.month, r.ts.day);
    // 注意用 !isBefore 而非 isAfter：day == start（今天 00:00 起）必须计入，
    // 严格大于会把跨天后当天的所有增量记录全部漏掉（统计永远 0）。
    if (!day.isBefore(_usageTodayStart) && day.isBefore(_usageTodayEnd)) {
      _usageTodayCount += 1;
      _usageTodayTokens += r.input + r.output;
      if (r.creditsKnown) _usageTodayCredits += r.creditsDelta;
    }
    final y = r.ts.year.toString().padLeft(4, '0');
    final m = r.ts.month.toString().padLeft(2, '0');
    final d = r.ts.day.toString().padLeft(2, '0');
    // 详情独立文件：detail/usage-YYYYMMDD/<HHmmss-SSS>.json，
    // jsonl 主记录里只放相对指针，避免对话体撑爆主文件。
    if (r.detail != null && r.detail!.isNotEmpty) {
      final detailDir = Directory('$_usageDir\\detail\\usage-$y$m$d');
      if (!detailDir.existsSync()) detailDir.createSync(recursive: true);
      String two(int n) => n.toString().padLeft(2, '0');
      final name =
          '${two(r.ts.hour)}${two(r.ts.minute)}${two(r.ts.second)}-${r.ts.millisecond.toString().padLeft(3, '0')}.json';
      File('${detailDir.path}\\$name').writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(r.detail),
        flush: true,
      );
      r.detailFile = 'usage-$y$m$d/$name';
    }
    final f = File('$_usageDir\\usage-$y$m$d.jsonl');
    f.writeAsStringSync('${jsonEncode(r.toJson())}\n', mode: FileMode.append, flush: true);
  }

  void _ensureUsageDir() {
    final dir = Directory(_usageDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);
  }

  /// 按指针读取详情：date=YYYY-MM-DD，time=HHmmss（详情文件名前缀）。
  Map<String, dynamic>? readDetailByPointer(String date, String time) {
    final compact = date.replaceAll('-', '');
    final rel = 'usage-$compact${Platform.pathSeparator}$time.json';
    final f = File('$_usageDir${Platform.pathSeparator}detail${Platform.pathSeparator}$rel');
    if (!f.existsSync()) return null;
    try {
      final decoded = jsonDecode(f.readAsStringSync());
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// 读取一条记录的详情（请求消息与回复内容）。文件不存在返回 null。
  Map<String, dynamic>? readDetail(UsageRecord r) {
    if (r.detailFile.isEmpty) return null;
    try {
      // detailFile 内部用 '/' 分隔（jsonl 指针），这里统一转成平台分隔符
      final rel = r.detailFile.replaceAll('/', Platform.pathSeparator);
      final f = File('$_usageDir${Platform.pathSeparator}detail${Platform.pathSeparator}$rel');
      if (!f.existsSync()) return null;
      final decoded = jsonDecode(f.readAsStringSync());
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// 读取指定日期的记录（时间倒序）；limit 为 null 时不截断。
  List<UsageRecord> usagePage(DateTime day, [int? limit]) {
    _ensureUsageCache();
    final start = DateTime(day.year, day.month, day.day);
    final end = start.add(const Duration(days: 1));
    final out = <UsageRecord>[];
    for (final r in _usageCache) {
      if (!r.ts.isBefore(start) && r.ts.isBefore(end)) {
        out.add(r);
        if (limit != null && out.length >= limit) break;
      }
    }
    return out;
  }

  void _ensureUsageCache() {
    if (_usageCacheLoaded) return;
    _usageCacheLoaded = true;
    final dir = Directory(_usageDir);
    if (!dir.existsSync()) return;
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.jsonl'))
        .toList()
      ..sort((a, b) => b.path.compareTo(a.path));
    for (final f in files.take(30)) {
      try {
        for (final line in f.readAsLinesSync()) {
          if (line.trim().isEmpty) continue;
          try {
            final j = jsonDecode(line);
            if (j is Map) {
              _usageCache.add(_recordFromJson(j.map((k, v) => MapEntry(k.toString(), v))));
            }
          } catch (_) {}
        }
      } catch (_) {}
    }
    _usageCache.sort((a, b) => b.ts.compareTo(a.ts));
  }

  static UsageRecord _recordFromJson(Map<String, dynamic> j) {
    final ts = DateTime.tryParse((j['ts'] ?? '').toString().replaceFirst(' ', 'T')) ??
        DateTime.fromMillisecondsSinceEpoch(0);
    return UsageRecord(
      ts: ts,
      account: (j['account'] ?? '').toString(),
      model: (j['model'] ?? '').toString(),
      endpoint: (j['ep'] ?? '').toString(),
      input: (j['in'] as num?)?.toInt() ?? 0,
      output: (j['out'] as num?)?.toInt() ?? 0,
      cache: (j['cache'] as num?)?.toInt() ?? 0,
      creditsBefore: (j['before'] as num?)?.toDouble() ?? 0,
      creditsAfter: (j['after'] as num?)?.toDouble() ?? 0,
      creditsDelta: (j['delta'] as num?)?.toDouble() ?? 0,
      creditsKnown: j['known'] == true,
      merged: j['merged'] == true,
      ms: (j['ms'] as num?)?.toInt() ?? 0,
      ok: j['ok'] != false,
      enterprise: j['enterprise'] == true,
    )..detailFile = (j['detail'] ?? '').toString();
  }

  /// 今日汇总（本地日界，与 C++ usageCountToday 口径一致）。
  TodayUsage usageToday() {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    final todayEnd = todayStart.add(const Duration(days: 1));
    if (todayStart != _usageTodayStart || todayEnd != _usageTodayEnd) {
      _usageTodayStart = todayStart;
      _usageTodayEnd = todayEnd;
      _usageTodayCount = 0;
      _usageTodayTokens = 0;
      _usageTodayCredits = 0;
      // 跨天后必须重读磁盘：_usageCache 只含启动时已存在的记录，
      // 新一天的 jsonl 文件是运行期间新建的，不重读就永远统计不到。
      _usageCacheLoaded = false;
      _usageCache.clear();
      _ensureUsageCache();
      for (final r in _usageCache) {
        if (!r.ts.isBefore(todayStart) && r.ts.isBefore(todayEnd)) {
          _usageTodayCount += 1;
          _usageTodayTokens += r.input + r.output;
          if (r.creditsKnown) _usageTodayCredits += r.creditsDelta;
        }
      }
    }
    return TodayUsage()
      ..requests = _usageTodayCount
      ..tokens = _usageTodayTokens
      ..credits = _usageTodayCredits;
  }

  // ---------- 签到 ----------

  /// 签到标记深搜（对齐上游 v0.18 语义）：
  /// checked_in / did_checked_in / didCheckedIn 任一为真即已签到，
  /// 避免 did_checked_in=false 覆盖 checked_in=true 后重复领取。
  static bool _findCheckinFlagDeep(dynamic j, [int depth = 0]) {
    if (depth > 8) return false;
    if (j is Map) {
      var found = false;
      for (final key in ['checked_in', 'did_checked_in', 'didCheckedIn']) {
        final v = j[key];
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
          if (parsed) return true;
        }
      }
      if (found) return false;
      for (final key in [
        'already_checked_in',
        'is_checked_in',
        'has_checked_in',
        'isCheckIn',
        'checkedIn',
        'claimed',
        'alreadyClaimed',
        'checkin_status',
        'checkinStatus',
      ]) {
        final v = j[key];
        if (v is bool) return v;
        if (v is num) return v != 0;
        if (v is String) {
          final p = v.toLowerCase();
          if (p == 'true' || p == '1') return true;
          if (p == 'false' || p == '0') return false;
        }
      }
      for (final v in j.values) {
        if (v is Map || v is List) {
          if (_findCheckinFlagDeep(v, depth + 1)) return true;
        }
      }
      return false;
    } else if (j is List) {
      for (final v in j) {
        if (v is Map || v is List) {
          if (_findCheckinFlagDeep(v, depth + 1)) return true;
        }
      }
    }
    return false;
  }

  static int? _findCodeDeep(dynamic j, [int depth = 0]) {
    if (depth > 8) return null;
    if (j is Map) {
      for (final key in ['code', 'status_code', 'error_code']) {
        final v = j[key];
        int? candidate;
        if (v is num) candidate = v.toInt();
        if (v is String) candidate = int.tryParse(v);
        if (candidate != null && candidate != 0) return candidate;
      }
      for (final v in j.values) {
        if (v is Map || v is List) {
          final nested = _findCodeDeep(v, depth + 1);
          if (nested != null && nested != 0) return nested;
        }
      }
    } else if (j is List) {
      for (final v in j) {
        if (v is Map || v is List) {
          final nested = _findCodeDeep(v, depth + 1);
          if (nested != null && nested != 0) return nested;
        }
      }
    }
    return null;
  }

  /// 手动签到（对齐上游 v0.18 四态语义）。
  /// 返回 0=到账已确认、1=今日已签到、-1=失败、-2=设备已签到、-3=到账待确认。
  Future<int> doCheckin(Account acc) async {
    if (acc.auth.isSaas || acc.auth.userId.isEmpty) return -1;
    if (!await _ensureFreshToken(acc)) return -1;
    final host = acc.auth.host.isEmpty ? 'https://api.trae.cn' : acc.auth.host;
    final hdr = Map<String, String>.from(_ideHeadersFor(acc));
    // 网页登录账号：签到头用稳定设备 ID（对齐上游 v0.18）。
    if (acc.auth.devicePrivateBlob.isNotEmpty) {
      hdr['x-device-id'] = checkinDeviceId(acc.auth.userId);
    }
    final request = jsonEncode({'req_source': acc.editionId == 'work' ? 2 : 1});

    Future<Map<String, dynamic>?> post(String path) async {
      try {
        final r = await _client
            .post(Uri.parse('$host$path'),
                headers: {...hdr, 'x-request-id': genUuid()},
                body: request)
            .timeout(const Duration(seconds: 15));
        if (r.statusCode != 200) return null;
        final decoded = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
        return decoded is Map ? decoded.map((k, v) => MapEntry(k.toString(), v)) : null;
      } catch (_) {
        return null;
      }
    }

    /// 响应状态判定：1=已签、2=可签、-1=失败、-2=设备已签。
    int state(Map<String, dynamic> response) {
      final code = _findCodeDeep(response);
      if (code != null && code != 0) return code == 9095 ? -2 : -1;
      final checked = _findCheckinFlagDeep(response);
      if (!checked) return 2;
      final accountFlag = response['checked_in'];
      if (accountFlag is bool && !accountFlag) return -2;
      return 1;
    }

    final status = await post('/trae/api/v2/ug/checkin_credits/status');
    if (status == null) return -1;
    final initial = state(status);
    if (initial != 2) {
      if (initial == 1) await refreshCredits(acc);
      return initial;
    }

    // 用总额确认到账（并发聊天期间余额会变）。
    Future<double?> total() async {
      try {
        final r = await _client
            .post(Uri.parse('$host/trae/api/v2/pay/ide_user_ent_usage'),
                headers: {...hdr, 'x-request-id': genUuid()},
                body: jsonEncode({'require_usage': true, 'req_source': 0}))
            .timeout(const Duration(seconds: 15));
        if (r.statusCode != 200) return null;
        final decoded = jsonDecode(utf8.decode(r.bodyBytes, allowMalformed: true));
        if (decoded is! Map) return null;
        final code = _findCodeDeep(decoded);
        if (code != null && code != 0) return null;
        final summary = decoded['usage_summary'];
        if (summary is! Map) return null;
        final amount = summary['total_amount'];
        return amount is num ? amount.toDouble() : null;
      } catch (_) {
        return null;
      }
    }

    final before = await total();
    final claim = await post('/trae/api/v2/ug/checkin_credits/claim');
    if (claim == null) {
      // 超时可能发生在 claim 成功之后，不要盲目重放。
      final again = await post('/trae/api/v2/ug/checkin_credits/status');
      if (again != null && state(again) == 1) {
        await refreshCredits(acc);
        return -3;
      }
      return -1;
    }
    final code = _findCodeDeep(claim);
    if (code != null && code != 0) return code == 9095 ? -2 : -1;
    if (code == null) return -3;

    final statusResp = await post('/trae/api/v2/ug/checkin_credits/status');
    final confirmed = statusResp != null && state(statusResp) == 1;
    final after = await total();
    await refreshCredits(acc);
    if (confirmed && before != null && after != null && after > before) {
      return 0;
    }
    return -3;
  }

  /// 自动签到调度（对齐上游 v0.18）：到点后按凭据逐个处理已开启的账号，
  /// 不要求它们是当前启用账号；成功记录落盘，重启不重复领取。
  void _scheduleCheckin() {
    _checkinTimer?.cancel();
    _checkinTimer = Timer.periodic(const Duration(minutes: 5), (_) async {
      if (!_checkinEnabled) return;
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      if (now.hour * 60 + now.minute < _checkinHour * 60 + _checkinMinute) return;
      if (_lastCheckinDay == today) return;
      _lastCheckinDay = today;
      final day = CredentialStore.checkinDay();
      if (!credentials.hasDueCheckin(day, DateTime.now().millisecondsSinceEpoch ~/ 1000)) {
        return;
      }
      await credentials.runAutoCheckins(
        shouldStop: () => false,
        loadById: credentials.loadById,
        activeById: _activeById,
        doCheckin: doCheckin,
        refreshCredits: refreshCredits,
        webLogin: webLogin,
      );
      await refreshCredits();
    });
  }

  /// 按凭据 id 找当前活动账号实例（避免重复 refresh token 轮换）。
  Account? _activeById(String id) {
    for (final a in _accounts) {
      if (a.auth.credentialId == id) return a;
    }
    return null;
  }

  /// 账号是否为企业 SaaS。
  static bool isEnterpriseAccount(Account a) => a.auth.isSaas;

  /// 服务关闭时的清理（延时兜底的定时器随 isolate 退出自动回收）。
  void dispose() {
    _checkinTimer?.cancel();
    for (final t in _leaseTimers.values) {
      t.cancel();
    }
    _leaseTimers.clear();
    _client.close();
  }
}
