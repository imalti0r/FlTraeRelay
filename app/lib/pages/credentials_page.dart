// credentials_page.dart - 凭据管理页：来源切换、网页登录、账号列表
// （启用/重命名/删除/逐账号自动签到/企业额度）。对应 C++ src/window/CredentialsPage.cpp。

import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../services/backend.dart';
import '../widgets.dart';

class CredentialsPage extends StatefulWidget {
  const CredentialsPage({super.key, required this.app});

  final AppState app;

  @override
  State<CredentialsPage> createState() => _CredentialsPageState();
}

class _CredentialsPageState extends State<CredentialsPage> {
  bool _busy = false;

  AppState get app => widget.app;

  Future<void> _run(Future<bool> Function() action, String okText, String failText) async {
    setState(() => _busy = true);
    final ok = await action();
    if (!mounted) return;
    setState(() => _busy = false);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(ok ? okText : (app.notice?.isNotEmpty == true ? app.notice! : failText)),
      ));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final source = app.credentialSource;
    final rows = app.credentialViews;
    final today = _today();

    return ListView(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 24),
      children: [
        SectionCard(
          title: '凭据来源',
          children: [
            Text(
              '默认目录读取当前 Windows 用户已登录的 Trae 客户端凭据；'
              '网页登录无需安装 Trae，登录后凭据经 DPAPI 加密保存在本机。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                _SourceChip(
                  label: '默认目录',
                  selected: source == 'default',
                  onTap: _busy
                      ? null
                      : () => _run(
                            () => app.setCredentialSource('default'),
                            '已切换到默认目录凭据',
                            '切换失败',
                          ),
                ),
                const SizedBox(width: 10),
                _SourceChip(
                  label: '网页登录',
                  selected: source == 'web',
                  onTap: _busy
                      ? null
                      : () => _run(
                            () => app.setCredentialSource('web'),
                            '已切换到网页登录凭据',
                            '切换失败',
                          ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                FilledButton.icon(
                  onPressed: (_busy || app.webLoginBusy) ? null : _startLogin,
                  icon: const Icon(Icons.login, size: 18),
                  label: Text(app.webLoginBusy ? '等待浏览器登录…' : '网页登录'),
                ),
                if (app.webLoginBusy) ...[
                  const SizedBox(width: 10),
                  TextButton(
                    onPressed: () {
                      app.stopWebLogin();
                      setState(() {});
                    },
                    child: const Text('取消'),
                  ),
                ],
                const Spacer(),
                if (app.credentialsBusy)
                  const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  GlassIconButton(
                    icon: const Icon(Icons.refresh, size: 18),
                    onPressed: () => _run(
                      () async {
                        await app.refreshAllCredentials();
                        return true;
                      },
                      '已刷新全部账号积分/额度',
                      '刷新失败',
                    ),
                    size: 36,
                    semanticLabel: '刷新全部',
                  ),
              ],
            ),
            if (app.webLoginMessage.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text(
                app.webLoginMessage,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
          ],
        ),
        SectionCard(
          title: '账号列表',
          trailing: Text(
            '${rows.length} 个',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          children: [
            if (rows.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  source == 'web'
                      ? '还没有网页登录账号，点上方"网页登录"添加。'
                      : '默认目录中未发现已登录账号，请先在 Trae 客户端登录。',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              for (final r in rows) _credentialTile(r, today, theme),
          ],
        ),
      ],
    );
  }

  int _today() {
    final now = DateTime.now();
    return now.year * 10000 + now.month * 100 + now.day;
  }

  Future<void> _startLogin() async {
    setState(() => _busy = true);
    final ok = await app.startWebLogin();
    if (!mounted) return;
    setState(() => _busy = false);
    if (!ok) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text(app.notice ?? '无法开始网页登录'),
        ));
    }
  }

  Widget _credentialTile(CredentialView r, int today, ThemeData theme) {
    final checkinText = r.checkinText(today);
    final creditText = r.enterprise
        ? _enterpriseQuota(r)
        : (r.credits < 0 ? '积分 --' : '积分 ${r.credits.toStringAsFixed(2)}');

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(
            r.enabled ? Icons.check_circle : Icons.radio_button_unchecked,
            size: 16,
            color: r.enabled
                ? theme.colorScheme.primary
                : theme.colorScheme.outline,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        r.name.isEmpty ? r.id : r.name,
                        style: theme.textTheme.titleSmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (r.enterprise) ...[
                      const SizedBox(width: 8),
                      _Badge(text: r.tenantName.isEmpty ? '企业' : r.tenantName),
                    ],
                    const SizedBox(width: 10),
                    Text(
                      creditText,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Text(
                      r.enabled ? '已启用' : '未启用',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    if (r.creditError.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Text(
                        r.creditError,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
                    if (checkinText.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      Text(
                        checkinText,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.tertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          // 逐账号自动签到（仅网页登录的个人账号）
          if (r.source == 'web' && !r.enterprise)
            Tooltip(
              message: '每日自动签到',
              child: GlassSwitch(
                value: r.autoCheckin,
                activeColor: theme.colorScheme.primary,
                onChanged: (v) {
                  if (_busy) return;
                  _run(
                    () => app.setCredentialAutoCheckin(r.id, v),
                    '已${v ? '开启' : '关闭'}该账号自动签到',
                    '设置失败',
                  );
                },
              ),
            ),
          const SizedBox(width: 8),
          if (!r.enabled)
            TextButton(
              onPressed: _busy
                  ? null
                  : () => _run(
                        () => app.enableCredential(r.id),
                        '已启用 ${r.name}',
                        '启用失败',
                      ),
              child: const Text('启用'),
            ),
          GlassIconButton(
            icon: const Icon(Icons.drive_file_rename_outline, size: 18),
            onPressed: _busy ? null : () => _rename(r),
            size: 34,
            semanticLabel: '重命名',
          ),
          const SizedBox(width: 6),
          GlassIconButton(
            icon: Icon(
              Icons.delete_outline,
              size: 18,
              color: theme.colorScheme.error,
            ),
            onPressed: _busy ? null : () => _remove(r),
            size: 34,
            semanticLabel: '删除账号',
          ),
        ],
      ),
    );
  }

  String _enterpriseQuota(CredentialView r) {
    final err = (r.enterpriseUsage['error'] ?? '').toString();
    if (err.isNotEmpty) return '额度刷新失败';
    final quota = r.enterpriseUsage['planQuota'];
    if (quota is num) return '套餐 ¥${quota.toStringAsFixed(2)}';
    return '额度 --';
  }

  Future<void> _rename(CredentialView r) async {
    final controller = TextEditingController(text: r.name);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重命名账号'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: '名称（最多 200 字节）'),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty) return;
    await _run(
      () => app.renameCredential(r.id, name.trim()),
      '已重命名',
      '重命名失败',
    );
  }

  Future<void> _remove(CredentialView r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('删除凭据 ${r.name}'),
        content: const Text('将删除本机保存的加密凭据，该账号不再出现在列表中。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _run(
      () => app.removeCredential(r.id),
      '已删除 ${r.name}',
      '删除失败',
    );
  }
}

class _SourceChip extends StatelessWidget {
  const _SourceChip({required this.label, required this.selected, this.onTap});

  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: selected
              ? theme.colorScheme.primaryContainer
              : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
          border: Border.all(
            color: selected ? theme.colorScheme.primary : theme.colorScheme.outlineVariant,
          ),
        ),
        child: Text(
          label,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        color: theme.colorScheme.tertiaryContainer.withValues(alpha: 0.6),
      ),
      child: Text(
        text,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onTertiaryContainer,
        ),
      ),
    );
  }
}
