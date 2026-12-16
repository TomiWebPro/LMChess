/// [ArenaScreen]: tournament configuration, live standings and mini boards.
///
/// The screen now runs **real** tournaments through the arena backend:
/// the config form builds a [TournamentConfig] (uuid id, selected agent
/// ids, `games = pairs × games per pairing × rounds`, fixed 600 s time
/// control, standard/chaotic mode from the chip, the concurrency slider as
/// `maxConcurrentGames`, balanced colors, a time-based seed), [ArenaScheduler.generateSchedule] lays out the pairings and
/// [ArenaScheduler.run] executes them with bounded concurrency and
/// per-game failure isolation. Every game is played by [_runGame], which
/// delegates the mode-specific pump to [ArenaRunner]
/// (`lib/src/ui/backend/arena_runner.dart`) and only owns screen concerns
/// (live snapshots, Elo, failure mapping):
///
/// * **Standard** games run a full [GameOrchestrator] (two AI seats)
///   driven by a sequential pump identical to the watch room's: bind the
///   roster config, one `requestAiTurn` with a caller-supplied provider
///   override, replay the UCI history onto a mirror [Position] (idempotent
///   sync), feed the fresh legal list back via `setPosition`, and report
///   engine terminals. Finished games flush buffered [PendingTurn]s to
///   [StatsLog], write per-agent W/L/D markers and land in [ReviewLog] for
///   the review screen.
/// * **Chaotic** games have no orchestrator (its position contract is
///   FEN-shaped): the pump runs [AgentRunner.runTurn] directly against a
///   [VariantBoard] JSON payload, validates against a pseudo-legal
///   attempt list, interprets every attempt through
///   [ChaoticRules.interpret] and adjudicates king captures with
///   [ChaoticRules.gameOver]. Definitive failures fall back to a seeded
///   attempt from the same list (explicitly marked, never attributed).
///   Finished chaotic games are recorded losslessly into
///   [VariantReviewLog] as [VariantGameRecord]s: initial
///   board, per-ply attempt/interpretation trail and outcome, replayable
///   from the review screen's "Chaotic replays" card. The FEN-shaped
///   [ReviewLog] is standard-only by design.
///
/// The grid renders one mini [Chessboard] per scheduled game (3/2/1
/// columns) with live squares, check/terminal highlights and status from
/// the scheduler refs; tapping any card opens the drill-down dialog, which
/// follows the running game through a screen-scoped ticker. Standings
/// compute points from the completed refs and Elo from an injectable
/// [EloService] (mode-keyed ladder, shared across tournaments of this app
/// session by default); ratings under the backend's minimum carry a
/// "provisional — N games" note, per the Elo docs.
///
/// Stop cancels pending pairings and stops the in-flight orchestrators
/// (chaos pumps exit between turns); dispose does the same best-effort and
/// each pump disposes its own orchestrator on exit, so no orchestrator is
/// ever disposed with a turn in flight.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../agent/agent_config.dart' as backend_cfg;
import '../../agent/agent_runner.dart';
import '../backend/arena_runner.dart';
import '../../arena/elo.dart';
import '../../arena/scheduler.dart';
import '../../arena/tournament.dart';
import '../../chess/position.dart';
import '../../game/clock.dart';
import '../../game/orchestrator.dart';
import '../../theme/board_theme.dart';
import '../../theme/piece_theme.dart';
import '../../theme/registry.dart';
import '../../variant/variant_board.dart';
import '../../variant/variant_replay.dart';
import 'variant_replay_screen.dart';
import '../backend/activity_mapper.dart';
import '../backend/agent_providers.dart';
import '../backend/board_mapper.dart';
import '../backend/telemetry_logs.dart';
import '../providers/backend_providers.dart';
import '../providers/orchestrator_adapter.dart';
import '../ui_models.dart';
import '../widgets/activity_panel.dart' show redactSecrets;
import '../widgets/boards.dart';
import '../widgets/chessboard.dart';

/// Refcounted change notifier so the drill-down dialog follows a live game.
///
/// The screen bumps it next to its own `setState`; [ListenableBuilder] in
/// the dialog then rebuilds from the mutable [_LiveGame] snapshot. Its
/// lifetime is tied to its listeners: [requestDispose] marks it for teardown
/// and it disposes itself as soon as the last dialog listener is removed (or
/// immediately when no dialog is open), so a screen instance cannot leak it
/// while an open dialog still survives the screen's own teardown.
class _ArenaTicker extends ChangeNotifier {
  int _refs = 0;
  bool _disposeRequested = false;
  bool _disposed = false;

  @override
  void addListener(VoidCallback listener) {
    if (_disposed) return;
    _refs++;
    super.addListener(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    if (_disposed) return;
    super.removeListener(listener);
    if (_refs > 0) _refs--;
    _maybeDispose();
  }

  /// Notifies dialog listeners (no-op once disposed).
  void bump() {
    if (!_disposed) notifyListeners();
  }

  /// Requests teardown; disposes now when unreferenced, else on the last
  /// [removeListener].
  void requestDispose() {
    _disposeRequested = true;
    _maybeDispose();
  }

  void _maybeDispose() {
    if (_disposeRequested && !_disposed && _refs <= 0) {
      _disposed = true;
      super.dispose();
    }
  }
}

/// Mutable per-game snapshot for the grid, standings and drill-down.
///
/// One instance per scheduled [TournamentGameRef]; every pump owns its
/// game's instance and mutates it between plies, so `setState` renders
/// without re-deriving from refs.
class _LiveGame {
  /// Creates a pending snapshot for [gameId].
  _LiveGame({
    required this.gameId,
    required this.label,
    required this.whiteAgentId,
    required this.blackAgentId,
    required this.whiteLabel,
    required this.blackLabel,
    required this.mode,
    required this.squares,
  });

