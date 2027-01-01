import 'dart:math';

import 'package:flutter/foundation.dart';

import 'package:flutter_easyloading/flutter_easyloading.dart';

import 'package:chaldea/app/api/atlas.dart';
import 'package:chaldea/app/battle/interactions/_delegate.dart';
import 'package:chaldea/app/battle/models/battle.dart';
import 'package:chaldea/app/battle/utils/battle_logger.dart';
import 'package:chaldea/models/models.dart';
import 'package:chaldea/packages/logger.dart';
import 'package:chaldea/utils/utils.dart';

import 'td_workers.dart';

// (ATK * 0.23 * 宝具伤害倍率 * 指令卡伤害倍率
//  * (1 ± 指令卡性能BUFF ∓ 指令卡耐性)
//  * 职阶补正 * 职阶克制 * 隐藏属性克制
//  * (1 ± 攻击力BUFF ∓ 防御力BUFF - 特防状态BUFF)
//  * (1 + 特攻状态BUFF ± 宝具威力BUFF)
//  * 宝具特攻倍率
//  * (1 ∓ 特殊耐性BUFF)
//  * (1 ± 特殊威力BUFF)
//  * 随机数)
// ± 伤害附加与减免 ∓ 被伤害减免与提升

/// What a "Propose ..." button raises. Only one at a time: each proposal replaces the results of the other.
enum TdProposal {
  /// Every NP level below 5 raised by 1.
  npUp('Propose NP Up', 'NP Up Difference'),

  /// Fous below 3000 raised to the next thousand, HP and ATK each on its own.
  fouUp('Propose Fou Up', 'Fou Up Difference');

  const TdProposal(this.buttonText, this.sortText);
  final String buttonText;
  final String sortText;

  static const int kMaxFou = 3000;

  /// 0~999 -> 1000, 1000~1999 -> 2000, 2000~2999 -> 3000, 3000 stays.
  static int nextFou(int fou) => fou >= kMaxFou ? fou : (fou ~/ 1000 + 1) * 1000;

  /// Whether there is anything left to raise.
  bool canRaise(PlayerSvtData data) => switch (this) {
    npUp => data.tdLv < 5,
    fouUp => data.atkFou < kMaxFou || data.hpFou < kMaxFou,
  };

  void raise(PlayerSvtData data) {
    if (!canRaise(data)) return;
    switch (this) {
      case npUp:
        data.tdLv += 1;
      case fouUp:
        data
          ..atkFou = nextFou(data.atkFou)
          ..hpFou = nextFou(data.hpFou);
    }
  }
}

class TdDmgResult {
  final PlayerSvtData originalSvtData;
  final Servant svt;
  late BattleServantData actor;
  List<BattleRecord> attacks = [];
  BattleData battleData;
  int totalDamage = 0;
  int attackNp = 0;
  int totalNp = 0;

  /// Crit Damage mode: the card type (Buster/Arts/Quick) of the single critical card used instead of the NP.
  int? critCardType;

  /// Damage with the [TdProposal] applied (only if it changes this servant, after [TdDmgSolver.calculateProposal]).
  int? proposedDamage;

  /// Damage gained by the proposal, if any.
  int get proposedGain => proposedDamage == null ? 0 : max(0, proposedDamage! - totalDamage);

  // Best Supports ranking, lazily calculated on demand
  int? supportBaseDamage;
  List<TdSupportGain>? supportGains;
  List<String> supportErrors = [];

  // Best CE ranking, lazily calculated on demand
  int? ceBaseDamage;
  // CE from options at the time Best CE was calculated (the baseline)
  int? ceBaseCeId;
  int ceBaseLv = 0;
  bool ceBaseMLB = false;
  List<TdCeGain>? ceGains;
  List<String> ceErrors = [];

  // Best MC ranking, lazily calculated on demand
  int? mcBaseDamage;
  int? mcBaseMcId; // MC from options at calculation time (the baseline)
  int mcBaseLv = 0;
  List<TdMcGain>? mcGains;
  List<String> mcErrors = [];

  // "If Grailed" damage at higher servant levels, lazily calculated on demand
  int? grailBaseDamage;
  List<TdGrailGain>? grailGains;
  List<String> grailErrors = [];

  TdDmgResult(this.originalSvtData, this.battleData) : svt = originalSvtData.svt!;

  bool get hasInstantDeath {
    return attacks.whereType<BattleInstantDeathRecord>().isNotEmpty;
  }

  bool get hasInstantDeathSuccess {
    return attacks.whereType<BattleInstantDeathRecord>().any((e) => e.hasSuccess);
  }
}

/// Damage of an attacker when [support]'s active skills are added on top of the current options.
class TdSupportGain {
  final Servant support;
  final int damage;
  final int gain;
  final int attackNp;

  TdSupportGain({required this.support, required this.damage, required this.gain, required this.attackNp});
}

/// Damage of an attacker when using mystic code [mc] (null = no MC) at the user's level.
class TdMcGain {
  final MysticCode? mc;
  final int lv;
  final bool isCurrent; // the MC selected in options at calculation time
  final int damage;
  final int gain;
  final int attackNp;

  TdMcGain({
    required this.mc,
    required this.lv,
    required this.isCurrent,
    required this.damage,
    required this.gain,
    required this.attackNp,
  });
}

/// Damage of an attacker when grailed to level [lv], everything else unchanged.
class TdGrailGain {
  final int lv;
  final int damage;
  final int gain;
  final int attackNp;

