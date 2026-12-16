/// [ReviewScreen]: post-game analysis over real review records.
///
/// Games come from [ReviewLog] (written by play/watch and standard arena
/// games); a picker selects among the latest 20, and the screen re-runs
/// its review whenever the log grows. The pipeline is real:
/// [resolveReviewEvaluator] resolves embedded Stockfish (with an honest
/// [HeuristicEvaluator] fallback + reason on platforms that cannot spawn
/// it), [reviewInputsFor] converts the stored game into per-move inputs,
/// and [WintrReviewService.reviewGame] produces the report — no canned
/// plies or evals.
///
/// Every dependent view follows the replay cursor (`_ply` = applied plies,
/// 0 = start): quality chip + tier + White-relative evals for the last
/// applied move, the clamped eval graph (mate anchors saturate), before/
/// after boards with the last-move highlight, accuracy +
/// summary card, key moments (tap jumps the cursor) and a clickable
/// [MoveList] with quality marks. The resolved evaluation **source** and
/// any fallback reason are always rendered next to the scores — heuristic
/// estimates are never presented as engine output. Each review run owns
/// its evaluator handle and disposes it (Stockfish process included) when
/// replaced or the screen goes away.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kPrimaryMouseButton, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../review/engine_adapter.dart' show EngineSources;
import '../../review/quality.dart' show qualityDisplayName;
import '../../review/wintr_review.dart';
import '../../theme/registry.dart';
import '../backend_bridge.dart';
import '../widgets/activity_panel.dart' show redactSecrets;
import '../widgets/boards.dart';
import '../widgets/chessboard.dart';
import '../widgets/review_summary.dart';
import '../widgets/scrub_shortcuts.dart';
import '../widgets/tab_visibility.dart';
import 'variant_replay_screen.dart';

/// Post-game review: replay, evals, move record, commentary, accuracy.
class ReviewScreen extends ConsumerStatefulWidget {
  /// Creates the review screen.
  const ReviewScreen({super.key, this.onOpenGame, this.initialGame});

  /// Opens the game room from the empty review library.
  final VoidCallback? onOpenGame;

  /// Opens a specific finished game when coming from the game room.
  final ReviewGame? initialGame;

  @override
  ConsumerState<ReviewScreen> createState() => _ReviewScreenState();
}

class _ReviewScreenState extends ConsumerState<ReviewScreen> {
  /// Currently selected record id (`ReviewGame.id`).
  String? _gameId;

  /// Snapshot of the selected record (kept so later caps/edits of the log
  /// cannot mutate the game under review).
  ReviewGame? _game;

  /// FEN history for [_game] (via [fensFor]); rebuilt defensively.
  List<String> _fens = const <String>[];

  /// Replay cursor: number of applied plies (0 = start position).
  int _ply = 0;

  /// Direction of the last cursor move (`+1`/`-1` adjacent, `0`/larger for
  /// jumps); lets the after-board animate adjacent scrubs (§15.3).
  int _scrubDelta = 0;

  /// Report for the last completed run.
  ReviewReport? _report;
  final _evalPlotKey = GlobalKey();

  /// Resolved evaluator for the displayed report (disposed on replace).
  ReviewEvaluatorHandle? _handle;

  /// Failure text of the last run, if any.
  String? _error;

  /// Evaluator provenance for the displayed report. Kept separately so the
  /// banner/graph stay honest after [_suspend] disposes the handle while the
  /// tab is hidden.
  String? _reportSource;
  String? _reportFallbackReason;

  /// Whether a review run is in flight.
  bool _loading = false;

  /// Run token: invalidates stale async completions.
  int _runToken = 0;

  /// §10.2 seam — injected for tests; production defaults to [resolveReviewEvaluator].
  Future<ReviewEvaluatorHandle> Function() _evalFactory =
      resolveReviewEvaluator;

  /// Whether the shell's Review tab is currently visible.
  bool _visible = true;

  /// Per-scope stores (§13 telemetry isolation).
  late final ReviewLog _reviewLog;
  late final VariantReviewLog _variantReviewLog;
  late final QualityLog _qualityLog;

