// Fork feature test:
//  NP Damage & Crit Damage: "Propose Fou Up" (fous raised to the next thousand, gain per servant)
//
// Run: flutter test test/fork --dart-define=APP_PATH=/path/to/app/data
import 'package:flutter_test/flutter_test.dart';

import 'package:chaldea/app/battle/models/battle.dart';
import 'package:chaldea/app/modules/battle/td_damage/model.dart';
import 'package:chaldea/models/models.dart';

import '../test_init.dart';

void main() async {
  await initiateForTest();

  final altria = db.gameData.servantsById[100100]!;

  setUp(() {
    db.settings.battleSim.tdDmgOptions = TdDamageOptions()
      ..initBuffs()
      ..usePlayerSvt = PreferPlayerSvtDataSource.none
      ..tdR5 = 1;
  });

  test('next thousand, 3000 stays', () {
    for (final (fou, next) in [
      (0, 1000),
      (950, 1000),
      (1000, 2000),
      (1020, 2000),
      (1980, 2000),
      (2000, 3000),
      (2900, 3000),
      (3000, 3000),
    ]) {
      expect(TdProposal.nextFou(fou), next, reason: '$fou');
    }
  });

  test('HP and ATK are raised on their own, NP level is not', () {
    final data = PlayerSvtData.svt(altria)
      ..atkFou = 1500
      ..hpFou = 2000
      ..tdLv = 1;
    TdProposal.fouUp.raise(data);
    expect((data.atkFou, data.hpFou, data.tdLv), (2000, 3000, 1));
    TdProposal.fouUp.raise(data);
    expect((data.atkFou, data.hpFou), (3000, 3000));
    expect(TdProposal.fouUp.canRaise(data), isFalse);
  });

  test('only one proposal at a time: NP up leaves fous alone and the other way around', () {
    db.settings.battleSim.tdDmgOptions.fouHpAtk = 1000;
    final solver = TdDmgSolver();
    (int, int) levels() {
      final data = solver.getSvtData(altria, 4)!;
      return (data.tdLv, data.atkFou);
    }

    expect(levels(), (1, 1000));
    solver.raising = TdProposal.npUp;
    expect(levels(), (2, 1000));
    solver.raising = TdProposal.fouUp;
    expect(levels(), (1, 2000));
  });

  test('Fou Up on both pages, NP Up only on NP Damage', () {
    expect(TdDmgSolver().proposals, [TdProposal.npUp, TdProposal.fouUp]);
    expect(TdDmgSolver(critMode: true).proposals, [TdProposal.fouUp]);
  });

  test('crit cards of a servant are not mixed up', () {
    final keys = {
      for (final card in TdDmgSolver.kCritCardTypes)
        TdDmgSolver.proposalKey(TdDmgResult(PlayerSvtData.svt(altria), BattleData())..critCardType = card),
    };
    expect(keys.length, 3);
  });

  for (final critMode in [false, true]) {
    test('raised fous increase the damage (${critMode ? 'crit' : 'NP'})', () async {
      Future<Map<String, int>> damages(TdProposal? raising) async {
        final solver = TdDmgSolver(critMode: critMode)..raising = raising;
        await solver.calculateServants([altria]);
        return {for (final result in solver.results) TdDmgSolver.proposalKey(result): result.totalDamage};
      }

      final base = await damages(null);
      final raised = await damages(TdProposal.fouUp);
      expect(base, isNotEmpty);
      expect(raised.keys.toSet(), base.keys.toSet());
      for (final key in base.keys) {
        expect(raised[key]!, greaterThan(base[key]!), reason: key);
      }
    });
  }
}
