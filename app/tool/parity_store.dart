// parity_store.dart - 凭据库端到端验证：DPAPI 落盘、索引、加载、切换。
//
// 用法：dart run tool/parity_store.dart
import 'dart:convert';
import 'dart:io';

import '../lib/core/auth.dart';
import '../lib/core/credentials.dart';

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

Account makeAccount(String userId, {String token = 'tok-1'}) {
  final a = Account()
    ..auth = (AuthData()
      ..accessToken = token
      ..refreshToken = 'rt-$userId'
      ..userId = userId
      ..expiredRaw = '2030-01-01T00:00:00Z'
      ..expiredTs = 1893456000
      ..host = 'https://api.trae.cn'
      ..clientId = 'ono9krqynydwx5')
    ..editionId = 'cn'
    ..machineId = 'machine-$userId'
    ..deviceId = '123456'
    ..nickname = 'Trae-$userId';
  return a;
}

Future<void> main() async {
  final tmp = Directory.systemTemp.createTempSync('fltrae_store_test_');
  try {
    final store = CredentialStore(tmp.path);

    // 1. 初始状态
    check('初始来源为 default', store.source() == 'default', store.source());

    // 2. 加入账号（DPAPI 加密落盘）
    final a1 = makeAccount('u1', token: 'tok-secret-1');
    final ok1 = await store.add(a1, 'default', onReplaceActive: (acc, commit) {
      commit();
      return true;
    });
    check('add 成功', ok1, store.notice);

    // 3. 加密文件确实落盘，且明文不出现
    final vaultFiles = Directory('${tmp.path}/auth')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.dpapi'))
        .toList();
    check('生成 .dpapi 文件', vaultFiles.length == 1, '${vaultFiles.length}');
    if (vaultFiles.isNotEmpty) {
      final raw = vaultFiles.first.readAsBytesSync();
      final text = latin1.decode(raw, allowInvalid: true);
      check('密文不含明文 token', !text.contains('tok-secret-1'));
      check('密文不是 JSON', !text.trimLeft().startsWith('{'));
      check('密文含 DPAPI 魔数', raw.length > 4 && raw[0] == 0x01);
    }

    // 4. index.json 明文可读且结构正确
    final indexFile = File('${tmp.path}/auth/index.json');
    check('index.json 存在', indexFile.existsSync());
    final idx = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    check('index.source == default', idx['source'] == 'default');
    check('index.rows 有 1 条', (idx['rows'] as List).length == 1);
    final row = (idx['rows'] as List).first as Map;
    check('row.accountType == personal', row['accountType'] == 'personal');
    check('row 有 fingerprint', (row['fingerprint'] ?? '').toString().isNotEmpty);
    check('row 有 generation', (row['generation'] ?? '').toString().isNotEmpty);

    // 5. 加载回读（DPAPI 解密）
    final loaded = await store.loadById(row['id'] as String);
    check('加载 userId 一致', loaded.auth.userId == 'u1', loaded.auth.userId);
    check('加载 token 一致', loaded.auth.accessToken == 'tok-secret-1', loaded.auth.accessToken);
    check('加载 refreshToken 一致', loaded.auth.refreshToken == 'rt-u1');
    check('加载 machineId 一致', loaded.machineId == 'machine-u1');
    check('加载 deviceId 一致', loaded.deviceId == '123456');
    check('加载 expiredTs 一致', loaded.auth.expiredTs == 1893456000);
    check('加载 host 一致', loaded.auth.host == 'https://api.trae.cn');

    // 6. 指纹去重：同 userId 再 add 应更新而非新增
    final a1b = makeAccount('u1', token: 'tok-secret-2');
    await store.add(a1b, 'default', onReplaceActive: (acc, commit) {
      commit();
      return true;
    });
    final idx2 = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    check('去重后仍 1 条', (idx2['rows'] as List).length == 1, '${(idx2['rows'] as List).length}');
    final reloaded = await store.loadById(row['id'] as String);
    check('去重后 token 已更新', reloaded.auth.accessToken == 'tok-secret-2', reloaded.auth.accessToken);

    // 7. 重命名
    check('rename 成功', store.rename(row['id'] as String, '我的账号'));
    final idx3 = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    check('名称已写入', ((idx3['rows'] as List).first as Map)['name'] == '我的账号');

    // 8. 第二账号 + 指纹不同
    final a2 = makeAccount('u2');
    await store.add(a2, 'default', onReplaceActive: (acc, commit) {
      commit();
      return true;
    });
    final idx4 = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    check('两个账号', (idx4['rows'] as List).length == 2, '${(idx4['rows'] as List).length}');
    final fps = (idx4['rows'] as List).map((r) => (r as Map)['fingerprint']).toSet();
    check('指纹互不相同', fps.length == 2);

    // 9. 删除账号（清理密文）
    final rows = idx4['rows'] as List;
    final id2 = (rows.last as Map)['id'] as String;
    check('remove 成功', store.remove(id2, onReplaceActive: (acc, commit) {
      commit();
      return true;
    }), store.notice);
    final idx5 = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    check('删除后剩 1 条', (idx5['rows'] as List).length == 1);
    check('密文已删除', !File('${tmp.path}/auth/$id2.dpapi').existsSync());

    // 10. 企业账号：isSaas 判定与 accountType
    final saasAuth = AuthData()
      ..accessToken = 'saas-tok'
      ..refreshToken = 'saas-rt'
      ..userId = 'ent-1'
      ..host = 'https://console.enterprise.trae.cn'
      ..tenantId = 'tenant-1'
      ..tenantName = '某企业'
      ..loginScope = 'saas';
    saasAuth.psd['scope'] = 'saas';
    saasAuth.raw = {
      'account': {
        'scope': 'saas',
        'loginScope': 'saas',
        'tenant_id': 'tenant-1',
        'tenant_name': '某企业',
        'saasBootConfig': {'apiHost': 'https://console.enterprise.trae.cn'},
      }
    };
    final entAcc = Account()
      ..auth = saasAuth
      ..editionId = 'cn'
      ..nickname = '企业账号';
    check('isSaas 判定', entAcc.auth.isSaas);
    final okEnt = await store.add(entAcc, 'web', onReplaceActive: (acc, commit) {
      commit();
      return true;
    });
    check('企业账号 add 成功', okEnt, store.notice);
    final idx6 = jsonDecode(indexFile.readAsStringSync()) as Map<String, dynamic>;
    final entRow = (idx6['rows'] as List)
        .cast<Map>()
        .firstWhere((r) => r['accountType'] == 'saas', orElse: () => {});
    check('企业行 accountType == saas', entRow.isNotEmpty);
    check('企业行 tenantName 写入', entRow['tenantName'] == '某企业', '${entRow['tenantName']}');

    // 11. 企业账号加载后身份恢复
    final entLoaded = await store.loadById(entRow['id'] as String);
    check('企业加载 isSaas', entLoaded.auth.isSaas);
    check('企业加载 tenantId', entLoaded.auth.tenantId == 'tenant-1');
    check('企业加载 host', entLoaded.auth.host == 'https://console.enterprise.trae.cn');

    // 12. 凭据标识校验（非法 id 必须拒绝）
    try {
      await store.loadById('../evil');
      check('非法 id 应抛异常', false);
    } catch (_) {
      _passes++;
    }

    // 13. 签到结果持久化
    final today = CredentialStore.checkinDay();
    store.saveCheckinResult(entLoaded, today, -3);
    check('签到结果读回', store.savedCheckinResult(entRow['id'] as String, today) == -3);
    check('非当日返回 2', store.savedCheckinResult(entRow['id'] as String, today - 1) == 2);

    // 14. 逐账号自动签到开关（企业账号必须拒绝）
    final autoOk = store.setAutoCheckin(entRow['id'] as String, true);
    check('企业账号拒绝自动签到', !autoOk, store.notice);

    print('\n通过 $_passes 项，失败 $_failures 项');
    if (_failures > 0) exit(1);
  } finally {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  }
}