  TdGrailGain({required this.lv, required this.damage, required this.gain, required this.attackNp});
}

/// Damage of an attacker when equipped with [ce] (null = no CE) at the user's owned level/limit break.
class TdCeGain {
  final CraftEssence? ce;
  final int lv;
  final bool limitBreak;
  final bool isCurrent; // the CE currently selected in options
  final int damage;
  final int gain;
  final int attackNp;

  TdCeGain({
    required this.ce,
    required this.lv,
    required this.limitBreak,
    required this.isCurrent,
    required this.damage,
    required this.gain,
    required this.attackNp,
  });
}

class TdDmgSolver {
  TdDmgSolver({this.critMode = false});

  /// Crit Damage page: every servant gets a Buster, Arts and Quick result, each attacking with a single
  /// critical card of that type instead of the NP.
  final bool critMode;

  /// Proposals available on this page: the NP level doesn't change card damage.
  List<TdProposal> get proposals => critMode ? const [TdProposal.fouUp] : TdProposal.values;

  static final kCritCardTypes = [CardType.buster.value, CardType.arts.value, CardType.quick.value];

  TdDamageOptions get options => db.settings.battleSim.tdDmgOptions;
  List<TdDmgResult> results = [];
  List errors = [];

  final running = ValueNotifier<bool>(false);

  /// Applied to every servant (only during the second calculation of [calculateProposal]).
  TdProposal? raising;

  /// The current results come from [calculateProposal]: they have this proposal's [TdDmgResult.proposedDamage].
  TdProposal? proposed;

  Future<void> calculate() async {
    if (running.value) return;
    try {
      running.value = true;
      proposed = null;
      // let button update
      // await Future.delayed(const Duration(milliseconds: 200));
      await EasyThrottle.throttleAsync('td_dmg_calculate', _calculate);
      await EasyLoading.dismiss();
    } catch (e, s) {
      tryEasyLoading(() => EasyLoading.showError(e.toString()));
      logger.e('calc NP dmg ranking failed', e, s);
    } finally {
      running.value = false;
    }
  }

  /// "Propose NP Up"/"Propose Fou Up": calculates the damage list, then again with [proposal] applied. The
  /// results are the normal ones, each with its [TdDmgResult.proposedDamage].
  Future<void> calculateProposal(TdProposal proposal) async {
    if (running.value) return;
    try {
      running.value = true;
      await EasyThrottle.throttleAsync('td_dmg_calculate_${proposal.name}', () async {
        proposed = null;
        await _calculate();
        final base = List.of(results);
        final baseErrors = List.of(errors);
        raising = proposal;
        try {
          await _calculate();
        } finally {
          raising = null;
        }
        final raised = {for (final result in results) proposalKey(result): result.totalDamage};
        results
          ..clear()
          ..addAll(base);
        errors
          ..clear()
          ..addAll(baseErrors);
        for (final result in results) {
          if (proposal.canRaise(result.originalSvtData)) result.proposedDamage = raised[proposalKey(result)];
        }
        proposed = proposal;
      });
      await EasyLoading.dismiss();
    } catch (e, s) {
      tryEasyLoading(() => EasyLoading.showError(e.toString()));
      logger.e('calc ${proposal.name} ranking failed', e, s);
    } finally {
      running.value = false;
    }
  }

  /// Matches a result with its raised counterpart (same servant, ascension, NP, skills and crit card; only the
  /// NP level or fous differ).
  static String proposalKey(TdDmgResult result) {
    final data = result.originalSvtData;
    final skills = data.skills.map((e) => e?.id).join(',');
    return '${result.svt.id}:${data.limitCount}:${data.td?.id}:$skills:${result.critCardType}';
  }

  /// Worker isolates to use (the "CPU Cores" option); 0 = calculate on the UI thread.
  int get workerCount => kIsWeb ? 0 : max(0, options.cores);

  /// Runs [parallel] on workers; on failure (workers can't start) falls back to the UI thread.
  Future<bool> _tryParallel(String what, Future<void> Function() parallel) async {
    if (workerCount <= 0) return false;
    try {
      await parallel();
      return true;
    } catch (e, s) {
      logger.e('$what: worker threads failed, using the main thread', e, s);
      tryEasyLoading(() => EasyLoading.showToast('Worker threads unavailable, using the main thread'));
      return false;
    }
  }

  static void reportProgress(int done, int total, void Function(int done, int total)? onProgress) {
    if (onProgress != null) {
      onProgress(done, total);
    } else if (isEasyLoadingAttached) {
      EasyLoading.showProgress(
        total <= 0 ? 0 : done / total,
        status: '$done / $total',
        maskType: EasyLoadingMaskType.clear,
      );
    }
  }

  Future<void> _calculate() async {
    results.clear();
    errors.clear();
    final servants = getServantList();
    if (await _tryParallel('NP damage', () => calculateRankingParallel(this, servants))) return;
    results.clear();
    errors.clear();
    await calculateServants(servants);
  }

