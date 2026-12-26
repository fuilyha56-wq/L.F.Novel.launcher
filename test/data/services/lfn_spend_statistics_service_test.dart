import 'package:flutter_test/flutter_test.dart';
import 'package:lfn_launcher/data/services/lfn_spend_statistics_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'records package AFF, personal AFF, and NewAPI USD per isolated account',
    () async {
      SharedPreferences.setMockInitialValues({});
      final service = await LfnSpendStatisticsService.load();

      final accA = lfnSpendAccountKey('https://a.example', 'owner-1');
      final accB = lfnSpendAccountKey('https://a.example', 'owner-2');
      expect(accA, isNot(accB));

      final day1 = DateTime(2026, 12, 20);
      final day2 = DateTime(2026, 12, 21);

      expect(
        await service.recordSpend(
          accountKey: accA,
          packageAff: 1.25,
          personalAff: 0.75,
          newApiUsd: 0.0125,
          date: day1,
        ),
        isTrue,
      );
      expect(
        await service.recordSpend(
          accountKey: accA,
          packageAff: 2.5,
          date: day2,
        ),
        isTrue,
      );
      expect(
        await service.recordSpend(
          accountKey: accB,
          personalAff: 9.0,
          date: day2,
        ),
        isTrue,
      );

      final reloaded = await LfnSpendStatisticsService.load();
      expect(reloaded.hasDataFor(accA), isTrue);
      expect(reloaded.hasDataFor(accB), isTrue);

      final periodA = reloaded.getPeriodStats(
        accountKey: accA,
        days: 7,
        endDate: day2,
      );
      expect(periodA.coveredDays, 2);
      expect(periodA.totalPackageAff, closeTo(3.75, 1e-6));
      expect(periodA.totalPersonalAff, closeTo(0.75, 1e-6));
      expect(periodA.totalAff, closeTo(4.5, 1e-6));
      expect(periodA.totalNewApiUsd, closeTo(0.0125, 1e-9));
      expect(periodA.hasPartialCoverage, isTrue);

      final periodB = reloaded.getPeriodStats(
        accountKey: accB,
        days: 7,
        endDate: day2,
      );
      expect(periodB.totalPersonalAff, closeTo(9.0, 1e-6));
      expect(periodB.totalNewApiUsd, 0.0);
    },
  );
}
