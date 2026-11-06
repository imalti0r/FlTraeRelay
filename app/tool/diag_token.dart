// diag_token.dart - 诊断当前账号 token 状态与刷新链路（只读，不写任何文件）。
// 用法：dart run tool/diag_token.dart
import 'dart:io';

import '../lib/core/account_pool.dart';
import '../lib/core/storage.dart';
import '../lib/core/token_refresh.dart';

void main() async {
  final editions = discoverEditions();
  print('发现发行版: ${editions.length}');
  for (final ed in editions) {
    final (err, auth) = readAuth(ed.userDir);
    if (auth == null) {
      print('  ${ed.label}: 读取失败 $err');
      continue;
    }
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    print('  ${ed.label}');
    print('    userId=${auth.userId}');
    print('    token=${auth.accessToken.length} 字符');
    print('    refreshToken=${auth.refreshToken.length} 字符');
    print('    expiredTs=${auth.expiredTs} (${DateTime.fromMillisecondsSinceEpoch(auth.expiredTs * 1000)})');
    print('    now=$now 已过期=${auth.expiredTs > 0 && auth.expiredTs < now}');
    print('    needsRefresh=${needsRefresh(auth, now)}');
    print('    host=${auth.host}');

    if (needsRefresh(auth, now)) {
      print('    尝试刷新…');
      final rr = await exchangeToken(auth);
      print('    刷新 ok=${rr.ok} error=${rr.error}');
      if (rr.ok && rr.auth != null) {
        print('    新 token=${rr.auth!.accessToken.length} 字符');
        print('    新 expiredTs=${rr.auth!.expiredTs}');
      }
    }
  }
}
