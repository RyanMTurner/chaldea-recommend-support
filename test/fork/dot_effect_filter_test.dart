// Fork feature test:
//  Effect filter: Poison, Curse, Burn and Other HP Loss are separate options instead of one "Reduce HP" option
//
// Run: flutter test test/fork --dart-define=APP_PATH=/path/to/app/data
import 'package:flutter_test/flutter_test.dart';

import 'package:chaldea/models/gamedata/effect.dart';
import 'package:chaldea/models/models.dart';

import '../test_init.dart';

void main() async {
  await initiateForTest();

  final effects = {
    SkillEffect.poison: Trait.buffPoison,
    SkillEffect.curse: Trait.buffCurse,
    SkillEffect.burn: Trait.buffBurn,
  };

  test('three separate options lead the debuff group on every page', () {
    expect(SkillEffect.kDebuffRelated.take(3), effects.keys);
    for (final ignores in [
      SkillEffect.svtIgnores,
      SkillEffect.ceIgnores,
      SkillEffect.ccIgnores,
      SkillEffect.mcIgnores,
    ]) {
      expect(ignores.toSet().intersection(effects.keys.toSet()), isEmpty);
    }
  });

  test('labels are distinct and have no "buff" prefix', () {
    final names = effects.keys.map((e) => e.lName).toSet();
    expect(names, hasLength(3));
    for (final name in names) {
      expect(name, isNotEmpty);
      expect(name, isNot(startsWith('buff')));
    }
  });

  test('each option matches only HP-reducing buffs with its own trait', () {
    for (final MapEntry(key: effect, value: trait) in effects.entries) {
      final matched = db.gameData.baseFunctions.values.where(effect.match).toSet();
      expect(matched, isNotEmpty, reason: effect.effectType);
      for (final func in db.gameData.baseFunctions.values) {
        final expected = func.buffs.any((b) => b.type == BuffType.reduceHp && b.vals.contains(trait.value));
        expect(matched.contains(func), expected, reason: '${effect.effectType}: func ${func.funcId}');
      }
    }
  });

  test('Other HP Loss follows Burn, only on servant and CE pages', () {
    final debuffs = SkillEffect.kDebuffRelated;
    expect(debuffs.indexOf(SkillEffect.otherHpLoss), debuffs.indexOf(SkillEffect.burn) + 1);
    expect(SkillEffect.svtIgnores, isNot(contains(SkillEffect.otherHpLoss)));
    expect(SkillEffect.ceIgnores, isNot(contains(SkillEffect.otherHpLoss)));
    expect(SkillEffect.ccIgnores, contains(SkillEffect.otherHpLoss));
    expect(SkillEffect.mcIgnores, contains(SkillEffect.otherHpLoss));
    expect(SkillEffect.otherHpLoss.lName, 'Other HP Loss');
  });

  test('Other HP Loss matches exactly the HP-reducing functions the other three miss', () {
    final funcs = db.gameData.baseFunctions.values;
    expect(funcs.where(SkillEffect.otherHpLoss.match), isNotEmpty);
    for (final func in funcs) {
      final expected =
          func.buffs.any((b) => b.type == BuffType.reduceHp) && !effects.keys.any((effect) => effect.match(func));
      expect(SkillEffect.otherHpLoss.match(func), expected, reason: 'func ${func.funcId}');
    }
  });
}
