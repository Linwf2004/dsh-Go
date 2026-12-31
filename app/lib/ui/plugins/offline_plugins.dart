import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../runtime/runtime_bridge.dart';
import '../../runtime/runtime_state.dart';
import '../../state/safe_mode_state.dart';
import '../common/app_dialog.dart';
import '../common/brief_notice.dart';
import '../common/list_page_row.dart';
import 'plugin_widgets.dart';

/// autodisable2: the banner for plugins the host disabled by itself after a
/// startup failure, so the person can see what was switched off and turn it
/// back on from the installed list. Shown until dismissed.
class AutoDisabledBanner extends ConsumerWidget {
  const AutoDisabledBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notices = ref.watch(autoDisabledPluginsProvider).value ?? const <AutoDisabledPlugin>[];
    if (notices.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
        decoration: BoxDecoration(
          color: theme.colorScheme.errorContainer,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(
                '引擎启动失败，已自动禁用插件：${notices.map((n) => n.name).join('、')}。'
                '插件文件和数据都还在，可在下方列表里重新启用。',
                style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onErrorContainer),
              ),
            ),
            TextButton(
              onPressed: () => unawaited(() async {
                await ref.read(runtimeBridgeProvider).clearAutoDisabledPlugins();
                ref.invalidate(autoDisabledPluginsProvider);
              }()),
              child: const Text('知道了'),
            ),
          ],
        ),
      ),
    );
  }
}

/// autodisable2: 「已安装」 while the iOS local engine is stopped or failed to
/// start. The engine's plugin manager is unreachable then, so this reads and
/// writes the profile manifest through the native host instead: disable and
/// uninstall work offline and take effect at the next engine start.
class OfflineInstalledPluginsSliver extends ConsumerStatefulWidget {
  const OfflineInstalledPluginsSliver({super.key});

  @override
  ConsumerState<OfflineInstalledPluginsSliver> createState() => _OfflineInstalledPluginsSliverState();
}

class _OfflineInstalledPluginsSliverState extends ConsumerState<OfflineInstalledPluginsSliver> {
  final _busy = <String>{};
  bool _stopping = false;

  /// autodisable2: the engine auto-starts (or hangs in starting), which used
  /// to lock this page with no way out. Stop it here and wait until the
  /// phase leaves busy/running so the switches unlock in place.
  Future<void> _stopEngine() async {
    if (_stopping) return;
    setState(() => _stopping = true);
    try {
      await ref.read(localRuntimeProvider.notifier).stop();
      for (var i = 0; i < 100; i++) {
        final phase = ref.read(localRuntimeProvider).status.phase;
        if (!phase.isBusy && phase != RuntimePhase.running) break;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      ref.invalidate(offlinePluginBundlesProvider);
      if (mounted) {
        final phase = ref.read(localRuntimeProvider).status.phase;
        showBriefNotice(
          context,
          !phase.isBusy && phase != RuntimePhase.running
              ? '引擎已停下，现在可以离线禁用或卸载插件。'
              : '引擎还没停下，请稍等或到引擎页查看状态。',
        );
      }
    } on Object {
      if (mounted) showBriefNotice(context, '停引擎失败，请到引擎页重试。');
    } finally {
      if (mounted) setState(() => _stopping = false);
    }
  }

  Future<void> _run(String name, Future<void> Function() action, String done) async {
    if (_busy.contains(name)) return;
    setState(() => _busy.add(name));
    try {
      await action();
      ref.invalidate(offlinePluginBundlesProvider);
      ref.invalidate(thirdPartyPluginsProvider);
      if (mounted) showBriefNotice(context, done);
    } on PlatformException catch (error) {
      if (mounted) showBriefNotice(context, error.message ?? '操作失败，请重试。');
    } on Object {
      if (mounted) showBriefNotice(context, '操作失败，请重试。');
    } finally {
      if (mounted) setState(() => _busy.remove(name));
    }
  }

  Future<void> _toggle(OfflinePluginBundle bundle, bool enabled) => _run(
    bundle.name,
    () => ref.read(runtimeBridgeProvider).setOfflinePluginEnabled(bundle.name, enabled),
    enabled ? '已启用 ${bundle.name}，下次启动引擎时生效。' : '已禁用 ${bundle.name}，下次启动引擎时生效。',
  );

  Future<void> _remove(OfflinePluginBundle bundle) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text('卸载 ${bundle.name}？'),
        content: const Text('引擎未启动，将离线卸载：删除插件文件、启用记录和残留引用，插件的设置和数据保留。下次启动引擎时生效。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('卸载')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _run(
      bundle.name,
      () => ref.read(runtimeBridgeProvider).removeOfflinePlugin(bundle.name),
      '已卸载 ${bundle.name}，下次启动引擎时生效。',
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final phase = ref.watch(localRuntimeProvider.select((s) => s.status.phase));
    final engineBusy = phase.isBusy || phase == RuntimePhase.running;
    final async = ref.watch(offlinePluginBundlesProvider);
    final bundles = [...?async.value]
      ..sort((a, b) {
        if (a.enabled != b.enabled) return a.enabled ? -1 : 1;
        return a.name.compareTo(b.name);
      });
    return SliverList.list(
      children: [
        const AutoDisabledBanner(),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Text(
            engineBusy
                ? '本机引擎正在启动或运行。停下引擎后即可在这里离线禁用或卸载插件。'
                : '本机引擎未启动。已安装插件可在这里离线禁用或卸载，改动在下次启动引擎时生效。',
            style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
        if (engineBusy)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: FilledButton.icon(
              onPressed: _stopping ? null : () => unawaited(_stopEngine()),
              icon: const Icon(Icons.stop_circle_outlined),
              label: Text(_stopping ? '正在停下引擎…' : '停下引擎'),
            ),
          ),
        if (async.isLoading && bundles.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (bundles.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
            child: Text(
              '本机还没有已安装的第三方插件。',
              style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          )
        else
          ListPageCard(
            title: '已安装（离线）',
            children: [
              for (final bundle in bundles)
                ListPageRow(
                  leading: ExcludeSemantics(child: PluginAvatar(name: bundle.name, title: bundle.name)),
                  leadingWidth: 40,
                  title: bundle.name,
                  subtitle: [
                    ?bundle.version,
                    if (!bundle.installed) '未安装完整',
                    if (!bundle.enabled) '已禁用',
                    ?bundle.description,
                  ].join(' · '),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (bundle.removable)
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: '卸载',
                          onPressed: engineBusy || _busy.contains(bundle.name)
                              ? null
                              : () => unawaited(_remove(bundle)),
                        ),
                      Switch.adaptive(
                        value: bundle.enabled,
                        onChanged: feelToggle(
                          engineBusy || _busy.contains(bundle.name) || (!bundle.enabled && !bundle.installed)
                              ? null
                              : (v) => unawaited(_toggle(bundle, v)),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
      ],
    );
  }
}
