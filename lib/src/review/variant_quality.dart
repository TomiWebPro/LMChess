/// Variant-specific move classification.
///
/// The standard [classify] table still applies, but the chaotic rules add two
/// explicit tiers the user asked for:
///
/// An invalid AI attempt can earn Super Brilliant when its resolution gains
/// at least [superBrilliantGain] cp, or Super Blunder when it loses more than
/// 500 cp. The tier reflects the swing from the mover's perspective.
///
/// Scores are White-relative centipawns; this function normalizes to the
/// mover before comparing, exactly like [classify].
library;

import 'quality.dart';

/// Minimum gain for Super Brilliant after an invalid AI attempt.
const int superBrilliantGain = 300;
const int _superBlunderLoss = 500;

/// A position at or above this mover-relative score is already winning, so a
/// further gain is not labeled super brilliant.
const int alreadyWinningCp = 900;

/// Mate anchors used by Stockfish projections.
const int variantMateScore = 90000;

/// Classifies one variant ply.
QualityAssessment classifyVariantMove({
  required int? beforeCp,
  required int? afterCp,
  required bool moverIsWhite,
  required bool supported,
  required bool attemptWasStandardLegal,
  required bool interpretationIsNonStandard,
  required bool capturesKing,
  required bool enemyKingTerminalLoss,
  required bool moverKingTerminalLoss,
  required bool kingCapturableNext,
  required bool mateAgainstMover,
  required bool wasAlreadyLost,
  required bool wasAlreadyWinning,
  required int moverKingsAfter,
  required String source,
  bool estimatesOnly = false,
  bool isModelAttempt = true,
}) {
  final tags = <String>[
    if (!attemptWasStandardLegal) 'illegal-attempt',
    if (interpretationIsNonStandard) 'interpreted',
    if (estimatesOnly || source == 'variant-heuristic') 'variant-heuristic',
    if (wasAlreadyLost) 'already-lost',
  ];

  if (!supported) {
    return QualityAssessment(
      quality: MoveQuality.unsupported,
      lossCp: null,
      rationale:
          'No evaluation backed this variant position; '
          'no quality judgment is made (source: $source).',
      beforeCp: beforeCp,
      afterCp: afterCp,
      supported: false,
      tags: tags,
    );
  }

  final loss = _loss(beforeCp, afterCp, moverIsWhite);
  if (loss == null) {
    return QualityAssessment(
      quality: MoveQuality.unsupported,
      lossCp: null,
      rationale: 'Missing before/after scores; no quality judgment is made.',
      beforeCp: beforeCp,
      afterCp: afterCp,
      supported: false,
      tags: tags,
    );
  }

  final invalidModelAttempt = isModelAttempt && !attemptWasStandardLegal;
  final superBrilliant =
      invalidModelAttempt && !wasAlreadyWinning && loss <= -superBrilliantGain;
  final superBlunder =
      invalidModelAttempt && !wasAlreadyLost && loss > _superBlunderLoss;

  // Both last kings gone: a terminal draw, not a blunder or brilliance.
  if (enemyKingTerminalLoss && moverKingTerminalLoss) {
    return QualityAssessment(
      quality: MoveQuality.best,
      lossCp: loss,
      rationale: 'Both last kings captured — terminal draw.',
      beforeCp: beforeCp,
      afterCp: afterCp,
      tags: <String>[...tags, 'terminal-draw'],
    );
  }

  if (enemyKingTerminalLoss || capturesKing) {
    return QualityAssessment(
      quality: superBrilliant
          ? MoveQuality.superBrilliant
          : MoveQuality.brilliant,
      lossCp: loss,
      rationale: enemyKingTerminalLoss
          ? 'Captured the enemy\'s last king — terminal win.'
          : 'Captured an enemy king; the variant\'s decisive mechanic.',
      beforeCp: beforeCp,
      afterCp: afterCp,
      tags: <String>[
        ...tags,
        'king-capture',
        if (enemyKingTerminalLoss) 'terminal-win',
      ],
    );
  }

  if (moverKingTerminalLoss) {
    return QualityAssessment(
      quality: superBlunder ? MoveQuality.superBlunder : MoveQuality.blunder,
      lossCp: loss,
      rationale: 'The mover\'s last king is gone — instant loss.',
      beforeCp: beforeCp,
      afterCp: afterCp,
      tags: <String>[...tags, 'instant-loss', 'terminal-loss'],
    );
  }

  if (!wasAlreadyLost &&
      moverKingsAfter == 1 &&
      (kingCapturableNext || mateAgainstMover)) {
    return QualityAssessment(
      quality: superBlunder ? MoveQuality.superBlunder : MoveQuality.blunder,
      lossCp: loss,
      rationale: kingCapturableNext
          ? 'The mover\'s last king is capturable next — instant loss.'
          : 'Mate against the mover from a non-lost position.',
      beforeCp: beforeCp,
      afterCp: afterCp,
      tags: <String>[...tags, 'instant-loss'],
    );
  }

  if (estimatesOnly || source == 'variant-heuristic') {
    return QualityAssessment(
      quality: MoveQuality.unsupported,
      lossCp: null,
      rationale: 'Variant position estimate only. No engine-backed move grade.',
      beforeCp: beforeCp,
      afterCp: afterCp,
      supported: false,
      tags: tags,
    );
  }

  if (superBrilliant || superBlunder) {
    return QualityAssessment(
      quality: superBrilliant
          ? MoveQuality.superBrilliant
          : MoveQuality.superBlunder,
      lossCp: loss,
      rationale: superBrilliant
          ? 'An invalid AI attempt resolved into a ${-loss} cp gain.'
          : 'An invalid AI attempt resolved into a $loss cp loss.',
      beforeCp: beforeCp,
      afterCp: afterCp,
      tags: <String>[...tags, if (superBrilliant) 'super-brilliant'],
    );
  }

  final tier = _tierFor(loss);
  return QualityAssessment(
    quality: tier,
    lossCp: loss,
    rationale: _rationaleFor(tier, loss),
    beforeCp: beforeCp,
    afterCp: afterCp,
    tags: tags,
  );
}

int? _loss(int? beforeCp, int? afterCp, bool moverIsWhite) {
  if (beforeCp == null || afterCp == null) return null;
  final before = moverIsWhite ? beforeCp : -beforeCp;
  final after = moverIsWhite ? afterCp : -afterCp;
  return before - after;
}

MoveQuality _tierFor(int loss) {
  // Projection scores measure the resulting position. They cannot rank
  // alternative interpretations under Chaotic rules.
  if (loss <= 25) return MoveQuality.excellent;
  if (loss <= 60) return MoveQuality.good;
  if (loss <= 120) return MoveQuality.inaccuracy;
  if (loss <= 250) return MoveQuality.mistake;
  return MoveQuality.blunder;
}

String _rationaleFor(MoveQuality tier, int loss) {
  if (loss < 0) {
    return '${tier.name}: improved by ${-loss} cp.';
  }
  return '${tier.name}: lost $loss cp.';
}