  /// Scheduler game id (`<tournamentId>#game<N>`).
  final String gameId;

  /// Human label (`Game 3`, schedule order).
  final String label;

  /// Agent ids (stats/elo attribution) and display labels per seat.
  final String whiteAgentId;
  final String blackAgentId;
  final String whiteLabel;
  final String blackLabel;

  /// `'standard'` or `'chaotic'` (snapshot of the tournament config).
  final String mode;

  /// Current board for the mini/full [Chessboard] (`'e4' → 'wP'`).
  Map<String, String> squares;

  /// `pending` / `running` / `finished` / `cancelled` / `failed`.
  String status = 'pending';

  /// Score string once finished (`'1-0'`, `'0-1'`, `'1/2-1/2'`, `'draw'`).
  String? resultLabel;

  /// Terminal reason (or failure detail for `failed`).
  String reason = '';

  /// Game seed used for mock scripting + fallback picks.
  int seed = 0;

  /// Last-move trail (standard games: exact; chaotic: only standard-legal
  /// attempts, because an interpretation may move the piece elsewhere).
  String? lastFrom;
  String? lastTo;

  /// Check highlight (standard games only).
  String? inCheck;

  /// Checkmated king square (standard games only).
  String? terminalSquare;

  /// Played attempts in UCI order (chaotic plies are attempt UCIs).
  final List<String> ucis = <String>[];

  /// Move labels parallel to [ucis] (SAN for standard, UCI for chaotic).
  final List<String> sans = <String>[];

  /// FEN history parallel to [ucis] (+1, start first); standard only.
  final List<String> fens = <String>[];

  /// Agent phrases parallel to [ucis] (`null` for fallbacks/human moves).
  final List<String?> phrases = <String?>[];

  /// Fallback flags parallel to [ucis].
  final List<bool> fallbacks = <bool>[];

  /// Chaotic only: interpretation strategy id per ply (parallel to [ucis]).
  final List<String> interpretations = <String>[];

  /// Chaotic only: lossless replay records (parallel to [ucis]).
  final List<VariantPlyRecord> variantPlies = <VariantPlyRecord>[];

  /// Chaotic only: starting board for replay.
  VariantBoard? initialBoard;

  /// Chaotic only: wall-clock start.
  DateTime? startedAt;

  /// Live orchestrator for standard games, while the pump owns it.
  GameOrchestrator? orch;

  /// `ChangeNotifier` adapter over [orch] (pure-Dart core).
  ///
  /// Forwards state bumps to the screen ticker so the grid/dialog refresh;
  /// recreated with each game and disposed with the screen or supersession.
  OrchestratorListenable? orchListenable;
}

/// Human-readable status for one game, derived from the authoritative
/// scheduler ref plus the pump's snapshot.
String _gameStatusText(TournamentGameRef ref, _LiveGame live) {
  switch (ref.status) {
    case TournamentGameStatus.pending:
      return 'pending';
    case TournamentGameStatus.running:
      return 'running · ${live.ucis.length} plies';
    case TournamentGameStatus.completed:
      final label = live.resultLabel ?? 'finished';
      return live.reason.isEmpty ? label : '$label · ${live.reason}';
    case TournamentGameStatus.failed:
      return 'Failed';
    case TournamentGameStatus.cancelled:
      final label = live.resultLabel;
      if (live.status == 'finished' && label != null) {
        return live.reason.isEmpty ? label : '$label · ${live.reason}';
      }
      return 'cancelled';
  }
}

/// One standings row for the current tournament.
class _Standing {
  /// Creates a row for [agentId] with its session Elo on the ladder.
  _Standing({
    required this.agentId,
    required this.name,
    required this.elo,
    required this.eloGames,
    required this.provisional,
  });

  /// Agent id + display name.
  final String agentId;
  final String name;

  /// Session Elo rating for the tournament's mode ladder.
  final double elo;

  /// Ladder games played this session (confidence signal).
  final int eloGames;

  /// True when [eloGames] is below the Elo backend's minimum.
  final bool provisional;

  /// W/L/D accumulated from the current tournament's completed refs.
  int wins = 0;
  int losses = 0;
  int draws = 0;

  /// Points (win = 1, draw = ½).
  double get points => wins + draws * 0.5;

  /// Games counted in the points tally.
  int get played => wins + losses + draws;

  /// `'3W 1L 2D'` record label.
  String get record => '${wins}W ${losses}L ${draws}D';
}

/// Tournament arena: config, standings, mini-board grid, drill-down.
class ArenaScreen extends ConsumerStatefulWidget {
  /// Creates the arena screen.
  ///
  /// [elo] allows tests to inject a fresh [EloService] so tournament ratings
  /// do not leak across test boundaries via the session-static singleton.
  /// [chaosRunner] lets tests inject a deterministic runner for the chaotic
  /// game pump (forwarded to [ArenaRunner]).
  const ArenaScreen({super.key, this.elo, this.initialSeed, this.chaosRunner});

  /// Optional Elo ladders for the tournament. When absent the screen creates
  /// a fresh [EloService] internally.
  final EloService? elo;

