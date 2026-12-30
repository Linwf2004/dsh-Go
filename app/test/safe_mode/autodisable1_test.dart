// autodisable1: offline plugin management while the iOS engine is stopped,
// and the banner for plugins the host disabled after a startup failure.

import 'package:dsh_app/runtime/runtime_bridge.dart';
import 'package:dsh_app/runtime/runtime_state.dart';
import 'package:dsh_app/ui/plugins/offline_plugins.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../shell/golden_harness.dart';
import 'support.dart';

class _OfflineBridge extends FakeBridge {
  List<OfflinePluginBundle> bundles = const [
    OfflinePluginBundle(name: 'bad-plugin', version: '1.0.0', enabled: true, installed: true, removable: true),
    OfflinePluginBundle(name: '@scope/off-plugin', enabled: false, installed: true, removable: true),
  ];
  List<AutoDisabledPlugin> notices = const [AutoDisabledPlugin(name: 'bad-plugin', identified: true)];
  final toggles = <String>[];
  final removals = <String>[];

  @override
  Future<List<OfflinePluginBundle>> offlinePluginBundles() async => bundles;

  @override
  Future<void> setOfflinePluginEnabled(String name, bool enabled) async => toggles.add('$name=$enabled');

  @override
  Future<void> removeOfflinePlugin(String name) async => removals.add(name);

  @override
  Future<List<AutoDisabledPlugin>> autoDisabledPlugins() async => notices;

  @override
  Future<void> clearAutoDisabledPlugins() async => notices = const [];
}

void main() {
  test('offline bundle and auto-disabled rows parse from the native maps', () {
    final bundle = OfflinePluginBundle.fromMap(const {
      'name': '@scope/pkg',
      'version': '2.0.0',
      'enabled': true,
      'installed': true,
      'removable': true,
    });
    expect(bundle.name, '@scope/pkg');
    expect(bundle.enabled, isTrue);
    final notice = AutoDisabledPlugin.fromMap(const {'name': 'bad', 'at': 1767225600, 'identified': true});
    expect(notice.name, 'bad');
    expect(notice.identified, isTrue);
    expect(notice.at, isNotNull);
  });

  testWidgets('offline page lists bundles, toggles and uninstalls without the engine', (tester) async {
    final bridge = _OfflineBridge();
    final runtime = RecordingRuntime(
      const LocalRuntimeState(loaded: true, status: RuntimeStatus(phase: RuntimePhase.error)),
    );
    await tester.pumpWidget(
      goldenApp(
        home: const Scaffold(body: CustomScrollView(slivers: [OfflineInstalledPluginsSliver()])),
        brightness: Brightness.light,
        overrides: [
          runtimeBridgeProvider.overrideWithValue(bridge),
          localRuntimeProvider.overrideWith(() => runtime),
        ],
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.textContaining('已自动禁用插件'), findsOneWidget);
    expect(find.text('bad-plugin'), findsOneWidget);
    expect(find.text('@scope/off-plugin'), findsOneWidget);
    expect(find.textContaining('下次启动引擎时生效'), findsOneWidget);

    // Disable the enabled bundle offline.
    await tester.tap(find.byType(Switch).first);
    await tester.pump();
    expect(bridge.toggles, ['bad-plugin=false']);

    // Uninstall asks first, then removes.
    await tester.tap(find.byIcon(Icons.delete_outline).first);
    await tester.pumpAndSettle();
    expect(find.textContaining('卸载 bad-plugin'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, '卸载'));
    await tester.pump();
    expect(bridge.removals, ['bad-plugin']);
  });
}
