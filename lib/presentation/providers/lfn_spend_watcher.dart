import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/utils/app_logger.dart';
import '../../data/services/lfn/lfn_billing.dart';
import '../../data/services/lfn/lfn_session.dart';
import '../../data/services/lfn_spend_statistics_service.dart';
import 'lfn_generation_billing.dart';

/// 应用是否处于前台可见状态，供 LFN 余额统计监听在后台暂停自动轮询。
class LfnAppVisibilityNotifier extends Notifier<bool> {
  @override
  bool build() => true;

  void setVisible(bool visible) {
    if (state == visible) return;
    state = visible;
  }
}

final lfnAppVisibleProvider = NotifierProvider<LfnAppVisibilityNotifier, bool>(
  LfnAppVisibilityNotifier.new,
);

/// 监听 LFN 钱包快照变化，自动将 AFF（图包/个人）与 NewAPI 消费写入本地统计账本。
///
/// 订阅 `lfnBillingProvider(session)` 后，普通生成、批次/流式生成、Vibe 编码、
/// 云端超分、导演工具与分块超分完成后触发的 `ref.invalidate(lfnBillingProvider)`
/// 都会自动汇总到此处，且切换账号时立即重置基线，避免把换号余额差误记为消费。
class LfnSpendWatcher extends Notifier<void> {
  String? _lastAccountKey;
  double? _lastPackageBalance;
  double? _lastPersonalBalance;
  double? _lastTotalBalance;
  double? _lastNewApiUsed;
  double? _lastNewApiBalance;

  @override
  void build() {
    final session = ref.watch(lfnSessionProvider);
    final visible = ref.watch(lfnAppVisibleProvider);
    if (session == null || !session.isCurrent) {
      _resetBaseline(null);
      return;
    }

    final accountKey = lfnSpendAccountKeyForSession(session);
    if (_lastAccountKey != accountKey) {
      _resetBaseline(accountKey);
    }

    if (!visible) return;

    final billingAsync = ref.watch(lfnBillingProvider(session));
    final billing = billingAsync.asData?.value;
    if (billing == null) return;

    _observeSnapshot(accountKey, billing);
  }

  void _resetBaseline(String? accountKey) {
    _lastAccountKey = accountKey;
    _lastPackageBalance = null;
    _lastPersonalBalance = null;
    _lastTotalBalance = null;
    _lastNewApiUsed = null;
    _lastNewApiBalance = null;
  }

  void _observeSnapshot(String accountKey, LfnBilling billing) {
    final currentPackage = billing.packageBalance;
    final currentPersonal = billing.personalBalance;
    final currentTotal = billing.totalBalance;
    final currentNewApiUsed = billing.newApiUsed;
    final currentNewApiBalance = billing.newApiBalance;

    var packageDelta = 0.0;
    var personalDelta = 0.0;
    var newApiUsdDelta = 0.0;

    if (_lastAccountKey == accountKey) {
      final hasDetailedAff =
          _lastPackageBalance != null &&
          currentPackage != null &&
          _lastPersonalBalance != null &&
          currentPersonal != null;
      if (hasDetailedAff) {
        final pkgDiff = _lastPackageBalance! - currentPackage;
        if (pkgDiff > 0) packageDelta = pkgDiff;
        final perDiff = _lastPersonalBalance! - currentPersonal;
        if (perDiff > 0) personalDelta = perDiff;
      } else {
        if (_lastPackageBalance != null && currentPackage != null) {
          final diff = _lastPackageBalance! - currentPackage;
          if (diff > 0) packageDelta = diff;
        }
        if (_lastPersonalBalance != null && currentPersonal != null) {
          final diff = _lastPersonalBalance! - currentPersonal;
          if (diff > 0) personalDelta = diff;
        }
        // 部分钱包响应只给出 totalBalance 而无分项时，回退用总额差记录。
        if (packageDelta == 0 &&
            personalDelta == 0 &&
            _lastTotalBalance != null &&
            currentTotal != null) {
          final diff = _lastTotalBalance! - currentTotal;
          if (diff > 0) personalDelta = diff;
        }
      }
      if (_lastNewApiUsed != null && currentNewApiUsed != null) {
        // 单调递增的已用总额不受中途充值干扰。
        final diff = currentNewApiUsed - _lastNewApiUsed!;
        if (diff > 0) newApiUsdDelta = diff;
      } else if (_lastNewApiBalance != null && currentNewApiBalance != null) {
        final diff = _lastNewApiBalance! - currentNewApiBalance;
        if (diff > 0) newApiUsdDelta = diff;
      }
    }

    _lastAccountKey = accountKey;
    if (currentPackage != null) _lastPackageBalance = currentPackage;
    if (currentPersonal != null) _lastPersonalBalance = currentPersonal;
    if (currentTotal != null) _lastTotalBalance = currentTotal;
    if (currentNewApiUsed != null) _lastNewApiUsed = currentNewApiUsed;
    if (currentNewApiBalance != null) {
      _lastNewApiBalance = currentNewApiBalance;
    }

    if (packageDelta > 0 || personalDelta > 0 || newApiUsdDelta > 0) {
      Future.microtask(
        () => _recordSpend(
          accountKey: accountKey,
          packageAff: packageDelta,
          personalAff: personalDelta,
          newApiUsd: newApiUsdDelta,
        ),
      );
    }
  }

  Future<void> _recordSpend({
    required String accountKey,
    required double packageAff,
    required double personalAff,
    required double newApiUsd,
  }) async {
    try {
      await ref
          .read(lfnSpendStatisticsServiceProvider.notifier)
          .recordSpend(
            accountKey: accountKey,
            packageAff: packageAff,
            personalAff: personalAff,
            newApiUsd: newApiUsd,
          );
    } catch (error) {
      AppLogger.e(
        'Failed to auto-record LFN spend: $error',
        'LfnSpendWatcher',
      );
    }
  }
}

final lfnSpendWatcherProvider = NotifierProvider<LfnSpendWatcher, void>(
  LfnSpendWatcher.new,
);