  /// Damage results of [servants], appended to [results] and [errors].
  Future<void> calculateServants(List<Servant> servants, {void Function(int done, int total)? onProgress}) async {
    final quest = getQuest();
    final mcData = getMysticCodeData();
    final delegate = getDelegate();
    // final t = StopwatchX('calc');
    for (final (idx, svt) in servants.indexed) {
      if (!svt.isUserSvt) continue;
      try {
        final List<int> limitsToAdd = [];
        if (!options.simpleMode || idx % 17 == 0) {
          reportProgress(idx, servants.length, onProgress);
          await Future.delayed(const Duration(milliseconds: 5));
        }

        if (options.simpleMode) {
          limitsToAdd.add(4);
          if (svt.id == 304800 || svt.id == 205000) {
            limitsToAdd.add(1);
          }
        } else {
          final limits = [...svt.limits.keys.toList().sortReturn((a, b) => b.compareTo(a)), ...svt.costume.keys];
          final List<Set<int>> recordedTraits = [];
          for (final limit in limits) {
            final Set<int> traitIdSet = svt.getIndividuality(null, limit).toSet();
            if (recordedTraits.every((recorded) => !setEquals(recorded, traitIdSet))) {
              limitsToAdd.add(limit);
            } else {
              recordedTraits.add(traitIdSet);
            }
          }
        }

        final variants = <PlayerSvtData?>[];

        for (final limitToAdd in limitsToAdd) {
          final baseSvt = getSvtData(svt, limitToAdd);
          variants.add(getSvtData(svt, limitToAdd));
          if (svt.id == 304800 && [0, 1, 2, 304830, 304840].contains(limitToAdd)) {
            // Melusine
            variants.add(getSvtData(svt, limitToAdd)?..skills[2] = null);
          } else if (svt.id == 205000) {
            // Ptolemaios
            if ([0, 1, 2].contains(limitToAdd)) {
              variants.add(getSvtData(svt, limitToAdd)?..skills[2] = null);
            } else if ([3, 4].contains(limitToAdd)) {
              variants.add(getSvtData(svt, limitToAdd)?..skills[2] = null);
            }
          } else {
            //
          }

          // tdTypeChanges
          final baseTd = baseSvt?.td;
          if (!critMode && baseSvt != null && baseTd != null) {
            final tdTypeChangeIds = baseTd.script?.tdTypeChangeIDs ?? const [];
            // tdChangeByBattlePoint_{}_{}
            for (final tdId in tdTypeChangeIds) {
              if (tdId == baseTd.id) continue;
              final tdChange = baseSvt.svt?.noblePhantasms.firstWhereOrNull((e) => e.id == tdId);
              if (tdChange != null) {
                final tdChangeSvt = baseSvt.copy()..td = tdChange;
                if (tdChange.id == 800108) {
                  // Mash
                  variants.add(tdChangeSvt..skills[1] = await AtlasApi.skill(2477450));
                } else {
                  variants.add(tdChangeSvt);
                }
              }
            }
          }
        }

        // NP mode: keyed by damage. Crit mode: keyed by (card type, damage), so each card type keeps its own entry.
        final Map<Object, TdDmgResult> resultRecord = {};
        for (final svtData in variants) {
          if (svtData == null) continue;
          for (final critCard in critMode ? kCritCardTypes : const <int?>[null]) {
            final result = await calcOneSvt(svtData, quest, mcData, delegate, critCard: critCard);
            if (result == null) continue;
            final Object key = critMode ? (critCard, result.totalDamage) : result.totalDamage;

            if (resultRecord.containsKey(key)) {
              final recorded = resultRecord[key]!;
              final currentLimitCount = result.actor.limitCount;
              final recordedLimitCount = recorded.actor.limitCount;
              if ((currentLimitCount < recordedLimitCount && recordedLimitCount != 4) || currentLimitCount == 4) {
                resultRecord[key] = result;
                if (!critMode && recorded.actor.getNPCard()?.cardType != result.actor.getNPCard()?.cardType) {
                  results.add(recorded);
                }
              }
            } else {
              resultRecord[key] = result;
            }
          }
        }
        results.addAll(resultRecord.values);
        // if (svt.collectionNo % 100 == 0) await Future.delayed(const Duration(milliseconds: 1));
        // t.log('${svt.collectionNo}');
      } catch (e, s) {
        errors.add('SVT: ${svt.collectionNo} - ${svt.lName.l}\nError: $e');
        logger.e('calc svt ${svt.collectionNo} error', e, s);
      }
    }
  }

  List<Servant> getServantList() {
    final List<Servant> servants;
    final releasedSvts = db.gameData.mappingData.entityRelease.ofRegion(options.region) ?? [];
    if (options.region != Region.jp && releasedSvts.isNotEmpty) {
      servants = [for (final id in releasedSvts) ?db.gameData.servantsById[id]];
    } else {
      servants = db.gameData.servantsById.values.toList();
    }
    servants.sort2((e) => e.collectionNo);
    return servants;
  }

  MysticCodeData getMysticCodeData() {
    return MysticCodeData()
      ..mysticCode = db.gameData.mysticCodes[options.mcId]
      ..level = options.mcLv;
  }

  /// For the attacker of [target], try every playable servant as an additional support
  /// (on top of the supports already set in options) and rank them by damage increase.
  /// Results are stored in [target.supportGains].
  Future<void> calcBestSupports(
    TdDmgResult target, {
    List<Servant>? candidates,
    void Function(int done, int total)? onProgress,
  }) async {
    if (running.value) return;
    try {
      running.value = true;
      final parallel = candidates == null && onProgress == null
          ? await _tryParallel('Best Supports', () => calcBestSupportsParallel(this, target))
          : false;
      if (!parallel) await _calcBestSupports(target, candidates, onProgress);
      await tryEasyLoading(() => EasyLoading.dismiss());
    } catch (e, s) {
      tryEasyLoading(() => EasyLoading.showError(e.toString()));
      logger.e('calc best supports failed', e, s);
    } finally {
      running.value = false;
    }
  }

