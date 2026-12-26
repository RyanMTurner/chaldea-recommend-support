import 'package:material_ui/material_ui.dart';

import 'package:chaldea/generated/l10n.dart';
import 'package:chaldea/models/models.dart';
import 'package:chaldea/utils/utils.dart';

import '../common/filter_group.dart';

class EffectFilterUtil {
  static bool checkFuncTraits(BaseFunction func, FilterGroupData<int> data, {bool checkReduceHpVals = true}) {
    final traits = data.options;
    if (traits.isEmpty) return true;
    if (func.functvals.any((e) => traits.contains(e.abs())) || func.traitVals.any((e) => traits.contains(e.abs()))) {
      return true;
    }
    for (final buff in func.buffs) {
      if (buff.ckSelfIndv.any((e) => traits.contains(e.abs())) || buff.ckOpIndv.any((e) => traits.contains(e.abs()))) {
        return true;
      }
      if (checkReduceHpVals && buff.vals.any((e) => reduceHpTraits.contains(e.abs()) && traits.contains(e.abs()))) {
        return true;
      }
    }
    return false;
  }

  /// Main value of [func] in displayed units, e.g. 30 for 30%. 0 if it has no meaningful value.
  static double getFuncValue(BaseFunction func, DataVals vals) {
    final buff = func.buffs.firstOrNull;
    if (buff != null) {
      // Value is the triggered skill's id
      if (kBuffValueTriggerTypes.containsKey(buff.type)) return 0;
      // for buffs scaling with HP, take the highest they can reach
      final hpBonus = [vals.RatioHPHigh ?? 0, vals.RatioHPLow ?? 0].reduce((a, b) => a > b ? a : b);
      return ((vals.Value ?? 0) + hpBonus) / (buff.percentBase ?? 1);
    }
    int? value = vals.Value;
    switch (func.funcType) {
      case FuncType.gainHpFromTargets:
        value = vals.DependFuncVals?.Value;
      case FuncType.gainNpFromTargets:
        value = vals.DependFuncVals?.Value2 ?? vals.DependFuncVals?.Value;
      case FuncType.subState:
        // number of removed effects, not limited if neither is set
        if ((value ?? 0) <= 0) value = vals.Value2;
        if ((value ?? 0) <= 0) return double.infinity;
      default:
        break;
    }
    return (value ?? 0) / (kFuncValPercentType[func.funcType] ?? 1);
  }

  static final reduceHpTraits = [Trait.buffPoison.value, Trait.buffCurse.value, Trait.buffBurn.value];
  static FilterGroup buildTraitFilter(
    BuildContext context,
    FilterGroupData<int> data,
    VoidCallback onChanged, {
    List<Trait>? addTraits,
  }) {
    List<Trait> options = [
      Trait.cardQuick,
      Trait.cardArts,
      Trait.cardBuster,
      Trait.cardExtra,
      // Trait.faceCard,
      // Trait.cardNP,
      // Trait.criticalHit,
      Trait.buffPositiveEffect,
      Trait.buffNegativeEffect,
      Trait.buffPoison,
      Trait.buffCurse,
      Trait.buffBurn,
      ...?addTraits,
    ];
    options.sort2((e) => e.value ~/ 1000 == 4 ? e.value - 5000 : e.value);
    return FilterGroup<int>(
      title: Text.rich(
        TextSpan(
          text: S.current.related_traits,
          children: const [
            TextSpan(
              text: '1*',
              style: TextStyle(fontFeatures: [FontFeature.enable('sups')]),
            ),
          ],
        ),
      ),
      options: options.map((e) => e.value).toList(),
      values: data,
      showMatchAll: false,
      showInvert: false,
      optionBuilder: (v) {
        String text =
            {
              Trait.cardQuick.value: 'Quick',
              Trait.cardArts.value: 'Arts',
              Trait.cardBuster.value: 'Buster',
              Trait.cardExtra.value: 'Extra',
            }[v] ??
            Transl.traitName(v);
        if (text.startsWith('buff') && text.length > 4) {
          text = text.substring(4).trim();
        }
        return Text(text);
      },
      onFilterChanged: (value, _) {
        onChanged();
      },
    );
  }
}
