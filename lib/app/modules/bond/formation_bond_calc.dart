import 'dart:math';

import 'package:chaldea/app/battle/models/user.dart';
import 'package:chaldea/models/models.dart';
import 'package:chaldea/utils/utils.dart';

import 'bond_rules.dart';
import 'solver/bond_effect.dart';

const int _kMaxSvtNum = 6;

class SvtBondBonusResult {
  int baseValue = 0;

  int equipAddRate = 0;
  int equipAddValue = 0;

  int eventAddRate = 0;
  int eventAddValue = 0;

  int customAddRate = 0;
  int customAddValue = 0;

  int frontlineAddRate = 0;

  int teapotTimes = 1;

  int get totalAddRate => min(eventAddRate + equipAddRate + customAddRate, ConstData.constants.maxFriendShipUpRatio);

  int get totalAddValue => equipAddValue + eventAddValue + customAddValue;

  // final result
  // （（礼装羁绊+活动羁绊）*首位羁绊+50羁绊礼装）*茶壶
  int get totalBond {
    int value = (baseValue * (1 + frontlineAddRate / 1000)).floor();
    value = (value * (1 + totalAddRate / 1000)).floor();
    value += totalAddValue;
    value *= teapotTimes;
    return value;
  }
}

extension FormationBondOptionCalc on FormationBondOption {
  /// Recomputes the derived fields of [option] for [quest]: clamps the teapot
  /// multiplier, pads `svtBonus` to [_kMaxSvtNum], drops an out-of-range
  /// `fixedDate`, and rebuilds the campaign toggle map from the game data.
  ///
  /// Used by the team tab and its solver so a quest's campaign toggles are
  /// resolved in exactly one place.
  void validate(QuestPhase? quest) {
    releaseReference = BondReleaseRules.resolve(releaseReference, quest);
    teapotTimes = teapotTimes.clamp(1, 3);
    if (svtBonus.length < _kMaxSvtNum) {
      svtBonus = List.generate(_kMaxSvtNum, (index) => svtBonus.getOrNull(index) ?? FormationBondSvtBonus());
    }
    if (quest == null) return;
    final startedAt = quest.openedAt, endedAt = quest.closedAt;

    if (fixedDate != null) {
      if (fixedDate! < startedAt || fixedDate! > endedAt) {
        fixedDate = null;
      }
    }

    final prevData = campaigns;
    campaigns = {};
    for (final event in db.gameData.events.values) {
      if (event.startedAt >= endedAt || event.endedAt <= startedAt) continue;
      if (!event.isCampaignQuest(quest.id)) continue;
      for (final campaign in event.campaigns) {
        if (campaign.target != CombineAdjustTarget.questFriendship) continue;
        if (campaign.warIds.isNotEmpty && !campaign.warIds.contains(quest.warId)) continue;
        if (campaign.warGroupIds.isNotEmpty) {
          final warGroups = quest.war?.groups ?? [];
          if (warGroups.isEmpty) continue;
          if (!campaign.warGroupIds.any((warGroupId) {
            final warGroup = quest.war?.groups.firstWhereOrNull((e) => e.id == warGroupId);
            if (warGroup == null) return false;
            return quest.afterClear == warGroup.questAfterClear && quest.type == warGroup.questType;
          })) {
            continue;
          }
        }

        if (campaign.target == CombineAdjustTarget.questFriendship && event.isCampaignQuest(quest.id)) {
          (campaigns[event.id] ??= {})[campaign.idx] ??=
              prevData[event.id]?[campaign.idx] ?? (quest.closedAt < kNeverClosedTimestamp);
        }
      }
    }
    campaigns = sortDict(
      campaigns,
      compare: (a, b) => (db.gameData.events[b.key]?.startedAt ?? 0) - (db.gameData.events[a.key]?.startedAt ?? 0),
    );
  }