  Future<void> _calcBestSupports(
    TdDmgResult target,
    List<Servant>? candidates,
    void Function(int done, int total)? onProgress,
  ) async {
    final quest = getQuest();
    final mcData = getMysticCodeData();
    final delegate = getDelegate();

    // re-calc baseline with current options, so that every gain is measured against the same setup
    final baseline = await calcOneSvt(target.originalSvtData, quest, mcData, delegate, critCard: target.critCardType);
    final baseDamage = baseline?.totalDamage ?? target.totalDamage;

    final servants = (candidates ?? getServantList()).where((e) => e.isUserSvt).toList();
    final List<TdSupportGain> gains = [];
    final List<String> supportErrors = [];
    for (final (idx, svt) in servants.indexed) {
      if (idx % 10 == 0) {
        reportProgress(idx, servants.length, onProgress);
        await Future.delayed(const Duration(milliseconds: 5));
      }
      try {
        final result = await calcOneSvt(
          target.originalSvtData,
          quest,
          mcData,
          delegate,
          extraSupports: [svt.id],
          critCard: target.critCardType,
        );
        if (result == null) continue;
        gains.add(
          TdSupportGain(
            support: svt,
            damage: result.totalDamage,
            gain: result.totalDamage - baseDamage,
            attackNp: result.attackNp,
          ),
        );
      } catch (e, s) {
        supportErrors.add('SVT: ${svt.collectionNo} - ${svt.lName.l}\nError: $e');
        logger.e('calc support ${svt.collectionNo} error', e, s);
      }
    }
    gains.sortByList((e) => [-e.gain, -e.attackNp, e.support.collectionNo]);
    target
      ..supportBaseDamage = baseDamage
      ..supportGains = gains
      ..supportErrors = supportErrors;
  }

  /// Owned craft essences (no EXP cards) from [source] (default: all), by collection number.
  static List<CraftEssence> ownedCeCandidates([Iterable<CraftEssence>? source]) {
    final ces = (source ?? db.gameData.craftEssences.values).where((ce) {
      if (ce.collectionNo <= 0) return false;
      if (ce.flags.contains(SvtFlag.svtEquipExp)) return false;
      return ce.status.status == CraftStatus.owned;
    }).toList();
    ces.sort2((e) => e.collectionNo);
    return ces;
  }

  /// Try every owned craft essence (at its owned level / limit break) in place of the CE set in options.
  /// Gains are relative to the current options (selected CE, or no CE). Results are stored in [target.ceGains].
  Future<void> calcBestCEs(
    TdDmgResult target, {
    List<CraftEssence>? candidates,
    void Function(int done, int total)? onProgress,
    bool includeNoCe = true,
  }) async {
    if (running.value) return;
    try {
      running.value = true;
      final parallel = candidates == null && onProgress == null
          ? await _tryParallel('Best CE', () => calcBestCEsParallel(this, target))
          : false;
      if (!parallel) await _calcBestCEs(target, candidates, onProgress, includeNoCe);
      await tryEasyLoading(() => EasyLoading.dismiss());
    } catch (e, s) {
      tryEasyLoading(() => EasyLoading.showError(e.toString()));
      logger.e('calc best CEs failed', e, s);
    } finally {
      running.value = false;
    }
  }

  Future<void> _calcBestCEs(
    TdDmgResult target,
    List<CraftEssence>? candidates,
    void Function(int done, int total)? onProgress,
    bool includeNoCe,
  ) async {
    final quest = getQuest();
    final mcData = getMysticCodeData();
    final delegate = getDelegate();

    final currentCe = db.gameData.craftEssencesById[options.ceId];
    final baseline = await calcOneSvt(target.originalSvtData, quest, mcData, delegate, critCard: target.critCardType);
    final baseDamage = baseline?.totalDamage ?? target.totalDamage;

    final List<TdCeGain> gains = [];
    final List<String> ceErrors = [];

    // with a CE selected, also show what removing it would do
    if (currentCe != null && includeNoCe) {
      final result = await calcOneSvt(
        target.originalSvtData,
        quest,
        mcData,
        delegate,
        equip1: SvtEquipData(),
        critCard: target.critCardType,
      );
      if (result != null) {
        gains.add(
          TdCeGain(
            ce: null,
            lv: 0,
            limitBreak: false,
            isCurrent: false,
            damage: result.totalDamage,
            gain: result.totalDamage - baseDamage,
            attackNp: result.attackNp,
          ),
        );
      }
    }

    final ces = ownedCeCandidates(candidates);

    for (final (idx, ce) in ces.indexed) {
      if (idx % 10 == 0) {
        reportProgress(idx, ces.length, onProgress);
        await Future.delayed(const Duration(milliseconds: 5));
      }
      final status = ce.status;
      final lv = status.lv.clamp(1, ce.lvMax);
      final limitBreak = status.limitCount >= 4;
      try {
        final result = await calcOneSvt(
          target.originalSvtData,
          quest,
          mcData,
          delegate,
          equip1: SvtEquipData(ce: ce, lv: lv, limitBreak: limitBreak),
          critCard: target.critCardType,
        );
        if (result == null) continue;
        gains.add(
          TdCeGain(
            ce: ce,
            lv: lv,
            limitBreak: limitBreak,
            isCurrent: ce.id == currentCe?.id,
            damage: result.totalDamage,
            gain: result.totalDamage - baseDamage,
            attackNp: result.attackNp,
          ),
        );
      } catch (e, s) {
        ceErrors.add('CE: ${ce.collectionNo} - ${ce.lName.l}\nError: $e');
        logger.e('calc ce ${ce.collectionNo} error', e, s);
      }
    }
    gains.sortByList((e) => [-e.damage, -e.attackNp, e.ce?.collectionNo ?? 0]);
    target
      ..ceBaseDamage = baseDamage
      ..ceBaseCeId = currentCe?.id
      ..ceBaseLv = options.ceLv
      ..ceBaseMLB = options.ceMLB
      ..ceGains = gains
      ..ceErrors = ceErrors;
  }