  /// Seed for deterministic tournaments — replaces wall-clock randomness.
  final int? initialSeed;

  /// Chaos-turn runner override (test seam). When absent the arena runner
  /// uses its own shared stateless [AgentRunner].
  final AgentRunner? chaosRunner;

  @override
  ConsumerState<ArenaScreen> createState() => _ArenaScreenState();
}

class _ArenaScreenState extends ConsumerState<ArenaScreen> {
  /// Elo ladders for the tournament. Injected via [ArenaScreen.elo] when tests
  /// require isolation between test cases; otherwise a fresh service is created.
  late final EloService _elo;

  final _name = TextEditingController(text: 'Autumn Invitational');

  /// Rounds per pairing.
  int _rounds = 1;

  /// Games per pairing.
  int _gamesPerPairing = 2;
  int _clockMinutes = 0;

  /// Chaos-variant mutations enabled.
  bool _chaos = false;

  /// Parallel games (mapped to `TournamentConfig.maxConcurrentGames`).
  double _concurrency = 2;

  /// Selected agent ids.
  final Set<String> _selected = <String>{'demo-white', 'demo-black'};

  /// Live tournament state (`null` before the first start).
  TournamentState? _state;

  /// Running scheduler, while [_running].
  ArenaScheduler? _scheduler;

  /// Progress subscription of the current run.
  StreamSubscription<SchedulerProgress>? _progressSub;

  /// Whether a run is in progress (Stop pending until it settles).
  bool _running = false;

  /// Whether cancellation was requested (Stop or dispose).
  bool _cancelling = false;

  /// Set at the start of [dispose]; [_touch] drops bumps once torn down so
  /// a synchronous `orch.stop()` state bump during unmount never calls
  /// `setState` on a defunct element.
  bool _disposed = false;

  /// Completed/total games (mirrors [SchedulerProgress]).
  int _completed = 0;
  int _total = 0;

  /// Post-run notice (finished/cancelled summary + infra failures).
  String? _notice;

  /// Whether [_notice] reports a problem (drives its color); notices are
  /// success-neutral by default, not error-red.
  bool _noticeIsError = false;

  /// Memoized standings, invalidated when the completed-game count changes.
  List<_Standing>? _standingsCache;
  int _standingsCacheKey = -1;

  /// Agent id → catalog snapshot taken at Start, so games are immune to
  /// later catalog edits (the scheduler roster equivalent for UI labels).
  final Map<String, AgentConfig> _roster = <String, AgentConfig>{};

  /// Per-game snapshots keyed by scheduler game id.
  final Map<String, _LiveGame> _live = <String, _LiveGame>{};

  /// Dialog-follow notifier (see [_ArenaTicker]).
  final _ArenaTicker _ticker = _ArenaTicker();

  /// Wall-clock source (§10.3 seam); tests override via [clockProvider].
  late DateTime Function() _clock;

  /// Per-scope stats store (§13 telemetry isolation).
  late final StatsLog _statsLog;

  /// Per-scope review-game store (§13 telemetry isolation).
  late final ReviewLog _reviewLog;

  /// Per-scope variant-replay store (§13 telemetry isolation).
  late final VariantReviewLog _variantReviewLog;

  @override
  void initState() {
    _clock = ref.read(clockProvider);
    _elo = widget.elo ?? EloService();
    _statsLog = ref.read(statsLogProvider);
    _reviewLog = ref.read(reviewLogProvider);
    _variantReviewLog = ref.read(variantReviewLogProvider);
    super.initState();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelling = true;
    _scheduler?.cancel();
    unawaited(_progressSub?.cancel());
    for (final live in _live.values) {
      // Detach the UI listener BEFORE stopping the orchestrator: `stop()`
      // bumps state synchronously, and notifying `_touch` during unmount
      // calls `setState` on a defunct element (flutter/flutter#175041
      // crash window). Disposing first drops the state listener so the
      // stop bump never reaches the widget tree.
      live.orchListenable?.dispose();
      live.orchListenable = null;
      final orch = live.orch;
      if (orch != null && !isTerminalOrchestratorState(orch.state)) {
        orch.stop(reason: 'screen disposed');
      }
      // The pump disposes its own orchestrator on exit (and a late turn
      // must never hit a disposed notifier), so only stop here.
      live.orch = null;
    }
    _ticker.requestDispose();
    _name.dispose();
    super.dispose();
  }