  /// Show the sources the toggle can enable, including permanent story skills.
  List<int> availableBondSkillIds(QuestPhase? quest, int? eventId) {
    final eventSkillIds = <int>{};
    if (quest != null) {
      for (final svt in db.gameData.servantsNoDup.values) {
        if (!svt.extraPassive.any(
          (skill) => skill.id != 970663 && skill.functions.any((func) => func.funcType == FuncType.servantFriendshipUp),
        )) {
          continue;
        }
        final limit = BondReleaseRules.effectiveLimit(quest, svt, 4);
        final traits = BondReleaseRules.traits(svt, limit, eventId ?? 0, releaseReference);
        for (final skill in svt.resolveBondEventSkills(
          quest,
          logicEventId: eventId ?? 0,
          traits: traits,
          limit: limit,
          timestamp: fixedDate,
        )) {
          final effects = CeBondEffect.extractSkills([skill], quest, support: false, logicEventId: eventId ?? 0);
          if (effects.any(
            (effect) =>
                effect.wearerMatches(traits) && (effect.scope == BondEffectScope.team || effect.targetMatches(traits)),
          )) {
            eventSkillIds.add(skill.id);
          }
        }
      }
    }
    return eventSkillIds.toList()..sort();
  }

  int effectiveCost(QuestPhase? quest, BattleTeamSetup formation) {
    if (quest?.extraDetail?.overwriteSvtLimitCounts?.isNotEmpty != true) return formation.totalCost;
    var cost = 0;
    for (final deck in formation.svts) {
      final svt = deck.svt;
      if (svt == null || deck.supportType.isSupport) continue;
      final limit = BondReleaseRules.effectiveLimit(quest, deck.dispSvt!, deck.limitCount);
      cost += svt.getAscended(limit, (a) => a.overwriteCost) ?? svt.cost;
      cost += deck.equip1.ce?.cost ?? 0;
    }
    return cost;
  }

  ///  ======= svals =====
  ///              Target: 1 ?
  ///       Individuality: 0, 2871, 2917...
  ///             EventId: 80283, 80285...
  ///           RateCount: 0, 10, 20, 50, 100, 200, 250, 300, 500, 1000
  ///     ApplySupportSvt: 0
  ///  OnlyMaxFuncGroupId: 1 ?
  ///            AddCount: 50
  /// ===== followerVals =====
  ///       Individuality: 0
  ///           RateCount: 30, 150
  ///
  /// Pure bond calculation for one fixed team. Extracted from the tab state so
  /// the bond solver can be tested against the manual page's exact semantics.
  List<SvtBondBonusResult> calcResults(QuestPhase? quest, BattleTeamSetup formation) {
    final results = List.generate(svtBonus.length, (_) => SvtBondBonusResult()..baseValue = quest?.bond ?? 0);

    final eventId = quest?.logicEventId ?? 0;
    final reference = BondReleaseRules.resolve(releaseReference, quest);
    final limits = [
      for (final deck in formation.svts.take(_kMaxSvtNum))
        deck.dispSvt == null ? deck.limitCount : BondReleaseRules.effectiveLimit(quest, deck.dispSvt!, deck.limitCount),
    ];
    final traits = [
      for (final (index, deck) in formation.svts.take(_kMaxSvtNum).indexed)
        deck.svt == null ? <int>[] : BondReleaseRules.traits(deck.svt!, limits[index], eventId, reference),
    ];

    for (final (deckPos, deckSvt) in formation.svts.take(_kMaxSvtNum).indexed) {
      final svt = deckSvt.svt;
      if (svt == null && !deckSvt.supportType.isSupport) continue;
      final selfResult = results[deckPos];

      final svtIndivs = traits[deckPos];

      final support = deckSvt.supportType.isSupport;
      void applySkills(Iterable<NiceSkill> skills, {int? ceId}) {
        final effects = CeBondEffect.extractSkills(skills, quest, support: support, logicEventId: eventId, ceId: ceId);
        for (final effect in effects) {
          if (!effect.wearerMatches(svtIndivs)) continue;
          for (final (index, target) in results.indexed) {
            if (effect.scope == BondEffectScope.self && index != deckPos) continue;
            if (!effect.targetMatches(traits.getOrNull(index) ?? const [])) continue;
            if (ceId != null) {
              target.equipAddRate += effect.rate;
              target.equipAddValue += effect.value;
            } else {
              target.eventAddRate += effect.rate;
              target.eventAddValue += effect.value;
            }
          }
        }
      }

      if (enableEvent && quest != null && svt != null) {
        applySkills(
          svt.resolveBondEventSkills(
            quest,
            logicEventId: eventId,
            traits: svtIndivs,
            limit: limits[deckPos],
            timestamp: fixedDate,
            support: support,
          ),
        );
      }
      if (svt != null && !deckSvt.supportType.isSupport) {
        for (final bonus in campaignBonusesFor(svt.id)) {
          selfResult.eventAddRate += bonus.rate;
        }
      }
      // check ce bonus (normal + event)
      final equips = [
        deckSvt.equip1,
        // equip2 is bond
        if (quest?.isUseGrandBoard == true && deckSvt.grandSvt) deckSvt.equip3,
      ];
      for (final equip in equips) {
        final ce = equip.ce;
        if (ce == null) continue;
        applySkills(ce.getActivatedSkills(equip.limitBreak).values.expand((e) => e), ceId: ce.id);
      }
      // check position
      if (frontlineBonus) {
        final bool isFront = deckPos < 3;
        switch (deckSvt.supportType) {
          case SupportSvtType.none:
            if (isFront) {
              selfResult.frontlineAddRate += 200;
            }
            break;
          case SupportSvtType.friend:
          case SupportSvtType.npc:
            if (isFront) {
              for (final result in results) {
                result.frontlineAddRate += 40;
              }
            }
            break;
        }
      }

      // extra: custom bond
      final extraBonus = svtBonus[deckPos];
      selfResult.customAddRate += extraBonus.addRate;
      selfResult.customAddValue += extraBonus.addValue;
      // check bond 15
      if (extraBonus.isBond15 && !deckSvt.supportType.isSupport) {
        for (final result in results) {
          result.customAddRate += kBond15BonusRate;
        }
      }

      // check teapot
      for (final result in results) {
        result.teapotTimes = teapotTimes;
      }
    }

    for (final index in range(results.length)) {
      final deckSvt = formation.svts.getOrNull(index);
      if (deckSvt == null || deckSvt.svt == null || deckSvt.supportType.isSupport || svtBonus[index].isBondReachLimit) {
        results[index] = SvtBondBonusResult();
      }
    }
    return results;
  }
}