  @override
  void initState() {
    super.initState();
    _evalFactory = ref.read(reviewEvaluatorFactoryProvider);
    _reviewLog = ref.read(reviewLogProvider);
    _variantReviewLog = ref.read(variantReviewLogProvider);
    _qualityLog = ref.read(qualityLogProvider);
    _reviewLog.addListener(_onLogChanged);
    // Selection and the review run are deferred to [didChangeDependencies]:
    // the shell builds every tab eagerly inside its IndexedStack, and this
    // screen must not spawn Stockfish while its tab is hidden.
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TabVisibility.of(context);
    _visible = visible;
    if (!visible) {
      _suspend();
      return;
    }
    _ensureSelected(run: true);
  }

  @override
  void dispose() {
    _runToken++;
    _reviewLog.removeListener(_onLogChanged);
    final handle = _handle;
    _handle = null;
    if (handle != null) unawaited(handle.dispose());
    super.dispose();
  }

  List<ReviewGame> get _games {
    final games = _reviewLog.games;
    final initial = widget.initialGame;
    if (initial == null) return games;
    // Keep the game requested by the shortcut even if the history cap rolled
    // it out while the user was on another tab.
    return [initial, ...games.where((game) => game.id != initial.id)];
  }

  /// Selects the requested or newest record when none/stale is selected; with [run],
  /// starts a review when the current selection has no report yet.
  void _ensureSelected({required bool run}) {
    final games = _games;
    if (games.isEmpty) {
      if (_gameId != null || _game != null) {
        setState(() {
          _game = null;
          _gameId = null;
          _fens = const <String>[];
          _report = null;
          _error = null;
          _reportSource = null;
          _reportFallbackReason = null;
          _scrubDelta = 0;
        });
      }
      return;
    }
    final stillListed = _gameId != null && games.any((g) => g.id == _gameId);
    if (!stillListed) {
      _selectGame(games.first, run: run);
    } else if (run && _report == null && _error == null && !_loading) {
      _runReview();
    }
  }

  /// Stops in-flight review work and releases the evaluator (Stockfish process
  /// included) while this tab is hidden.
  void _suspend() {
    _runToken++; // Invalidate a completion that is still in flight.
    final handle = _handle;
    _handle = null;
    if (handle != null) unawaited(handle.dispose());
    if (_loading) {
      setState(() => _loading = false);
    }
  }

  /// Re-reads the log when games are recorded: follows the newest entry
  /// while the user has not picked an older one, and drops a selection
  /// whose record fell off the capped log.
  void _onLogChanged() {
    if (!mounted) return;
    final games = _games;
    if (games.isEmpty) {
      _ensureSelected(run: false);
      return;
    }
    final stillListed = _gameId != null && games.any((g) => g.id == _gameId);
    if (!stillListed) {
      // Do not spawn a review for a hidden tab; [didChangeDependencies] will
      // run it when the tab becomes visible again.
      _selectGame(games.first, run: _visible);
    } else {
      setState(() {});
    }
  }

  /// Selects [game], resets the cursor and — when [run] — kicks off a fresh
  /// review run.
  void _selectGame(ReviewGame game, {bool run = true}) {
    setState(() {
      _game = game;
      _gameId = game.id;
      _fens = fensFor(game);
      _ply = 0;
      _scrubDelta = 0;
      _report = null;
      _error = null;
      _reportSource = null;
      _reportFallbackReason = null;
    });
    if (run) _runReview();
  }

  /// Seeks the replay cursor to [target] (clamped to [total]), remembering
  /// the step direction so adjacent scrubs animate through the §15.2 motion
  /// layer (§15.3). Multi-ply jumps record a non-adjacent delta, which the
  /// board treats as a snap.
  void _seekPly(int target, int total) {
    final clamped = target.clamp(0, total);
    if (clamped == _ply) return;
    setState(() {
      _scrubDelta = clamped - _ply;
      _ply = clamped;
    });
  }

  /// Maps scrub key actions onto the replay cursor (§15.3).
  void _onScrubAction(
    ScrubAction action,
    ReviewGame game,
    ReviewReport report,
  ) {
    final total = math.min(game.ucis.length, report.moves.length);
    switch (action) {
      case ScrubAction.stepBack:
        _seekPly(_ply - 1, total);
      case ScrubAction.stepForward:
        _seekPly(_ply + 1, total);
      case ScrubAction.toStart:
        _seekPly(0, total);
      case ScrubAction.toEnd:
        _seekPly(total, total);
    }
  }