  /// Re-renders the screen and any open drill-down dialog.
  void _touch() {
    if (_disposed) return;
    _ticker.bump();
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final agents = ref.watch(agentListProvider).agents;
    final boardTheme = ref.watch(
      themeRegistryProvider.select((r) => r.boardTheme),
    );
    final pieceTheme = ref.watch(
      themeRegistryProvider.select((r) => r.pieceTheme),
    );
    final state = _state;
    final config = _buildConfig(agents);
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final results = state == null
              ? null
              : LayoutBuilder(
                  builder: (context, region) {
                    final progress = _buildProgress(state);
                    final standings = _buildStandings(state);
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (region.maxWidth >= 1240)
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(flex: 2, child: progress),
                              const SizedBox(width: 12),
                              Expanded(flex: 3, child: standings),
                            ],
                          )
                        else ...[
                          progress,
                          const SizedBox(height: 12),
                          standings,
                        ],
                        const SizedBox(height: 12),
                        _buildGrid(state, boardTheme, pieceTheme),
                      ],
                    );
                  },
                );
          final sideBySide = results != null && constraints.maxWidth >= 1120;
          final preStartWide = results == null && constraints.maxWidth >= 960;
          return Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: results == null
                    ? (preStartWide ? 1160 : 720)
                    : 1440,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      'Tournament',
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (sideBySide)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(width: 420, child: config),
                        const SizedBox(width: 20),
                        Expanded(child: results),
                      ],
                    )
                  else if (preStartWide)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(width: 460, child: config),
                        const SizedBox(width: 20),
                        Expanded(child: _buildPreStartPreview(agents)),
                      ],
                    )
                  else ...[
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 720),
                        child: config,
                      ),
                    ),
                    if (results != null) ...[
                      const SizedBox(height: 12),
                      results,
                    ],
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// Tournament config form + start/stop.
  Widget _buildConfig(List<AgentConfig> agents) {
    final theme = Theme.of(context);
    final picked = agents.where((a) => _selected.contains(a.id)).length;
    final pairs = picked < 2 ? 0 : picked * (picked - 1) ~/ 2;
    final totalGames = pairs * _gamesPerPairing * _rounds;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('Tournament setup', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              picked < 2
                  ? 'Select at least two agents'
                  : '$picked agents selected',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final a in agents)
                  FilterChip(
                    label: Text(a.name),
                    selected: _selected.contains(a.id),
                    onSelected: _running
                        ? null
                        : (v) => setState(() {
                            if (v) {
                              _selected.add(a.id);
                            } else {
                              _selected.remove(a.id);
                            }
                          }),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            TextButton.icon(
              onPressed: () => Navigator.pushNamed(context, ArenaRoutes.agents),
              icon: const Icon(Icons.person_add_alt_1_outlined),
              label: const Text('Manage agents'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _name,
              enabled: !_running,
              decoration: const InputDecoration(
                labelText: 'Name',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                DropdownMenu<int>(
                  enabled: !_running,
                  label: const Text('Rounds'),
                  initialSelection: _rounds,
                  dropdownMenuEntries: const <DropdownMenuEntry<int>>[
                    DropdownMenuEntry(value: 1, label: '1'),
                    DropdownMenuEntry(value: 3, label: '3'),
                    DropdownMenuEntry(value: 5, label: '5'),
                  ],
                  onSelected: (v) => setState(() => _rounds = v ?? 1),
                ),
                DropdownMenu<int>(
                  enabled: !_running,
                  label: const Text('Games / pairing'),
                  initialSelection: _gamesPerPairing,
                  dropdownMenuEntries: const <DropdownMenuEntry<int>>[
                    DropdownMenuEntry(value: 1, label: '1'),
                    DropdownMenuEntry(value: 2, label: '2'),
                    DropdownMenuEntry(value: 4, label: '4'),
                  ],
                  onSelected: (v) => setState(() => _gamesPerPairing = v ?? 2),
                ),
                DropdownMenu<int>(
                  enabled: !_running,
                  label: const Text('Clock'),
                  initialSelection: _clockMinutes,
                  dropdownMenuEntries: const [
                    DropdownMenuEntry(value: 0, label: 'Untimed'),
                    DropdownMenuEntry(value: 5, label: '5 min per side'),
                    DropdownMenuEntry(value: 10, label: '10 min per side'),
                    DropdownMenuEntry(value: 30, label: '30 min per side'),
                  ],
                  onSelected: (value) =>
                      setState(() => _clockMinutes = value ?? 0),
                ),
                FilterChip(
                  label: const Text('Chaos variants'),
                  selected: _chaos,
                  onSelected: _running
                      ? null
                      : (v) => setState(() => _chaos = v),
                ),
              ],
            ),
            Row(
              children: <Widget>[
                const Text('Concurrency'),
                Expanded(
                  child: Slider(
                    value: _concurrency,
                    min: 1,
                    max: 8,
                    divisions: 7,
                    label: _concurrency.toStringAsFixed(0),
                    onChanged: _running
                        ? null
                        : (v) => setState(() => _concurrency = v),
                  ),
                ),
                Text(_concurrency.toStringAsFixed(0)),
              ],
            ),
            Text(
              '$totalGames ${totalGames == 1 ? 'game' : 'games'} scheduled',
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.icon(
                  onPressed: (picked < 2 || _running) ? null : _start,
                  icon: const Icon(Icons.play_arrow),
                  label: const Text('Start tournament'),
                ),
                if (_running)
                  TextButton.icon(
                    onPressed: _cancelling ? null : _cancel,
                    icon: const Icon(Icons.stop_outlined),
                    label: Text(_cancelling ? 'Cancelling…' : 'Stop'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Wide-screen pre-start preview card summarizing selected roster & format.
  Widget _buildPreStartPreview(List<AgentConfig> agents) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final pickedAgents = <AgentConfig>[
      for (final a in agents)
        if (_selected.contains(a.id)) a,
    ];
    final pairs = pickedAgents.length < 2
        ? 0
        : pickedAgents.length * (pickedAgents.length - 1) ~/ 2;
    final totalGames = pairs * _gamesPerPairing * _rounds;
    final clockLabel = _clockMinutes == 0
        ? 'Untimed'
        : '$_clockMinutes min / side';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    Icons.emoji_events_outlined,
                    color: colors.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        'Schedule preview',
                        style: theme.textTheme.titleMedium,
                      ),
                      Text(
                        _chaos
                            ? 'Round-robin · Chaos variants'
                            : 'Round-robin · Standard chess',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                StatChip(
                  label: 'Games',
                  value: '$totalGames',
                  icon: Icons.grid_view_rounded,
                ),
                StatChip(
                  label: 'Pairings',
                  value: '$pairs',
                  icon: Icons.compare_arrows,
                ),
                StatChip(
                  label: 'Clock',
                  value: clockLabel,
                  icon: Icons.timer_outlined,
                ),
                StatChip(
                  label: 'Workers',
                  value: '${_concurrency.round()}',
                  icon: Icons.bolt_outlined,
                ),
              ],
            ),
            const SizedBox(height: 16),
            const Divider(height: 1),
            const SizedBox(height: 14),
            Text(
              'Participants (${pickedAgents.length})',
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 8),
            if (pickedAgents.isEmpty)
              Text(
                'Pick at least two agents on the left to build the round-robin schedule.',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              )
            else
              for (final a in pickedAgents)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: colors.surfaceContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: <Widget>[
                        const Icon(Icons.smart_toy_outlined, size: 18),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            a.name,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          a.provider == 'stockfish' ? a.summary : a.model,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                ),
          ],
        ),
      ),
    );
  }

  /// Progress card: name, mode chip, completion bar, run notice.
  Widget _buildProgress(TournamentState state) {
    final theme = Theme.of(context);
    final config = state.config;
    final failures = state.games.where(
      (game) => game.status == TournamentGameStatus.failed,
    );
    final reasons = failures
        .map((game) => _live[game.gameId]?.reason)
        .whereType<String>()
        .where((reason) => reason.isNotEmpty)
        .toSet();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    config.name,
                    style: theme.textTheme.titleMedium,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Chip(
                  label: Text(
                    config.mode == 'chaotic' ? 'chaos variants' : 'standard',
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: _total == 0 ? 1.0 : _completed / _total,
            ),
            const SizedBox(height: 4),
            Text(
              _notice ?? '$_completed of $_total games processed',
              style: theme.textTheme.bodySmall?.copyWith(
                color: _noticeIsError
                    ? theme.colorScheme.error
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (reasons.length == 1)
              Text(
                redactSecrets(reasons.single),
                style: theme.textTheme.bodySmall,
              )
            else if (reasons.length > 1)
              Text(
                'Open a failed game for details.',
                style: theme.textTheme.bodySmall,
              ),
          ],
        ),
      ),
    );
  }

  /// Standings: points from completed refs + session Elo per mode ladder.
  Widget _buildStandings(TournamentState state) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final rows = _computeStandings(state);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              'Standings · ${state.config.mode} ladder',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 10),
            Table(
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              columnWidths: const <int, TableColumnWidth>{
                0: FlexColumnWidth(4),
                1: FlexColumnWidth(1.4),
                2: FlexColumnWidth(2),
                3: FlexColumnWidth(2.2),
              },
              children: <TableRow>[
                TableRow(
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: colors.outlineVariant),
                    ),
                  ),
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        'Agent',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        'Pts',
                        textAlign: TextAlign.right,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Text(
                        'W-L-D',
                        textAlign: TextAlign.right,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 6, left: 12),
                      child: Text(
                        'Rating',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                for (var i = 0; i < rows.length; i++)
                  TableRow(
                    decoration: i.isOdd
                        ? BoxDecoration(
                            color: colors.surfaceContainer.withValues(
                              alpha: 0.45,
                            ),
                          )
                        : null,
                    children: <Widget>[
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: 8,
                          horizontal: 4,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              '${i + 1}. ${rows[i].name}',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: i == 0
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                            Text(
                              '${rows[i].played} game(s) this run',
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                      Text(
                        '${rows[i].points.toStringAsFixed(1)} pts',
                        textAlign: TextAlign.right,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                      Text(
                        rows[i].record,
                        textAlign: TextAlign.right,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFeatures: const <FontFeature>[
                            FontFeature.tabularFigures(),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(left: 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              'Elo ${rows[i].elo.round()}',
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontFeatures: const <FontFeature>[
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            if (rows[i].provisional)
                              Text(
                                'provisional — ${rows[i].eloGames} games',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Responsive grid of mini boards (tap → drill-down dialog).
  Widget _buildGrid(
    TournamentState state,
    BoardTheme boardTheme,
    PieceTheme pieceTheme,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth.isFinite ? constraints.maxWidth : 800;
        final targetCols = (w / 320).floor().clamp(1, 4);
        return DebouncedBreakpoint<int>(
          target: targetCols,
          builder: (context, cols) {
            return GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: cols.clamp(1, targetCols),
                mainAxisSpacing: 12,
                crossAxisSpacing: 12,
                childAspectRatio: 0.92,
              ),
              itemCount: state.games.length,
              itemBuilder: (context, i) {
                final gameRef = state.games[i];
                final live = _live[gameRef.gameId];
                if (live == null) return const SizedBox.shrink();
                return Card(
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => _openDetail(gameRef, live),
                    child: Column(
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  '${live.label} · ${live.whiteLabel} vs '
                                  '${live.blackLabel}',
                                  style: Theme.of(context).textTheme.labelLarge,
                                  overflow: TextOverflow.ellipsis,
                                  maxLines: 1,
                                ),
                              ),
                              const SizedBox(width: 8),
                              Flexible(
                                child: Text(
                                  _gameStatusText(gameRef, live),
                                  style: Theme.of(context).textTheme.labelSmall
                                      ?.copyWith(
                                        color:
                                            gameRef.status ==
                                                TournamentGameStatus.failed
                                            ? Theme.of(context)
                                                  .colorScheme
                                                  .error
                                            : null,
                                      ),
                                  overflow: TextOverflow.ellipsis,
                                  maxLines: 1,
                                  textAlign: TextAlign.right,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                            child: Chessboard(
                              squares: live.squares,
                              boardTheme: boardTheme,
                              pieceTheme: pieceTheme,
                              lastFrom: live.lastFrom,
                              lastTo: live.lastTo,
                              inCheck: live.inCheck,
                              terminalSquare: live.terminalSquare,
                              interactive: false,
                              showCoordinates: false,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  /// Builds the tournament from the form and starts executing it.
  void _start() {
    // Guard against re-entry (button is disabled while running, but a
    // programmatic/second tap must not start two schedulers — `run()` throws
    // if the scheduler is already running).
    if (_running) return;
    final catalog = ref.read(agentListProvider);
    final picked = <AgentConfig>[
      for (final a in catalog.agents)
        if (_selected.contains(a.id)) a,
    ];
    if (picked.length < 2) return; // Button is disabled; double-guard.
    final pairs = picked.length * (picked.length - 1) ~/ 2;
    final mode = _chaos ? 'chaotic' : 'standard';
    final seed =
        widget.initialSeed ?? (_clock().millisecondsSinceEpoch & 0x7fffffff);
    final config = TournamentConfig(
      id: const Uuid().v4(),
      name: _name.text.trim().isEmpty ? 'Tournament' : _name.text.trim(),
      agentIds: <String>[for (final a in picked) a.id],
      games: pairs * _gamesPerPairing * _rounds,
      timeControlJson:
          (_clockMinutes == 0
                  ? const TimeControl.none()
                  : TimeControl(
                      type: TimeControlType.fixed,
                      initialMs: _clockMinutes * 60000,
                    ))
              .toJson(),
      mode: mode,
      maxConcurrentGames: _concurrency.round(),
      colorAlternation: true,
      seed: seed,
      failFast: false,
    );
    final state = ArenaScheduler.generateSchedule(config);

    unawaited(_progressSub?.cancel());
    _cancelling = false;
    _running = true;
    _notice = null;
    _noticeIsError = false;
    _completed = 0;
    _total = state.games.length;
    _state = state;
    _standingsCache = null;
    _roster
      ..clear()
      ..addEntries(<MapEntry<String, AgentConfig>>[
        for (final a in picked) MapEntry<String, AgentConfig>(a.id, a),
      ]);
    for (final live in _live.values) {
      live.orchListenable?.dispose();
      live.orchListenable = null;
    }
    _live.clear();
    final startSquares = squaresOf(Position.initial());
    for (var i = 0; i < state.games.length; i++) {
      final ref = state.games[i];
      _live[ref.gameId] = _LiveGame(
        gameId: ref.gameId,
        label: 'Game ${i + 1}',
        whiteAgentId: ref.whiteAgentId,
        blackAgentId: ref.blackAgentId,
        whiteLabel: _roster[ref.whiteAgentId]?.name ?? ref.whiteAgentId,
        blackLabel: _roster[ref.blackAgentId]?.name ?? ref.blackAgentId,
        mode: mode,
        squares: startSquares,
      );
    }

    final scheduler = ArenaScheduler(
      state: state,
      gameFactory: FunctionGameFactory(
        (pairing, gameSeed) => _runGame(state, pairing, gameSeed),
      ),
    );
    _progressSub = scheduler.progress.listen((progress) {
      if (!mounted) return;
      setState(() {
        _completed = progress.completed;
        _total = progress.total;
      });
    });
    _scheduler = scheduler;
    setState(() {});
    unawaited(() async {
      try {
        final finished = await scheduler.run();
        if (!mounted) return;
        final played = finished.games
            .where((g) => g.status == TournamentGameStatus.completed)
            .length;
        final failed = finished.games
            .where((g) => g.status == TournamentGameStatus.failed)
            .length;
        setState(() {
          _running = false;
          final failureNote = failed == 0 ? '' : ' · $failed failed';
          _noticeIsError = failed > 0;
          _notice = _cancelling
              ? 'Cancelled after $played/${finished.games.length} played '
                    'games.'
              : '$played of ${finished.games.length} games completed$failureNote';
        });
      } catch (error) {
        // A throwing run() must not leave the screen stuck on "running" with
        // an unhandled async error.
        if (!mounted) return;
        setState(() {
          _running = false;
          _cancelling = false;
          _noticeIsError = true;
          _notice = 'Tournament stopped. ${redactSecrets('$error')}';
        });
      }
    }());
  }

  /// Requests cancellation: scheduler stops dispatching, running standard
  /// orchestrators stop (late turns discard), chaos pumps see [_cancelling]
  /// between turns. Slot statuses are reconciled here and when the run
  /// future settles.
  void _cancel() {
    if (!_running || _cancelling) return;
    _cancelling = true;
    _scheduler?.cancel();
    final state = _state;
    if (state != null) {
      for (final ref in state.games) {
        if (ref.status == TournamentGameStatus.pending) {
          final live = _live[ref.gameId];
          if (live != null && live.status != 'finished') {
            live.status = 'cancelled';
          }
        }
      }
    }
    for (final live in _live.values) {
      final orch = live.orch;
      if (orch != null && !isTerminalOrchestratorState(orch.state)) {
        orch.stop(reason: 'stopped');
      }
    }
    setState(() {});
    _ticker.bump();
  }

  /// Opens the drill-down dialog for [live] (follows the live snapshot).
  void _openDetail(TournamentGameRef gameRef, _LiveGame live) {
    showDialog<void>(
      context: context,
      builder: (context) => _GameDetailDialog(
        live: live,
        gameRef: gameRef,
        ticker: _ticker,
        tournamentName: _state?.config.name ?? '',
      ),
    );
  }

  /// Computes standings rows: tournament points from completed refs, Elo
  /// from the session-static service for the tournament's mode ladder.
  ///
  /// Memoized on `(_completed, _total, mode)` so the per-ply `_touch()`
  /// rebuild does not re-aggregate every ref on each ply; the cache is
  /// dropped when a run starts (roster/mode change) and recomputed as the
  /// completed count advances.
  List<_Standing> _computeStandings(TournamentState state) {
    final key = Object.hash(_completed, _total, state.config.mode);
    final cached = _standingsCache;
    if (cached != null && _standingsCacheKey == key) return cached;
    final mode = state.config.mode;
    final byId = <String, _Standing>{};
    for (final agentId in state.config.agentIds) {
      byId[agentId] = _Standing(
        agentId: agentId,
        name: _roster[agentId]?.name ?? agentId,
        elo: _elo.ratingFor(agentId, mode),
        eloGames: _elo.gamesFor(agentId, mode),
        provisional: _elo.isProvisional(agentId, mode),
      );
    }
    for (final ref in state.games) {
      final result = ref.result;
      if (ref.status != TournamentGameStatus.completed || result == null) {
        continue;
      }
      final white = byId[ref.whiteAgentId];
      final black = byId[ref.blackAgentId];
      switch (result) {
        case TournamentGameResult.whiteWin:
          white?.wins++;
          black?.losses++;
        case TournamentGameResult.blackWin:
          black?.wins++;
          white?.losses++;
        case TournamentGameResult.draw:
          white?.draws++;
          black?.draws++;
      }
    }
    final rows = byId.values.toList()
      ..sort((a, b) {
        final byPoints = b.points.compareTo(a.points);
        if (byPoints != 0) return byPoints;
        final byElo = b.elo.compareTo(a.elo);
        if (byElo != 0) return byElo;
        return a.name.compareTo(b.name);
      });
    _standingsCache = rows;
    _standingsCacheKey = key;
    return rows;
  }

  /// Executes one scheduled game by delegating to [ArenaRunner].
  ///
  /// Owns only screen concerns: the [_LiveGame] snapshot the grid renders,
  /// cancellation guards, Elo updates and failure-isolation mapping into a
  /// [GameResultSummary]. The mode-specific pump plus stats/review writes
  /// live in [ArenaRunner] (`lib/src/ui/backend/arena_runner.dart`); [state.config]
  /// still decides standard vs chaotic so a re-run can never leak mode
  /// changes into games already dispatched. Any throw becomes that game's
  /// `infraFailure` only.
  Future<GameResultSummary> _runGame(
    TournamentState state,
    Pairing pairing,
    int seed,
  ) async {
    final live = _live[pairing.gameId];
    if (live == null) {
      return GameResultSummary(
        gameId: pairing.gameId,
        whiteAgentId: pairing.whiteAgentId,
        blackAgentId: pairing.blackAgentId,
        infraFailure: 'live snapshot missing for ${pairing.gameId}',
      );
    }
    if (_cancelling) {
      // Returning neither result nor failure marks the ref cancelled.
      return GameResultSummary(
        gameId: pairing.gameId,
        whiteAgentId: pairing.whiteAgentId,
        blackAgentId: pairing.blackAgentId,
      );
    }
    live.status = 'running';
    live.seed = seed;
    live.reason = '';
    _touch();
    final runner = ArenaRunner(
      log: _statsLog,
      reviews: _reviewLog,
      variantReviews: _variantReviewLog,
    );
    final backendAgents = <String, backend_cfg.AgentConfig>{
      for (final entry in _roster.entries)
        entry.key: toBackendAgent(entry.value),
    };
    var lastOutcome = '*';
    var lastReason = '';
    void onProgress(ArenaGameSnapshot snapshot) {
      // Stale guard: a restarted tournament owns a different snapshot
      // instance per game id; never paint a detached one.
      if (!identical(_live[pairing.gameId], live)) return;
      live.squares = Map<String, String>.of(snapshot.squares);
      live.lastFrom = snapshot.lastFrom;
      live.lastTo = snapshot.lastTo;
      live.inCheck = snapshot.inCheck;
      live.terminalSquare = snapshot.terminalSquare;
      live.ucis
        ..clear()
        ..addAll(snapshot.ucis);
      live.sans
        ..clear()
        ..addAll(snapshot.sans);
      live.fens
        ..clear()
        ..addAll(snapshot.fens);
      live.phrases
        ..clear()
        ..addAll(snapshot.phrases);
      live.fallbacks
        ..clear()
        ..addAll(snapshot.fallbacks);
      live.interpretations
        ..clear()
        ..addAll(snapshot.interpretations);
      live.variantPlies
        ..clear()
        ..addAll(snapshot.variantPlies);
      live.initialBoard = snapshot.initialBoard;
      live.startedAt = snapshot.startedAt;
      lastOutcome = snapshot.outcome;
      lastReason = snapshot.reason;
      _touch();
    }

    try {
      final turnFactory = ref.read(turnProviderFactoryProvider);
      final summary = state.config.mode == 'chaotic'
          ? await runner.runChaotic(
              config: state.config,
              pairing: pairing,
              agents: backendAgents,
              seed: seed,
              turnProviderFactory: turnFactory,
              chaosRunner: widget.chaosRunner,
              clock: _clock,
              isCancelled: () => _cancelling,
              onProgress: onProgress,
            )
          : await runner.runStandard(
              config: state.config,
              pairing: pairing,
              agents: backendAgents,
              seed: seed,
              turnProviderFactory: turnFactory,
              isCancelled: () => _cancelling,
              onProgress: onProgress,
              onOrchestrator: (GameOrchestrator? orch) {
                live.orchListenable?.dispose();
                live.orchListenable = null;
                live.orch = orch;
                if (orch != null) {
                  // Pure-Dart core: forward state bumps to the ticker so
                  // the grid/dialog refresh without touching the pump.
                  live.orchListenable = OrchestratorListenable(orch)
                    ..addListener(_touch);
                }
              },
            );
      if (summary.infraFailure != null) {
        live.status = 'failed';
        live.reason = summary.infraFailure!;
      } else if (summary.result != null) {
        live.status = 'finished';
        live.resultLabel = lastOutcome == '*' ? 'draw' : lastOutcome;
        live.reason = lastReason == 'maxMoves'
            ? '$arenaMoveLimit-move limit reached'
            : lastReason;
        final eloResult = _eloResult(summary.result);
        if (eloResult != null) {
          _elo.updateAfterGame(
            pairing.whiteAgentId,
            pairing.blackAgentId,
            eloResult,
            mode: state.config.mode,
          );
        }
      } else {
        live.status = 'cancelled';
        live.resultLabel = null;
        live.reason = lastReason;
      }
      _touch();
      return summary;
    } catch (e) {
      live.status = 'failed';
      live.reason = '$e';
      _touch();
      return GameResultSummary(
        gameId: pairing.gameId,
        whiteAgentId: pairing.whiteAgentId,
        blackAgentId: pairing.blackAgentId,
        infraFailure: '$e',
      );
    }
  }

  /// Elo result vocabulary for [TournamentGameResult] (`null` = no update).
  String? _eloResult(TournamentGameResult? result) {
    switch (result) {
      case TournamentGameResult.whiteWin:
        return 'white_win';
      case TournamentGameResult.blackWin:
        return 'black_win';
      case TournamentGameResult.draw:
        return 'draw';
      case null:
        return null;
    }
  }
}

/// Drill-down dialog: full board, move list, status; follows the game.
class _GameDetailDialog extends ConsumerWidget {
  /// Creates a detail dialog for [live].
  const _GameDetailDialog({
    required this.live,
    required this.gameRef,
    required this.ticker,
    required this.tournamentName,
  });

  /// Live snapshot to render.
  final _LiveGame live;

  /// Authoritative scheduler ref (status/result).
  final TournamentGameRef gameRef;

  /// Screen ticker so an open dialog follows a running game.
  final Listenable ticker;

  /// Tournament display name.
  final String tournamentName;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final boardTheme = ref.watch(
      themeRegistryProvider.select((r) => r.boardTheme),
    );
    final pieceTheme = ref.watch(
      themeRegistryProvider.select((r) => r.pieceTheme),
    );
    return ListenableBuilder(
      listenable: ticker,
      builder: (context, _) {
        final theme = Theme.of(context);
        final replay = ref.read(variantReviewLogProvider).byId(gameRef.gameId);
        return AlertDialog(
          title: Text(
            '${live.label} · ${live.whiteLabel} vs ${live.blackLabel}',
          ),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Chessboard(
                    squares: live.squares,
                    boardTheme: boardTheme,
                    pieceTheme: pieceTheme,
                    lastFrom: live.lastFrom,
                    lastTo: live.lastTo,
                    inCheck: live.inCheck,
                    terminalSquare: live.terminalSquare,
                    interactive: false,
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: <Widget>[
                      StatChip(
                        label: 'Status',
                        value: _gameStatusText(gameRef, live),
                      ),
                      StatChip(label: 'Mode', value: live.mode),
                    ],
                  ),
                  if (gameRef.status == TournamentGameStatus.failed &&
                      live.reason.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      redactSecrets(live.reason),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ],
                  if (live.mode == 'chaotic' &&
                      live.interpretations.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      'Last ply interpreted as: '
                      '${live.interpretations.last}',
                      style: theme.textTheme.labelSmall,
                    ),
                  ],
                  const SizedBox(height: 12),
                  MoveList(
                    moves: live.sans,
                    currentIndex: live.sans.length - 1,
                    errorPlies: <int>{
                      for (var i = 0; i < live.fallbacks.length; i++)
                        if (live.fallbacks[i]) i,
                    },
                    maxHeight: 240,
                  ),
                  const SizedBox(height: 8),
                  Text(tournamentName, style: theme.textTheme.labelSmall),
                ],
              ),
            ),
          ),
          actions: <Widget>[
            if (replay != null)
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => VariantReplayScreen(record: replay),
                    ),
                  );
                },
                child: const Text('Replay'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            ),
          ],
        );
      },
    );
  }
}