/// Bond from clearing [quest] with [formation]: the sum over its servants (not the support), with the user's
/// Team Bond settings (teapot, event bonuses...) and no per-servant custom bonuses, and the bond per AP (null
/// when the quest doesn't cost AP).
(int total, double? perAp) questClearBond(QuestPhase quest, BattleTeamSetup formation) {
  final option = db.curUser.formationBondOption.copy()
    ..svtBonus = List.generate(_kMaxSvtNum, (_) => FormationBondSvtBonus())
    ..validate(quest);
  final results = option.calcResults(quest, formation);
  int total = 0;
  for (final (index, svt) in formation.svts.take(_kMaxSvtNum).indexed) {
    if (svt.svt == null || svt.supportType.isSupport) continue;
    total += results[index].totalBond;
  }
  final ap = questApCost(quest) ?? 0;
  final perAp = ap > 0 ? total / ap : null;
  return (total, perAp);
}

/// Bond level the "Runs To Bond 10" / "Apples" rows on the Team Bond page aim for.
const int kRunsTargetBondLv = 10;

/// Bond points still needed to reach [targetLv].
///
/// [bondGrowth] is the servant's cumulative bond table (`bondGrowth[lv - 1]` = total points for bond lv).
/// The current points are [bondPoints] when known, otherwise the lowest total for [bondLv].
/// Returns 0 once the target is reached, and also when the table doesn't reach [targetLv].
int bondPointsToLv(List<int> bondGrowth, {required int bondLv, int? bondPoints, int targetLv = kRunsTargetBondLv}) {
  final target = bondGrowth.getOrNull(targetLv - 1);
  if (target == null) return 0;
  final lowest = bondLv <= 0 ? 0 : bondGrowth.getOrNull(bondLv - 1) ?? 0;
  final current = max(bondPoints ?? 0, lowest);
  return max(0, target - current);
}

/// Quest runs needed to earn [remaining] bond at [bondPerRun] each (rounded up).
/// null when the quest gives no bond but some is still needed.
int? runsToBond(int remaining, int bondPerRun) {
  if (remaining <= 0) return 0;
  if (bondPerRun <= 0) return null;
  return (remaining + bondPerRun - 1) ~/ bondPerRun;
}

/// Apples for [runs] runs at [apCost] AP each: total AP / [maxAp]. null when [maxAp] isn't positive.
double? applesForRuns(int runs, int apCost, int maxAp) {
  if (maxAp <= 0) return null;
  return runs * apCost / maxAp;
}

/// AP cost of one run of [quest], or null when it doesn't cost AP.
int? questApCost(QuestPhase quest) {
  if (!quest.consumeType.useAp) return null;
  return db.gameData.questPhaseDetails[quest.id * 100 + quest.phase]?.actConsume ?? quest.consume;
}
