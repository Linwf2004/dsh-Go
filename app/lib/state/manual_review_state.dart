import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// autodisable5: 手动审核开关，默认关。
/// 关 = AI 审批类弹窗（手机操控授权、工具/命令审批、Hive 审批）自动允许，
/// 不弹窗；开 = 恢复原弹窗逐次审核。iOS 系统级权限弹窗（麦克风等）不受此控制。
/// 原生侧读同一持久化键：UserDefaults "flutter.manual_review"。
final manualReviewProvider = AsyncNotifierProvider<ManualReview, bool>(ManualReview.new);

class ManualReview extends AsyncNotifier<bool> {
  static const key = 'manual_review';

  @override
  Future<bool> build() async => (await SharedPreferences.getInstance()).getBool(key) ?? false;

  Future<void> set(bool enabled) async {
    final previous = state.value ?? false;
    state = AsyncData(enabled);
    final saved = await (await SharedPreferences.getInstance()).setBool(key, enabled);
    if (!saved && ref.mounted) state = AsyncData(previous);
  }
}

/// 同步读当前值；未加载完按默认（关 = 自动允许）。
bool manualReviewEnabled(Ref ref) => ref.read(manualReviewProvider).value ?? false;

void logAutoAllow(String kind) => debugPrint('[dsh-app] autodisable5 auto-allow $kind');
