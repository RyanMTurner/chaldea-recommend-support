// Fork feature test:
//  Command Code sort option "Value": sort by the value of the filtered effects
//
// Run: flutter test test/fork --dart-define=APP_PATH=/path/to/app/data
import 'package:flutter_test/flutter_test.dart';

import 'package:chaldea/models/gamedata/effect.dart';
import 'package:chaldea/models/models.dart';

import '../test_init.dart';

void main() async {
  await initiateForTest();

  List<CommandCode> sorted(CmdCodeFilterData filter, Iterable<CommandCode> codes) {
    final values = {for (final cc in codes) cc.id: filter.effectValue(cc)};
    return codes.toList()..sort(
      (a, b) => CmdCodeFilterData.compare(
        a,
        b,
        keys: filter.sortKeys,
        reversed: filter.sortReversed,
        effectValues: values,
      ),
    );
  }

  bool hasEffect(CommandCode cc, SkillEffect effect) =>
      cc.skills.any((skill) => skill.filteredFunction<BaseFunction>(includeTrigger: true).any(effect.match));

  test('all values are equal without filtered effects, then the next sort key applies', () {
    final filter = CmdCodeFilterData(sortKeys: [CmdCodeCompare.value, CmdCodeCompare.rarity, CmdCodeCompare.no]);
    final codes = db.gameData.commandCodes.values;
    expect(codes.map(filter.effectValue).toSet(), {0.0});
    final result = sorted(filter, codes);
    for (int i = 1; i < result.length; i++) {
      expect(result[i - 1].rarity, greaterThanOrEqualTo(result[i].rarity));
    }
  });

  for (final effect in [SkillEffect.upCriticaldamage, SkillEffect.upNpdamage, SkillEffect.gainNp]) {
    test('sorts ${effect.effectType} from highest to lowest', () {
      final filter = CmdCodeFilterData(sortKeys: [CmdCodeCompare.value]);
      filter.effectType.options = {effect};
      final codes = db.gameData.commandCodes.values.where((cc) => hasEffect(cc, effect)).toList();
      final values = sorted(filter, codes).map(filter.effectValue).toList();
      print('${effect.effectType}: $values');
      expect(values.toSet().length, greaterThan(1));
      for (int i = 1; i < values.length; i++) {
        expect(values[i - 1], greaterThanOrEqualTo(values[i]));
      }
      // percents, not raw values or ids of triggered skills
      expect(values.first, lessThanOrEqualTo(100));
      expect(values.last, greaterThan(0));
    });
  }

  test('saved settings', () {
    // saved before this option existed
    final old = CmdCodeFilterData.fromJson({
      'sortKeys': ['rarity', 'no'],
      'sortReversed': [true, false],
    });
    expect(old.sortKeys, [CmdCodeCompare.rarity, CmdCodeCompare.no, CmdCodeCompare.value]);
    expect(old.sortReversed, [true, false, true]);

    final filter = CmdCodeFilterData(sortKeys: [CmdCodeCompare.value]);
    expect(CmdCodeFilterData.fromJson(filter.toJson()).sortKeys.first, CmdCodeCompare.value);
  });
}
