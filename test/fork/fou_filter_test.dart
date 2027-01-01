// Fork feature test:
//   Servant filter "Fous": sum of 3*, 4* and 5* fous, using the lower one of HP and ATK
//
// Run: flutter test test/fork --dart-define=APP_PATH=/path/to/app/data
import 'package:flutter_test/flutter_test.dart';

import 'package:chaldea/app/modules/servant/filter.dart';
import 'package:chaldea/models/models.dart';

import '../test_init.dart';

const int kAltria = 100100;

void main() async {
  await initiateForTest();

  final altria = db.gameData.servantsById[kAltria]!;

  SvtStatus status((int, int, int) hp, (int, int, int) atk, {bool favorite = true}) => SvtStatus(
    cur: SvtPlan(
      favorite: favorite,
      fouHp3: hp.$1,
      fouHp4: hp.$2,
      fouHp5: hp.$3,
      fouAtk3: atk.$1,
      fouAtk4: atk.$2,
      fouAtk5: atk.$3,
    ),
  );

  Set<SvtFouState> matched(SvtStatus stat) => {
    for (final state in SvtFouState.values)
      if (ServantFilterPage.filter(SvtFilterData()..fouStatus.options = {state}, altria, svtStat: stat)) state,
  };

  test('chip labels', () {
    expect(SvtFouState.values.map((e) => e.shownName), ['<1k', '=1k', '>1k <2k', '=2k', '>2k <3k', '=3k', 'HP != ATK']);
  });

  test('equal HP and ATK match exactly one chip', () {
    for (final (fou, state) in [
      ((0, 0, 0), SvtFouState.below1k),
      ((19, 0, 0), SvtFouState.below1k),
      ((20, 0, 0), SvtFouState.equal1k),
      ((20, 1, 0), SvtFouState.below2k),
      ((20, 49, 0), SvtFouState.below2k),
      ((20, 50, 0), SvtFouState.equal2k),
      ((20, 50, 1), SvtFouState.below3k),
      ((20, 50, 9), SvtFouState.below3k),
      ((20, 50, 10), SvtFouState.equal3k),
      // tiers are summed even if a lower one is not full
      ((20, 0, 10), SvtFouState.equal2k),
    ]) {
      expect(matched(status(fou, fou)), {state}, reason: '$fou');
    }
  });

  test('different HP and ATK: lower one is used, and HP != ATK matches', () {
    expect(matched(status((20, 50, 10), (20, 0, 0))), {SvtFouState.equal1k, SvtFouState.hpAtkDiffer});
    expect(matched(status((20, 0, 0), (20, 50, 10))), {SvtFouState.equal1k, SvtFouState.hpAtkDiffer});
    // also within the same range
    expect(matched(status((20, 10, 0), (20, 20, 0))), {SvtFouState.below2k, SvtFouState.hpAtkDiffer});
  });

  test('HP != ATK compares totals, not single tiers', () {
    // 1000 each, from different tiers
    expect(matched(status((20, 0, 0), (0, 50, 0))), {SvtFouState.equal1k});
  });

  test('servant not owned -> hidden', () {
    expect(matched(status((20, 0, 0), (20, 0, 0), favorite: false)), isEmpty);
  });

  test('reset clears the filter', () {
    final filter = SvtFilterData()..fouStatus.options = {SvtFouState.equal3k};
    filter.reset();
    expect(filter.fouStatus.options, isEmpty);
  });
}