  /// Re-checks the log and keeps the selection when it still exists.
  void _refreshList() {
    final games = _games;
    if (games.isEmpty) {
      setState(() {
        _game = null;
        _gameId = null;
        _fens = const <String>[];
        _report = null;
        _error = null;
        _reportSource = null;
        _reportFallbackReason = null;
        _scrubDelta = 0;
      });
      return;
    }
    if (_gameId == null || !games.any((g) => g.id == _gameId)) {
      _selectGame(games.first, run: _visible);
      return;
    }
    setState(() {});
  }

  /// Runs one review of the selected game with a fresh evaluator handle.
  ///
  /// The token guards against stale completions: a newer run replaces and
  /// disposes the previous handle, and an outdated run disposes its own
  /// handle without touching the current one.
  Future<void> _runReview() async {
    if (!_visible) return; // Hidden tab: no evaluator work.
    final game = _game;
    final token = ++_runToken;
    if (game == null || game.ucis.isEmpty) {
      final previous = _handle;
      _handle = null;
      if (previous != null) unawaited(previous.dispose());
      setState(() {
        _report = null;
        _error = null;
        _loading = false;
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _report = null;
    });
    final previous = _handle;
    _handle = null;
    try {
      if (previous != null) await previous.dispose();
      if (!mounted || token != _runToken) return;
      final handle = await _evalFactory();
      if (!mounted || token != _runToken) {
        await handle.dispose();
        return;
      }
      _handle = handle;
      _reportSource = handle.resolvedSource;
      _reportFallbackReason = handle.fallbackReason;
      final service = WintrReviewService(evaluator: handle.evaluator);
      final report = await service.reviewGame(reviewInputsFor(game));
      if (!mounted || token != _runToken) return;
      _qualityLog.setAll(<String>[
        for (final move in report.moves)
          if (move.supported) qualityMarkFor(move.assessment.quality),
      ]);
      setState(() {
        _report = report;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || token != _runToken) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final games = _games;
    if (games.isEmpty) return _buildEmptyState();
    final game = _game ?? games.first;
    final report = _report;
    return ScrubShortcuts(
      enabled: report != null && game.ucis.isNotEmpty,
      onAction: (action) {
        final r = report;
        if (r == null) return;
        _onScrubAction(action, game, r);
      },
      child: LayoutBuilder(
        builder: (context, viewport) {
          final wide = viewport.maxWidth >= 760;
          final gutter = wide ? 20.0 : 12.0;
          final headerReserve = wide ? 210.0 : 230.0;
          return SingleChildScrollView(
            padding: EdgeInsets.all(gutter),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: wide ? 1420 : 620),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _buildHeader(games, game),
                    const SizedBox(height: 12),
                    if (game.ucis.isEmpty || report != null)
                      LayoutBuilder(
                        builder: (context, region) {
                          final boardWidth = math.min(
                            wide
                                ? (region.maxWidth - 16) * 0.50
                                : region.maxWidth,
                            (viewport.maxHeight - headerReserve).clamp(
                              wide ? 260.0 : 220.0,
                              740.0,
                            ),
                          );
                          final board = SizedBox(
                            width: boardWidth,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                KeyedSubtree(
                                  key: const ValueKey<String>(
                                    'review-before-after',
                                  ),
                                  child: _buildBeforeAfter(game),
                                ),
                                if (report != null && game.ucis.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  _buildReplayAndQualityCard(game, report),
                                ],
                              ],
                            ),
                          );
                          final detailsWidth =
                              region.maxWidth - boardWidth - 16;
                          final details = game.ucis.isEmpty
                              ? const Card(
                                  child: Padding(
                                    padding: EdgeInsets.all(16),
                                    child: Text(
                                      'This game ended before the first move.',
                                    ),
                                  ),
                                )
                              : _buildReportDetails(
                                  game,
                                  report!,
                                  wide: wide,
                                  detailsWidth: detailsWidth,
                                );
                          return wide
                              ? Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    board,
                                    const SizedBox(width: 16),
                                    Expanded(child: details),
                                  ],
                                )
                              : Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Center(child: board),
                                    const SizedBox(height: 12),
                                    details,
                                  ],
                                );
                        },
                      )
                    else if (_loading)
                      _buildLoading(game)
                    else if (_error != null)
                      _buildError()
                    else
                      const Text('Press "Re-run review" to analyze this game.'),
                    const SizedBox(height: 12),
                    _buildVariantReplays(),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildReportDetails(
    ReviewGame game,
    ReviewReport report, {
    required bool wide,
    double detailsWidth = 0,
  }) {
    final twoColDetails = wide && detailsWidth >= 540;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildEvalGraph(report, height: wide ? 176 : 140),
        const SizedBox(height: 10),
        if (twoColDetails)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 5,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ReviewSummary(report: report),
                    if (report.keyMoments.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      _buildKeyMoments(report),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 5,
                child: _buildMoveList(game, report, maxHeight: 360),
              ),
            ],
          )
        else ...[
          _buildMoveList(game, report),
          const SizedBox(height: 10),
          ReviewSummary(report: report),
          if (report.keyMoments.isNotEmpty) ...[
            const SizedBox(height: 10),
            _buildKeyMoments(report),
          ],
        ],
      ],
    );
  }

  /// Empty state when nothing has been recorded yet.
  Widget _buildEmptyState() {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Text(
                  'Game history',
                  style: theme.textTheme.headlineSmall,
                ),
              ),
              const SizedBox(height: 16),
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 28,
                    vertical: 40,
                  ),
                  child: Column(
                    children: <Widget>[
                      Container(
                        width: 64,
                        height: 64,
                        decoration: BoxDecoration(
                          color: colors.primaryContainer,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: Icon(
                          Icons.analytics_outlined,
                          size: 32,
                          color: colors.onPrimaryContainer,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        'No standard games recorded yet',
                        style: theme.textTheme.titleLarge,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 460),
                        child: Text(
                          'Finished standard games appear here automatically '
                          'for move-by-move engine evaluation, accuracy scores, '
                          'and key moment breakdowns.',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                          textAlign: TextAlign.center,
                        ),
                      ),
                      const SizedBox(height: 20),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        alignment: WrapAlignment.center,
                        children: const <Widget>[
                          StatChip(
                            label: 'Accuracy',
                            value: 'White & Black',
                            icon: Icons.percent,
                          ),
                          StatChip(
                            label: 'Ratings',
                            value: '!! · ! · ? · ??',
                            icon: Icons.auto_awesome_outlined,
                          ),
                          StatChip(
                            label: 'Eval',
                            value: 'Interactive graph',
                            icon: Icons.show_chart,
                          ),
                        ],
                      ),
                      const SizedBox(height: 24),
                      Wrap(
                        spacing: 10,
                        runSpacing: 8,
                        alignment: WrapAlignment.center,
                        children: [
                          if (widget.onOpenGame != null)
                            FilledButton.icon(
                              onPressed: widget.onOpenGame,
                              icon: const Icon(Icons.grid_view_rounded),
                              label: const Text('Open game room'),
                            ),
                          OutlinedButton.icon(
                            onPressed: _refreshList,
                            icon: const Icon(Icons.refresh),
                            label: const Text('Refresh'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              _buildVariantReplays(),
            ],
          ),
        ),
      ),
    );
  }

  /// Chaotic-variant replays recorded by the arena.
  ///
  /// These are engine-free and live in a separate log; they remain available
  /// even when no standard game has been recorded.
  Widget _buildVariantReplays() {
    return ListenableBuilder(
      listenable: variantReviewLogListenable(_variantReviewLog),
      builder: (context, _) {
        final games = _variantReviewLog.games;
        if (games.isEmpty) return const SizedBox.shrink();
        return Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ListTile(
                leading: const Icon(Icons.auto_awesome_motion_outlined),
                title: const Text('Chaotic replays'),
                subtitle: Text(
                  '${games.length} recorded · lossless board + interpretation chain',
                ),
              ),
              for (final game in games.take(5))
                ListTile(
                  leading: const Icon(Icons.replay_outlined),
                  title: Text('${game.whiteLabel} vs ${game.blackLabel}'),
                  subtitle: Text(
                    '${game.outcome}'
                    '${game.reason.isEmpty ? '' : ' · ${game.reason}'}'
                    ' · ${game.plies.length} plies',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => VariantReplayScreen(record: game),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  /// Game picker + refresh / re-run controls.
  Widget _buildHeader(List<ReviewGame> games, ReviewGame game) {
    final theme = Theme.of(context);
    return LayoutBuilder(
      builder: (context, constraints) => Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  DropdownMenu<String>(
                    key: ValueKey<String>('game-${game.id}'),
                    width: math.min(
                      380,
                      math.max(0, constraints.maxWidth - 32),
                    ),
                    label: const Text('Game'),
                    initialSelection: game.id,
                    onSelected: (id) {
                      if (id == null || id == game.id) return;
                      _selectGame(games.firstWhere((g) => g.id == id));
                    },
                    dropdownMenuEntries: <DropdownMenuEntry<String>>[
                      for (final g in games)
                        DropdownMenuEntry(
                          value: g.id,
                          label:
                              '${g.whiteLabel} vs ${g.blackLabel} '
                              '· ${g.mode}',
                        ),
                    ],
                  ),
                  if (game.ucis.isNotEmpty)
                    FilledButton.tonalIcon(
                      onPressed: _loading ? null : _runReview,
                      icon: const Icon(Icons.refresh),
                      label: const Text('Re-run review'),
                    ),
                  TextButton.icon(
                    onPressed: _refreshList,
                    icon: const Icon(Icons.list_alt_outlined),
                    label: const Text('Refresh list'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '${games.length} recorded game${games.length == 1 ? '' : 's'}'
                    ' · ${game.mode} · ${game.ucis.length} half-move${game.ucis.length == 1 ? '' : 's'}',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (game.ucis.isNotEmpty) _buildSourceBanner(),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Always-visible evaluation provenance line (source honesty).
  Widget _buildSourceBanner() {
    final theme = Theme.of(context);
    final handle = _handle;
    final source = handle?.resolvedSource ?? _reportSource;
    final reason = handle?.fallbackReason ?? _reportFallbackReason ?? '';
    final isStockfish = source == EngineSources.stockfishUci;
    final color = isStockfish
        ? theme.colorScheme.primaryContainer
        : theme.colorScheme.tertiaryContainer;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Wrap(
        spacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Icon(
            isStockfish ? Icons.memory_outlined : Icons.functions_outlined,
            size: 18,
          ),
          Text(
            'Evaluation source: ${source == null ? 'Connecting…' : _evalSourceLabel(source)}',
            style: theme.textTheme.labelSmall,
          ),
          if (reason.isNotEmpty)
            Tooltip(
              message: redactSecrets(reason),
              child: const Icon(Icons.info_outline, size: 18),
            ),
        ],
      ),
    );
  }

  /// Indeterminate progress card while the review runs.
  Widget _buildLoading(ReviewGame game) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const LinearProgressIndicator(),
            const SizedBox(height: 12),
            Text('Reviewing ${game.ucis.length} moves…'),
          ],
        ),
      ),
    );
  }

  /// Failure card with retry.
  Widget _buildError() {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'Review failed',
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
            const SizedBox(height: 8),
            Text(_error ?? 'Unknown error.'),
            const SizedBox(height: 8),
            FilledButton.tonalIcon(
              onPressed: _runReview,
              icon: const Icon(Icons.refresh),
              label: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }

  /// Combined replay controls + move quality assessment card below the board.
  Widget _buildReplayAndQualityCard(ReviewGame game, ReviewReport report) {
    final theme = Theme.of(context);
    final total = math.min(game.ucis.length, report.moves.length);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                IconButton(
                  tooltip: 'First position',
                  visualDensity: VisualDensity.compact,
                  onPressed: _ply <= 0 ? null : () => _seekPly(0, total),
                  icon: const Icon(Icons.first_page),
                ),
                IconButton(
                  tooltip: 'Previous move',
                  visualDensity: VisualDensity.compact,
                  onPressed: _ply <= 0 ? null : () => _seekPly(_ply - 1, total),
                  icon: const Icon(Icons.chevron_left),
                ),
                Expanded(
                  child: Slider(
                    value: _ply.clamp(0, total).toDouble(),
                    min: 0,
                    max: total == 0 ? 1 : total.toDouble(),
                    divisions: total == 0 ? null : total,
                    label: 'Ply $_ply',
                    onChanged: total == 0
                        ? null
                        : (v) => _seekPly(v.round(), total),
                  ),
                ),
                IconButton(
                  tooltip: 'Next move',
                  visualDensity: VisualDensity.compact,
                  onPressed: _ply >= total
                      ? null
                      : () => _seekPly(_ply + 1, total),
                  icon: const Icon(Icons.chevron_right),
                ),
                IconButton(
                  tooltip: 'Last position',
                  visualDensity: VisualDensity.compact,
                  onPressed: _ply >= total
                      ? null
                      : () => _seekPly(total, total),
                  icon: const Icon(Icons.last_page),
                ),
                const SizedBox(width: 4),
                Text(
                  'Ply $_ply / $total',
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontFeatures: const <FontFeature>[
                      FontFeature.tabularFigures(),
                    ],
                  ),
                ),
              ],
            ),
            const Divider(height: 12),
            KeyedSubtree(
              key: const ValueKey<String>('review-quality-row'),
              child: _buildQualityRow(game, report),
            ),
          ],
        ),
      ),
    );
  }

  /// The last applied ply's assessment, when the cursor is past the start.
  ReviewedMove? _currentMove(ReviewReport report) {
    final index = _ply - 1;
    if (index < 0 || index >= report.moves.length) return null;
    return report.moves[index];
  }

  /// SAN label for ply [index], falling back to UCI when SAN is missing.
  String _sanAt(ReviewGame game, int index) {
    if (index < 0) return '–';
    if (index < game.sans.length && game.sans[index].isNotEmpty) {
      return game.sans[index];
    }
    return index < game.ucis.length ? game.ucis[index] : '?';
  }

  /// Quality chip + tier + evals for the cursor move.
  Widget _buildQualityRow(ReviewGame game, ReviewReport report) {
    final theme = Theme.of(context);
    final move = _currentMove(report);
    if (move == null) {
      return Text('Start position', style: theme.textTheme.bodySmall);
    }
    final mark = qualityMarkFor(move.assessment.quality);
    final qColor = qualityColorFor(mark, brightness: theme.brightness);
    return Wrap(
      spacing: 10,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        Text(_sanAt(game, move.moveIndex), style: theme.textTheme.titleLarge),
        if (move.supported)
          Tooltip(
            message: qualityDisplayName(move.assessment.quality),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: qColor.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(color: qColor.withValues(alpha: 0.4)),
              ),
              child: Text(
                mark,
                style: theme.textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  color: qColor,
                ),
              ),
            ),
          ),
        if (move.beforeCp != null && move.afterCp != null)
          Tooltip(
            message: 'Evaluation before and after the move',
            child: Text(
              '${_evalLabel(move.beforeCp)} → ${_evalLabel(move.afterCp)}',
              style: theme.textTheme.bodyMedium?.copyWith(
                fontFeatures: const <FontFeature>[
                  FontFeature.tabularFigures(),
                ],
              ),
            ),
          ),
        if (move.bestMoveUci case final best?
            when move.moveIndex < game.ucis.length &&
                best != game.ucis[move.moveIndex])
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainer,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text('Engine pick $best', style: theme.textTheme.bodySmall),
          ),
      ],
    );
  }

  /// White-relative centipawn score as `+x.xx` pawns (or `?`).
  String _evalLabel(int? cp) {
    if (cp == null) return '?';
    final pawns = cp / 100.0;
    return '${pawns >= 0 ? '+' : ''}${pawns.toStringAsFixed(2)}';
  }

  void _scrubEvalPlot(PointerEvent event, int total) {
    if (event.kind != PointerDeviceKind.mouse ||
        (event.buttons & (kPrimaryMouseButton | kSecondaryMouseButton)) == 0) {
      return;
    }
    final plot = _evalPlotKey.currentContext?.findRenderObject();
    if (plot is! RenderBox || !plot.hasSize || plot.size.width <= 0) return;
    final x = plot.globalToLocal(event.position).dx;
    final fraction = (x / plot.size.width).clamp(0.0, 1.0);
    _seekPly((fraction * total).round(), total);
  }

  /// Eval graph (White-relative pawns) synced to the replay cursor.
  Widget _buildEvalGraph(ReviewReport report, {double height = 180}) {
    final theme = Theme.of(context);
    final spots = <FlSpot>[];
    if (report.moves.isNotEmpty && report.moves.first.beforeCp != null) {
      spots.add(FlSpot(0, _pawns(report.moves.first.beforeCp!)));
    }
    for (var i = 0; i < report.moves.length; i++) {
      final cp = report.moves[i].afterCp;
      if (cp != null) spots.add(FlSpot((i + 1).toDouble(), _pawns(cp)));
    }
    if (spots.isEmpty) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Text(
            'No evaluations available',
            style: theme.textTheme.bodyMedium,
          ),
        ),
      );
    }
    var minY = -1.0;
    var maxY = 1.0;
    for (final spot in spots) {
      minY = math.min(minY, spot.y - 0.5);
      maxY = math.max(maxY, spot.y + 0.5);
    }
    final source = _handle?.resolvedSource ?? _reportSource ?? 'unknown';
    final total = report.moves.length;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'Evaluation · ${_evalSourceLabel(source)}',
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            SizedBox(
              height: height,
              child: Listener(
                onPointerDown: (event) => _scrubEvalPlot(event, total),
                onPointerMove: (event) => _scrubEvalPlot(event, total),
                child: LineChart(
                  LineChartData(
                    lineTouchData: LineTouchData(
                      enabled: true,
                      touchTooltipData: LineTouchTooltipData(
                        fitInsideHorizontally: true,
                        fitInsideVertically: true,
                        getTooltipItems: (hits) => [
                          for (final hit in hits)
                            LineTooltipItem(
                              'Ply ${hit.x.toInt()} · ${_evalLabel(hit.x == 0 ? report.moves.first.beforeCp : report.moves[hit.x.toInt() - 1].afterCp)}',
                              TextStyle(
                                color: theme.colorScheme.onInverseSurface,
                              ),
                            ),
                        ],
                        getTooltipColor: (_) =>
                            theme.colorScheme.inverseSurface,
                      ),
                      touchCallback: (event, response) {
                        if (event is! FlTapUpEvent) return;
                        final hit = response?.lineBarSpots;
                        if (hit == null || hit.isEmpty) return;
                        _seekPly(hit.first.x.round().clamp(0, total), total);
                      },
                    ),
                    titlesData: FlTitlesData(
                      show: true,
                      topTitles: const AxisTitles(
                        sideTitles: SideTitles(showTitles: false),
                      ),
                      rightTitles: const AxisTitles(
                        sideTitles: SideTitles(showTitles: false),
                      ),
                      leftTitles: const AxisTitles(
                        sideTitles: SideTitles(
                          showTitles: true,
                          reservedSize: 34,
                          minIncluded: false,
                          maxIncluded: false,
                        ),
                      ),
                      bottomTitles: AxisTitles(
                        sideTitles: SideTitles(
                          showTitles: true,
                          reservedSize: 26,
                          interval: math.max(
                            1.0,
                            (report.moves.length / 10).ceilToDouble(),
                          ),
                        ),
                      ),
                    ),
                    gridData: const FlGridData(
                      show: true,
                      drawVerticalLine: false,
                    ),
                    borderData: FlBorderData(show: false),
                    minX: 0,
                    maxX: math.max(total, 1).toDouble(),
                    minY: minY,
                    maxY: maxY,
                    lineBarsData: <LineChartBarData>[
                      LineChartBarData(
                        spots: spots,
                        isCurved: true,
                        color: theme.colorScheme.primary,
                        barWidth: 3,
                        dotData: FlDotData(show: spots.length <= 48),
                      ),
                    ],
                    extraLinesData: ExtraLinesData(
                      horizontalLines: <HorizontalLine>[
                        HorizontalLine(
                          y: 0,
                          color: theme.colorScheme.outlineVariant,
                          strokeWidth: 1,
                        ),
                      ],
                      verticalLines: <VerticalLine>[
                        VerticalLine(
                          x: _ply.toDouble(),
                          color: theme.colorScheme.error,
                          strokeWidth: 2,
                        ),
                      ],
                    ),
                  ),
                  chartRendererKey: _evalPlotKey,
                  duration: Duration.zero,
                ),
              ),
            ),
            Text(
              'White-relative · Drag to scrub',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Centipawns → clamped White-relative pawns for the chart.
  double _pawns(int cp) => (cp / 100.0).clamp(-10.0, 10.0).toDouble();

  /// Before/after boards around the replay cursor.
  Widget _buildBeforeAfter(ReviewGame game) {
    final lastIndex = math.max(0, _fens.length - 1);
    final afterIndex = math.max(0, math.min(_ply, lastIndex));
    final lastUci = _ply >= 1 && _ply - 1 < game.ucis.length
        ? game.ucis[_ply - 1]
        : null;
    final int? motionIndex;
    if (_scrubDelta > 0) {
      motionIndex = _ply - 1;
    } else if (_scrubDelta < 0) {
      motionIndex = _ply;
    } else {
      motionIndex = null;
    }
    final motionUci =
        motionIndex != null &&
            motionIndex >= 0 &&
            motionIndex < game.ucis.length
        ? game.ucis[motionIndex]
        : null;
    final boardTheme = ref.watch(
      themeRegistryProvider.select((r) => r.boardTheme),
    );
    final pieceTheme = ref.watch(
      themeRegistryProvider.select((r) => r.pieceTheme),
    );
    final bright = lastUci != null && _ply >= 1;
    final board = Align(
      alignment: Alignment.topCenter,
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 760),
        child: AspectRatio(
          aspectRatio: 1,
          child: Chessboard(
            squares: _squaresAt(afterIndex),
            boardTheme: boardTheme,
            pieceTheme: pieceTheme,
            lastFrom: bright ? lastUci.substring(0, 2) : null,
            lastTo: bright ? lastUci.substring(2, 4) : null,
            motion: scrubMotionFor(motionUci, _scrubDelta),
            interactive: false,
            showCoordinates: true,
          ),
        ),
      ),
    );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[board],
        ),
      ),
    );
  }

  /// Board squares for FEN-history [index] (FEN or variant JSON payload).
  Map<String, String> _squaresAt(int index) {
    if (_fens.isEmpty) return const <String, String>{};
    final safe = index.clamp(0, _fens.length - 1);
    return squaresOfPayload(_fens[safe]);
  }

  String _evalSourceLabel(String source) => switch (source) {
    EngineSources.stockfishUci => 'Stockfish',
    EngineSources.wintrChess => 'WintrChess',
    EngineSources.heuristic => 'Heuristic',
    _ => source,
  };

  /// Clickable move list with quality/error marks.
  Widget _buildMoveList(
    ReviewGame game,
    ReviewReport report, {
    double maxHeight = 240,
  }) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('Moves', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 4),
            MoveList(
              moves: <String>[
                for (var i = 0; i < game.ucis.length; i++) _sanAt(game, i),
              ],
              currentIndex: _ply - 1,
              qualityMarks: <int, String>{
                for (var i = 0; i < report.moves.length; i++)
                  if (report.moves[i].supported)
                    i: qualityMarkFor(report.moves[i].assessment.quality),
              },
              errorPlies: <int>{
                for (var i = 0; i < game.fallbackFlags.length; i++)
                  if (game.fallbackFlags[i]) i,
              },
              onTapMove: (ply) => _seekPly(
                ply + 1,
                math.min(game.ucis.length, report.moves.length),
              ),
              maxHeight: maxHeight,
            ),
          ],
        ),
      ),
    );
  }

  /// Key-moment list; tap jumps the replay cursor to the moment.
  Widget _buildKeyMoments(ReviewReport report) {
    final theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('Key moments', style: theme.textTheme.titleSmall),
            for (final moment in report.keyMoments)
              ListTile(
                dense: true,
                leading: Icon(
                  qualityIconFor(qualityMarkFor(moment.quality)),
                  color: qualityColorFor(
                    qualityMarkFor(moment.quality),
                    brightness: theme.brightness,
                  ),
                ),
                title: Text(
                  'Ply ${moment.moveIndex + 1} · '
                  '${moment.moverIsWhite ? 'White' : 'Black'}',
                ),
                subtitle: Text(moment.note),
                onTap: () =>
                    _seekPly(moment.moveIndex + 1, report.moves.length),
              ),
            if (report.keyMoments.isEmpty)
              const Text('No supported swings — no key moments.'),
          ],
        ),
      ),
    );
  }
}