  /// Player's level of a mystic code: as recorded on the Mystic Code page, otherwise 10.
  static int userMcLevel(MysticCode mc) => (db.curUser.mysticCodes[mc.id] ?? 10).clamp(1, 10);

  /// Try every mystic code (at the user's level) in place of the MC set in options.
  /// Gains are relative to the current options (selected MC, or no MC). Results are stored in [target.mcGains].
  Future<void> calcBestMCs(TdDmgResult target, {List<MysticCode>? candidates}) async {
    if (running.value) return;
    try {
      running.value = true;
      await _calcBestMCs(target, candidates);
      await tryEasyLoading(() => EasyLoading.dismiss());
    } catch (e, s) {
      tryEasyLoading(() => EasyLoading.showError(e.toString()));
      logger.e('calc best MCs failed', e, s);
    } finally {
      running.value = false;
    }
  }

  Future<void> _calcBestMCs(TdDmgResult target, List<MysticCode>? candidates) async {
    final quest = getQuest();
    final delegate = getDelegate();

    final currentMc = db.gameData.mysticCodes[options.mcId];
    final baseline = await calcOneSvt(
      target.originalSvtData,
      quest,
      getMysticCodeData(),
      delegate,
      critCard: target.critCardType,
    );
    final baseDamage = baseline?.totalDamage ?? target.totalDamage;

    final List<TdMcGain> gains = [];
    final List<String> mcErrors = [];

    // with an MC selected, also show what removing it would do
    if (currentMc != null) {
      final result = await calcOneSvt(
        target.originalSvtData,
        quest,
        MysticCodeData()..mysticCode = null,
        delegate,
        critCard: target.critCardType,
      );
      if (result != null) {
        gains.add(
          TdMcGain(
            mc: null,
            lv: 0,
            isCurrent: false,
            damage: result.totalDamage,
            gain: result.totalDamage - baseDamage,
            attackNp: result.attackNp,
          ),
        );
      }
    }

    final mcs = (candidates ?? db.gameData.mysticCodes.values).toList();
    mcs.sort2((e) => e.id);
    for (final (idx, mc) in mcs.indexed) {
      if (idx % 5 == 0) {
        if (isEasyLoadingAttached) {
          EasyLoading.showProgress(
            idx / max(1, mcs.length),
            status: '$idx / ${mcs.length}',
            maskType: EasyLoadingMaskType.clear,
          );
        }
        await Future.delayed(const Duration(milliseconds: 5));
      }
      final lv = userMcLevel(mc);
      try {
        final mcData = MysticCodeData()
          ..mysticCode = mc
          ..level = lv;
        final result = await calcOneSvt(target.originalSvtData, quest, mcData, delegate, critCard: target.critCardType);
        if (result == null) continue;
        gains.add(
          TdMcGain(
            mc: mc,
            lv: lv,
            isCurrent: mc.id == currentMc?.id,
            damage: result.totalDamage,
            gain: result.totalDamage - baseDamage,
            attackNp: result.attackNp,
          ),
        );
      } catch (e, s) {
        mcErrors.add('MC: ${mc.id} - ${mc.lName.l}\nError: $e');
        logger.e('calc mc ${mc.id} error', e, s);
      }
    }
    gains.sortByList((e) => [-e.damage, -e.attackNp, e.mc?.id ?? 0]);
    target
      ..mcBaseDamage = baseDamage
      ..mcBaseMcId = currentMc?.id
      ..mcBaseLv = options.mcLv
      ..mcGains = gains
      ..mcErrors = mcErrors;
  }

  /// Levels shown in the "If Grailed" list.
  static const kGrailLevels = [70, 80, 90, 100];

  /// The [kGrailLevels] above the attacker's current level.
  static List<int> grailLevelsFor(TdDmgResult target) {
    final curLv = target.originalSvtData.lv;
    final maxLv = target.svt.atkGrowth.length;
    return kGrailLevels.where((lv) => lv > curLv && lv <= maxLv).toList();
  }

  /// Damage of the attacker of [target] at each of [grailLevelsFor] (only the level changes).
  /// Gains are relative to a fresh baseline at the current level. Results are stored in [target.grailGains].
  Future<void> calcGrailLevels(TdDmgResult target) async {
    if (running.value) return;
    try {
      running.value = true;
      await _calcGrailLevels(target);
    } catch (e, s) {
      tryEasyLoading(() => EasyLoading.showError(e.toString()));
      logger.e('calc grail levels failed', e, s);
    } finally {
      running.value = false;
    }
  }

