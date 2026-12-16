import 'dart:convert';
import 'dart:io';

import 'package:fltrae_relay/core/account_pool.dart';
import 'package:fltrae_relay/core/auth.dart';
import 'package:fltrae_relay/core/credentials.dart';
import 'package:fltrae_relay/core/request_device.dart';
import 'package:fltrae_relay/core/upstream.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

Account fixture() => Account()
  ..editionId = 'cn'
  ..machineId = 'machine'
  ..auth.userId = 'test'
  ..auth.accessToken = 'test-token';

bool commitChange(Account? a, void Function() commit) {
  commit();
  return true;
}

void main() {
  test('仅接受 1 至 20 位非全零数字，IDE 不回退 machineId', () {
    for (final id in [
      '',
      '000',
      '-1',
      '1 ',
      '1\n',
      '１',
      '123456789012345678901',
      42,
    ]) {
      expect(RequestDevice.validId(id), isFalse);
    }
    expect(RequestDevice.validId('00000000000000000001'), isTrue);
    final headers = ideHeaders(fixture(), '3', '4');
    expect(headers['x-device-id'], '');
    expect(headers['User-Agent'], 'TraeClient/TTNet');
    if (Platform.isWindows) {
      expect(RequestDevice.windowsVersion(), matches(r'^\d+\.\d+\.\d+$'));
    }
  });
  test('默认目录复用 AHA，缺失时重新读取，企业账号跳过', () async {
    var reads = 0;
    final device = RequestDevice(
      lookup: (edition) {
        reads++;
        expect(edition, 'cn');
        return '123';
      },
      client: MockClient((_) async => fail('unexpected request')),
    );
    final a = fixture()..deviceId = 'machine';
    expect(await device.ensure(a, local: true), isTrue);
    expect(a.deviceId, '123');
    expect(await device.ensure(a, local: true), isFalse);
    final enterprise = fixture()..auth.psd['scope'] = 'saas';
    expect(await device.ensure(enterprise, local: false), isFalse);
    expect(reads, 1);
  });
  test('网页登录注册、激活、重启和重新登录复用 DPAPI 内的设备', () async {
    final tmp = Directory.systemTemp.createTempSync('request_device_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    var calls = 0;
    final device = RequestDevice(
      osVersion: () => '10.0.22631',
      lookup: (_) => fail('web lookup'),
      client: MockClient((r) async {
        calls++;
        expect(r.headers['user-agent'], 'TraeClient/TTNet');
        expect(r.headers.containsKey('Authorization'), isFalse);
        expect(
          r.url.queryParameters['pc_uuid'],
          'd0816d28-027d-4ff4-8f68-0beaaf0f1a73',
        );
        if (r.method == 'POST') {
          final h = jsonDecode(r.body)['header'];
          expect(h['mc'], '02:a0:41:63:96:a6');
          expect(h['app_version'], '3.4.32');
          return http.Response(
            '{"device_id_str":"123","install_id_str":"456"}',
            200,
          );
        }
        expect(r.url.queryParameters['iid'], '456');
        expect(r.url.queryParameters['device_id'], '123');
        return http.Response('{"message":"success"}', 200);
      }),
    );
    final store = CredentialStore(tmp.path, device: device);
    store.setSource('web', onReplaceActive: commitChange);
    final first = fixture()..deviceId = '999';
    expect(
      await store.add(first, 'web', onReplaceActive: commitChange),
      isTrue,
      reason: store.notice,
    );
    final id = first.auth.credentialId;
    expect(first.deviceId, '123');
    final next = CredentialStore(tmp.path, device: device)..initialize();
    expect((await next.loadById(id)).deviceId, '123');
    final login = fixture()..auth.accessToken = 'new';
    expect(await next.add(login, 'web', onReplaceActive: commitChange), isTrue);
    expect((await next.loadById(id)).auth.accessToken, 'new');
    expect(login.deviceId, '123');
    expect(calls, 2);
  }, skip: !Platform.isWindows);
  test('激活失败不写入，已注册资料只重试激活', () async {
    final a = fixture()
      ..auth.raw['requestDevice'] = {'deviceId': '1', 'installId': '2'};
    var calls = 0;
    final device = RequestDevice(
      osVersion: () => '10.0.1',
      client: MockClient((r) async {
        expect(r.method, 'GET');
        return http.Response(
          calls++ == 0 ? '{}' : '{"is_activated":true}',
          200,
        );
      }),
    );
    await expectLater(device.ensure(a, local: true), throwsStateError);
    expect(a.deviceId, '');
    expect(await device.ensure(a, local: true), isTrue);
    expect(a.deviceId, '1');
  });
  test('旧凭据注册失败保留索引，其他账号可用，重试成功后持久化', () async {
    final tmp = Directory.systemTemp.createTempSync('request_device_legacy_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    var offline = true;
    final device = RequestDevice(
      osVersion: () => '10.0.1',
      client: MockClient((r) async {
        if (offline) return http.Response('', 503);
        return http.Response(
          r.method == 'POST'
              ? '{"device_id_str":"321","install_id_str":"654"}'
              : '{"message":"success"}',
          200,
        );
      }),
    );
    final store = CredentialStore(tmp.path, device: device);
    store.setSource('web', onReplaceActive: commitChange);
    final old = fixture();
    for (final a in [old, fixture()..auth.userId = 'second']) {
      a.auth.raw['requestDevice'] = {
        'deviceId': '123',
        'installId': '456',
        'activated': true,
      };
      expect(await store.add(a, 'web', onReplaceActive: commitChange), isTrue);
    }
    final id = old.auth.credentialId;
    expect(await store.enable(id, onReplaceActive: commitChange), isTrue);
    old.auth.raw.clear();
    old.deviceId = 'legacy-oauth-id';
    expect(store.persist(old), isTrue);
    final pool = AccountPool(tmp.path)
      ..credentials = CredentialStore(tmp.path, device: device);
    addTearDown(pool.dispose);
    await pool.autoDiscover();
    expect(pool.credentials.healthy, isTrue);
    expect(pool.credentials.notice, contains('503'));
    expect(pool.accounts.single.auth.userId, 'second');
    final rows = pool.credentials.rowsFor(pool.accounts);
    expect(rows, hasLength(2));
    expect(rows.first.enabled, isFalse);
    offline = false;
    await pool.autoDiscover(force: true);
    expect(pool.accounts.first.deviceId, '321');
    offline = true;
    final reopened = CredentialStore(tmp.path, device: device)..initialize();
    expect((await reopened.loadById(id)).deviceId, '321');
  }, skip: !Platform.isWindows);
}