  Future<void> _calcGrailLevels(TdDmgResult target) async {
    final quest = getQuest();
    final mcData = getMysticCodeData();
    final delegate = getDelegate();

    final baseline = await calcOneSvt(target.originalSvtData, quest, mcData, delegate, critCard: target.critCardType);
    final baseDamage = baseline?.totalDamage ?? target.totalDamage;

    final List<TdGrailGain> gains = [];
    final List<String> grailErrors = [];
    for (final lv in grailLevelsFor(target)) {
      try {
        final svtData = target.originalSvtData.copy()..lv = lv;
        final result = await calcOneSvt(svtData, quest, mcData, delegate, critCard: target.critCardType);
        if (result == null) continue;
        gains.add(
          TdGrailGain(
            lv: lv,
            damage: result.totalDamage,
            gain: result.totalDamage - baseDamage,
            attackNp: result.attackNp,
          ),
        );
      } catch (e, s) {
        grailErrors.add('Lv.$lv\nError: $e');
        logger.e('calc grail lv $lv error', e, s);
      }
    }
    target
      ..grailBaseDamage = baseDamage
      ..grailGains = gains
      ..grailErrors = grailErrors;
  }

  final _debuffImmuneSkill = NiceSkill(
    id: -1000091,
    name: 'Debuff Immune',
    type: SkillType.passive,
    coolDown: [0],
    functions: [
      NiceFunction(
        funcId: 1,
        funcType: FuncType.addState,
        funcTargetType: FuncTargetType.self,
        buffs: [
          Buff(id: 1, name: 'Debuff Immune', detail: 'Manually added', type: BuffType.avoidState, ckOpIndv: [3005]),
        ],
        svals: [
          DataVals({"Rate": 5000, "Turn": -1, "Count": -1, "ForceAddState": 1, "UnSubState": 1}),
        ],
      ),
    ],
  );

  Future<TdDmgResult?> calcOneSvt(
    PlayerSvtData svtData,
    QuestPhase quest,
    MysticCodeData mcData,
    BattleDelegate delegate, {
    List<int> extraSupports = const [],
    SvtEquipData? equip1, // override the CE from options
    int? critCard, // crit mode: card type of the critical card to attack with (default Buster)
  }) async {
    final battleData = BattleData(delegate: delegate);
    final data = TdDmgResult(svtData, battleData);
    final critCardType = critMode ? (critCard ?? CardType.buster.value) : null;
    data.critCardType = critCardType;
    final attacker = data.originalSvtData.copy();
    if (equip1 != null) attacker.equip1 = equip1;
    battleData.options
      ..random = options.random
      ..threshold = options.probabilityThreshold;
    final svt = attacker.svt!;
    // crit mode attacks with a command card, so servants without an NP are included too
    if (attacker.td == null && critCardType == null) {
      return null;
    }

    if (options.addDebuffImmune) {
      attacker.addCustomPassive(_debuffImmuneSkill, 1);
    }

    final playerSettings = [attacker];

    await battleData.init(quest, playerSettings, mcData);
    final enemies = battleData.nonnullEnemies.toList();
    // final enemy = enemies.first;
    final actor = battleData.onFieldAllyServants[0]!;
    battleData.criticalStars = BattleData.kValidStarMax.toDouble();
    actor.np = ConstData.constants.fullTdPoint;

    if (svt.id == 2501400 && critCardType == null) {
      // Aoko
      if (options.enableActiveSkills) {
        await battleData.activateSvtSkill(0, 2);
      }
      final card = actor.getNPCard();
      if (card != null) {
        await battleData.playerTurn([CombatAction(actor, card)]);
      }
      actor.np = ConstData.constants.fullTdPoint;
    }

    if (options.enableActiveSkills) {
      await _activateActiveSkills(battleData, 0);
    }

    if (options.twiceActiveSkill && options.enableActiveSkills) {
      if (options.twiceSkillOnTurn3) {
        await battleData.skipTurn();
        await battleData.skipTurn();
      } else {
        for (int index = 0; index < actor.skillInfoList.length; index++) {
          final skill = actor.skillInfoList[index];
          skill.chargeTurn -= 2;
          if (skill.chargeTurn < 0) skill.chargeTurn = 0;
          // if (skill.chargeTurn == 0) {
          //   await battleData.activateSvtSkill(0, index);
          // }
        }
      }
    }

    for (final svtId in [...options.supports, ...extraSupports]) {
      final svt = db.gameData.servantsById[svtId];
      if (svt == null) continue;
      final sdata = PlayerSvtData.svt(svt);
      sdata.updateRankUps(region: options.region);
      BattleServantData support = await BattleServantData.fromPlayerSvtData(
        sdata,
        battleData.getNextUniqueId(),
        isUseGrandBoard: battleData.isUseGrandBoard,
      );
      battleData.onFieldAllyServants[1] = support;
      await battleData.initActorSkills([support]);
      // await support.enterField(battle);
      await _activateActiveSkills(battleData, 1);
      battleData.onFieldAllyServants[1] = null;
    }
    for (int index = 0; index < battleData.masterSkillInfo.length; index++) {
      await battleData.activateMysticCodeSkill(index);
    }

    if (options.twiceActiveSkill && options.enableActiveSkills) {
      await _activateActiveSkills(battleData, 0);
    }

    if (options.commandSpell) {
      // Command Spell: Release NP on the attacker. Its NP gain is discarded below, but using a
      // Command Spell triggers the class board's "Command Spell Excitation" (ATK up, 1 turn).
      battleData.playerTargetIndex = 0;
      await battleData.commandSpellReleaseNP();
    }

    actor.np = ConstData.constants.fullTdPoint;

    final CommandCardData? card;
    if (critCardType != null) {
      // a single critical command card of the requested type, in place of the NP
      card = actor.getCards().firstWhereOrNull((e) => CardType.matches(e.cardType, critCardType));
      card?.critical = true;
    } else {
      card = actor.getNPCard();
    }
    if (card == null) {
      print('svt ${svt.collectionNo}-${svt.lName.l}: No ${critCardType == null ? 'NP' : 'card $critCardType'}');
      return null;
    }
    await battleData.playerTurn([CombatAction(actor, card)]);

    data.actor = actor;

    for (final record in battleData.recorder.records) {
      if (record is BattleAttackRecord) {
        if (record.attacker.uniqueId != actor.uniqueId || record.card == null) continue;
        final recordCopy = record.copy();
        recordCopy.targets.removeWhere((target) => enemies.every((e) => e.uniqueId != target.target.uniqueId));
        if (recordCopy.targets.isNotEmpty) {
          data.attacks.add(recordCopy);
          for (final target in recordCopy.targets) {
            data.attackNp += Maths.sum(target.result.npGains);
            data.totalDamage += Maths.sum(target.result.damages);
          }
        }
      } else if (record is BattleInstantDeathRecord) {
        if (record.activator?.uniqueId != actor.uniqueId) continue;
        final recordCopy = record.copy();
        recordCopy.targets.removeWhere((target) => enemies.every((e) => e.uniqueId != target.target.uniqueId));
        if (recordCopy.targets.isNotEmpty) {
          data.attacks.add(recordCopy);
        }
      }
    }
    data.totalNp = actor.np;

    if (data.attacks.isEmpty) return null;
    // print('${svt.collectionNo}-${svt.lName.l}: DMG ${result.totalDamage}');
    return data;
  }

  static const _fixedSvtSkillOrders = <int, List<int>>{
    100700: [2, 1, 3], // Gawain 高文
    100500: [3, 2, 1], // Nero Claudius (No.5)
    103900: [3, 2, 1], // Lakshmi Bai
    200800: [2, 1, 3], // Tristan 崔斯坦
    301300: [2, 1, 3], // Scáthach 斯卡哈
    401200: [1, 3, 2], // Ozymandias 奥兹曼迪斯
    600300: [1, 2], // 百貌のハサン
    600800: [2, 1, 3], // Cleopatra 克娄巴特拉
    604700: [3, 1, 2], // Tezcatlipoca 烟雾镜
    700300: [3, 1, 2], // 吕布奉先
    703500: [3, 2, 1], // 森長可
    2500700: [3, 2, 1], // Abigail Williams (Summer)
    2501200: [2, 1, 3], // Cnoc na Riabh Yaraan-doo 诺克娜蕾
  };
  Future<void> _activateActiveSkills(BattleData battleData, int svtIndex) async {
    final svt = battleData.onFieldAllyServants.getOrNull(svtIndex)?.niceSvt;
    assert(svt != null);
    if (svt == null) return;
    List<int> skillNums = _fixedSvtSkillOrders[svt.id] ?? [1, 2, 3];
    for (final skillNum in skillNums) {
      // didn't check skill seal
      await battleData.activateSvtSkill(svtIndex, skillNum - 1);
    }
  }

  PlayerSvtData? getSvtData(Servant svt, int limitCount) {
    final data = PlayerSvtData.svt(svt);
    data.extraPassives = svt.extraPassive.toList();
    if (options.usePlayerSvt == PreferPlayerSvtDataSource.none) {
      data.lv = options.svtLv == SvtLv.maxLv ? svt.lvMax : options.svtLv.lv!;
      data.hpFou = data.atkFou = options.fouHpAtk;

      if (svt.rarity <= 3 || svt.obtains.contains(SvtObtain.eventReward)) {
        data.tdLv = options.tdR3;
      } else if (svt.rarity == 4) {
        data.tdLv = options.tdR4;
      } else if (svt.rarity == 5) {
        data.tdLv = options.tdR5;
      }
    } else {
      final status = svt.status;
      if (!status.favorite) return null;
      data.fromUserSvt(
        svt: svt,
        status: status,
        plan: options.usePlayerSvt == PreferPlayerSvtDataSource.current ? status.cur : svt.curPlan,
        limitCount: limitCount,
      );
    }
    raising?.raise(data);
    data.grandSvt = options.grandSvt.isGrand(svt);
    if (data.grandSvt && !options.grandBoard.isNone) {
      if (options.equip2Type != BondEquipType.none) {
        // TODO_: Mash has two bond equips
        final equip2 = db.gameData.craftEssencesById[svt.bondEquips.firstOrNull];
        if (equip2 != null) {
          data.equip2 = SvtEquipData(ce: equip2, limitBreak: true, lv: equip2.lvMax);
        }
      }
      if (options.equip2Type == BondEquipType.skillChange) {
        data.classBoardData.grandBondEquipSkillChange = true;
      }
      final equip3 = db.gameData.craftEssencesById[options.equip3];
      data.equip3 = SvtEquipData(ce: equip3, lv: equip3?.lvMax ?? 1, limitBreak: true);
    }
    final baseBoard = ClassBoard.getClassBoard(svt.classId);
    if (baseBoard != null) {
      data.classBoardData.classBoardSquares = options.classBoard.getPlan(baseBoard).enhancedSquares.toList();
    }
    final grandBoard = data.grandSvt && !options.grandBoard.isNone ? ClassBoard.getGrandClassBoard(svt.classId) : null;
    if (grandBoard != null) {
      data.classBoardData.grandClassBoardSquares = options.grandBoard.getPlan(grandBoard).enhancedSquares.toList();
      data.classBoardData.applyMaxCounts(svt.classId, ClassBoardStatisticsData.getMaxCounts(grandBoard));
    }

    data.limitCount = limitCount;
    data.updateRankUps(region: options.region);
    if (!options.enableActiveSkills) {
      data.skills.fillRange(0, data.skills.length, null);
    }
    if (options.playerAppend) {
      // player's own append levels: from the plan chosen in Player Data, or current status without player data
      final plan = options.usePlayerSvt == PreferPlayerSvtDataSource.target ? svt.curPlan : svt.status.cur;
      data.appendLvs = List.generate(data.appendLvs.length, (index) => plan.appendSkills.getOrNull(index) ?? 0);
    } else {
      for (int index = 0; index < data.appendLvs.length; index++) {
        data.appendLvs[index] = (options.appendSkills.getOrNull(index) ?? false) ? 10 : 0;
      }
    }

    final extraBuffs = options.extraBuffs.buildSkill();
    if (extraBuffs != null) {
      data.addCustomPassive(extraBuffs, extraBuffs.maxLv);
    }
    // CE
    final ce = db.gameData.craftEssencesById[options.ceId];
    if (ce != null) {
      data.equip1 = SvtEquipData(
        ce: ce,
        lv: options.ceLv.clamp(0, ce.lvMax), // allow lv0 for ignore CE ATK/HP
        limitBreak: options.ceMLB,
      );
    }
    return data;
  }

  QuestPhase getQuest() {
    List<QuestEnemy> enemies = [];
    options.enemyCount = options.enemyCount.clamp(1, 6);
    for (int index = 0; index < options.enemyCount; index++) {
      final enemy = TdDmgSolver.copyEnemy(options.enemy);
      enemy
        ..deckId = index + 1
        ..npcId = index + 11;
      if (options.addDebuffImmuneEnemy) {
        enemy.classPassive.addPassive.add(_debuffImmuneSkill);
      }
      for (final (skill, lv) in options.enemySkills) {
        enemy.classPassive.addPassive.add(skill.toNice());
        enemy.classPassive.addPassiveLvs.add(lv);
      }
      enemies.add(enemy);
    }

    return QuestPhase(
      name: 'TD DMG Test',
      id: -1,
      phase: 1,
      phases: [1],
      warId: options.warId,
      individuality: options.fieldTraits.toList(),
      stages: [Stage(wave: 1, enemyFieldPosCount: max(3, enemies.length), enemies: enemies)],
      extraDetail: QuestPhaseExtraDetail()..setValue('isUseGrandBoard', options.grandBoard.isNone ? null : 1),
    );
  }

  BattleDelegate getDelegate() {
    final delegate = BattleDelegate();
    delegate.decideOC = (_actor, baseOC, upOC) => options.fixedOC ? options.oc : options.oc + upOC;
    delegate.whetherTd = (_actor) => true;
    delegate.actWeight = (_actor) async {
      // better to pass skill
      // Summer Beni-Enma
      if (_actor?.svtId == 705300) {
        return 1;
      }
      return null;
    };
    delegate.skillActSelect = (_actor) async {
      if (_actor?.svtId == 2501100) {
        return 1;
      }
      // if (_actor?.svtId == 204900) {
      //   return -1;
      // }
      return -1;
    };
    if (options.damageNpHpRatioMax) {
      delegate.hpRatio = (_actor, battleData, func, vals) {
        if (func?.funcType == FuncType.damageNpHpratioLow) {
          return 1;
        } else if (func?.funcType == FuncType.damageNpHpratioHigh) {
          return _actor.maxHp;
        }
        return null;
      };
    }
    if (options.forceDamageNpSe) {
      delegate.damageNpSE = (_actor, func, vals) {
        final funcType = func?.funcType;
        if ([
          FuncType.damageNpRare,
          FuncType.damageNpStateIndividualFix,
          FuncType.damageNpStateIndividual,
        ].contains(funcType)) {
          return DamageNpSEDecision(useCorrection: true);
        } else if (funcType == FuncType.damageNpIndividualSum) {
          return DamageNpSEDecision(
            useCorrection: true,
            indivSumCount: options.damageNpIndivSumCount ?? vals.ParamAddMaxCount,
          );
        } else if (funcType == FuncType.damageNpBattlePointPhase) {
          return DamageNpSEDecision(useCorrection: true, indivSumCount: options.damageNpIndivSumCount ?? 10);
        }
        return null;
      };
    }

    return delegate;
  }

  static QuestEnemy copyEnemy(QuestEnemy enemy) {
    final enemy2 = QuestEnemy.fromJson(enemy.toJson());
    enemy2
      ..deck = DeckType.enemy
      ..deckId = 1;
    enemy.enemyScript.setValue('shift', null);
    return enemy2;
  }
}
