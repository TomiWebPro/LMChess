import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../agent/agent_config.dart';
import '../../arena/scheduler.dart';
import '../../arena/tournament.dart';
import '../../chess/piece.dart';
import '../../chess/square.dart';
import '../../game/clock.dart';
import '../../llm/provider.dart';
import '../../theme/registry.dart';
import '../../variant/evaluator.dart';
import '../../variant/variant_board.dart';
import '../../variant/variant_replay.dart';
import '../backend/arena_runner.dart';
import '../providers/backend_providers.dart';
import '../widgets/activity_panel.dart' show redactSecrets;
import '../widgets/boards.dart';
import '../widgets/chessboard.dart';
import 'variant_replay_screen.dart';

/// Plays one game through the same Chaotic rules used in Arena.
class ChaoticGameScreen extends ConsumerStatefulWidget {
  const ChaoticGameScreen({
    super.key,
    required this.initialBoard,
    required this.white,
    required this.black,
    required this.humanSides,
    required this.timeControl,
    required this.showEvaluation,
    required this.seed,
  });

  final VariantBoard initialBoard;
  final AgentConfig white;
  final AgentConfig black;
  final Set<PieceColor> humanSides;
  final TimeControl timeControl;
  final bool showEvaluation;
  final int seed;

  @override
  ConsumerState<ChaoticGameScreen> createState() => _ChaoticGameScreenState();
}

class _ChaoticGameScreenState extends ConsumerState<ChaoticGameScreen> {
  final _cancellation = CancelToken();
  final _turnElapsed = Stopwatch();
  Completer<String?>? _humanMove;
  Timer? _clockTicker;
  ArenaGameSnapshot? _snapshot;
  VariantGameRecord? _record;
  String? _selected;
  String? _error;
  int _ply = 0;
  late PieceColor _turn = widget.initialBoard.sideToMove;
  late int _whiteMs = widget.timeControl.initialMs;
  late int _blackMs = widget.timeControl.initialMs;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_play());
    });
  }

  void _stop() {
    _cancellation.cancel();
    final pending = _humanMove;
    _humanMove = null;
    pending?.complete(null);
  }

  @override
  void dispose() {
    _stop();
    _clockTicker?.cancel();
    super.dispose();
  }

  Future<String?> _awaitHuman(VariantBoard board) {
    if (!mounted || _cancellation.isCancelled) return Future.value(null);
    final pending = Completer<String?>();
    setState(() => _humanMove = pending);
    return pending.future;
  }

  Future<void> _play() async {
    final reviews = ref.read(variantReviewLogProvider);
    final id = const Uuid().v4();
    if (widget.timeControl.type != TimeControlType.none) {
      _clockTicker = Timer.periodic(const Duration(milliseconds: 200), (_) {
        if (mounted) setState(() {});
      });
    }
    try {
      final result =
          await ArenaRunner(
            log: ref.read(statsLogProvider),
            reviews: ref.read(reviewLogProvider),
            variantReviews: reviews,
          ).runChaotic(
            config: TournamentConfig(
              id: id,
              name: 'Chaotic game',
              agentIds: [widget.white.id, widget.black.id],
              games: 1,
              mode: 'chaotic',
            ),
            pairing: Pairing(
              gameId: id,
              whiteAgentId: widget.white.id,
              blackAgentId: widget.black.id,
              roundIndex: 0,
            ),
            agents: {
              widget.white.id: widget.white,
              widget.black.id: widget.black,
            },
            seed: widget.seed,
            turnProviderFactory: ref.read(turnProviderFactoryProvider),
            startingBoard: widget.initialBoard,
            humanTurns: {
              for (final side in widget.humanSides) side: _awaitHuman,
            },
            cancellation: _cancellation,
            timeControl: widget.timeControl,
            maxPlies: 200,
            onTurn: (side, whiteMs, blackMs) {
              if (!mounted) return;
              setState(() {
                _turn = side;
                _whiteMs = whiteMs;
                _blackMs = blackMs;
                _turnElapsed
                  ..reset()
                  ..start();
              });
            },
            onProgress: (snapshot) {
              if (!mounted) return;
              setState(() {
                if (_ply == (_snapshot?.variantPlies.length ?? 0)) {
                  _ply = snapshot.variantPlies.length;
                }
                _snapshot = snapshot;
              });
            },
          );
      if (!mounted) return;
      setState(() {
        _record = reviews.byId(id);
        _error = result.infraFailure;
      });
    } catch (error) {
      if (mounted) setState(() => _error = redactSecrets('$error'));
    } finally {
      _clockTicker?.cancel();
      _turnElapsed.stop();
      _stop();
    }
  }

  void _submit(String from, String to) {
    final pending = _humanMove;
    if (pending == null || from == to) return;
    setState(() {
      _humanMove = null;
      _selected = null;
    });
    pending.complete('$from$to');
  }

  int? _seconds(PieceColor side) {
    if (widget.timeControl.type == TimeControlType.none) return null;
    final remaining = side.isWhite ? _whiteMs : _blackMs;
    final elapsed = side == _turn
        ? math.max(
            0,
            _turnElapsed.elapsedMilliseconds -
                (widget.timeControl.delayMs ?? 0),
          )
        : 0;
    return (math.max(0, remaining - elapsed) + 999) ~/ 1000;
  }

  @override
  Widget build(BuildContext context) {
    final plies = _snapshot?.variantPlies ?? const <VariantPlyRecord>[];
    final atLive = _ply == plies.length;
    final last = _ply == 0 ? null : plies[_ply - 1];
    final board = last?.boardAfter ?? widget.initialBoard;
    final interactive =
        atLive && _humanMove != null && !_cancellation.isCancelled;
    bool owns(String square) =>
        board.pieceAt(Square.fromName(square))?.color == _turn;
    final status = switch (_record?.outcome) {
      '1-0' => 'White wins',
      '0-1' => 'Black wins',
      '1/2-1/2' => 'Draw',
      _ when _record != null => 'Game ended',
      _ when _cancellation.isCancelled => 'Game stopped',
      _ => _turn.isWhite ? 'White to move' : 'Black to move',
    };
    Widget player(PieceColor side, AgentConfig agent) => PlayerCard(
      name: agent.name,
      isWhite: side.isWhite,
      isHuman: widget.humanSides.contains(side),
      clockSeconds: _seconds(side),
      isActive: atLive && !_cancellation.isCancelled && _turn == side,
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Chaotic game')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1320),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: BoardPanelLayout(
              panelLabel: 'Moves',
              panelWidth: 420,
              board: SingleChildScrollView(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: Column(
                      children: [
                        player(PieceColor.black, widget.black),
                        const SizedBox(height: 8),
                        Chessboard(
                          squares: {
                            for (final entry in board.squares.entries)
                              entry.key.name:
                                  '${entry.value.color.isWhite ? 'w' : 'b'}${entry.value.type.letter}',
                          },
                          selected: interactive ? _selected : null,
                          lastFrom: last?.wasLegal == true
                              ? last!.attempt.fromSquareName
                              : null,
                          lastTo: last?.wasLegal == true
                              ? last!.attempt.toSquareName
                              : null,
                          interactive: interactive,
                          canDragSquare: owns,
                          canDropOn: (from, to) => owns(from) && from != to,
                          onMoveAttempt: _submit,
                          onTapSquare: interactive
                              ? (square) {
                                  final from = _selected;
                                  if (from != null && from != square) {
                                    _submit(from, square);
                                  } else {
                                    setState(
                                      () => _selected = from == null && owns(square)
                                          ? square
                                          : null,
                                    );
                                  }
                                }
                              : null,
                          boardTheme: ref.watch(
                            themeRegistryProvider.select((r) => r.boardTheme),
                          ),
                          pieceTheme: ref.watch(
                            themeRegistryProvider.select((r) => r.pieceTheme),
                          ),
                        ),
                        const SizedBox(height: 8),
                        player(PieceColor.white, widget.white),
                      ],
                    ),
                  ),
                ),
              ),
              panel: Card(
                clipBehavior: Clip.antiAlias,
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Text(
                      _error ?? status,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    if (widget.showEvaluation)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: EvalBar(
                          score:
                              VariantEvaluator.score(board, PieceColor.white) / 100,
                        ),
                      ),
                    if (last != null && !last.wasLegal)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.auto_fix_high),
                        title: Text(last.selected.title),
                      ),
                    const SizedBox(height: 8),
                    MoveList(
                      moves: [for (final ply in plies) ply.attempt.uci],
                      currentIndex: _ply - 1,
                      errorPlies: {
                        for (final ply in plies)
                          if (ply.fallback) ply.ply,
                      },
                      onTapMove: (index) => setState(() => _ply = index + 1),
                    ),
                    if (!atLive)
                      TextButton(
                        onPressed: () => setState(() => _ply = plies.length),
                        child: const Text('Return to live position'),
                      ),
                    const SizedBox(height: 10),
                    if (_record case final record?)
                      FilledButton.icon(
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => VariantReplayScreen(record: record),
                          ),
                        ),
                        icon: const Icon(Icons.replay_outlined),
                        label: const Text('Review game'),
                      )
                    else if (!_cancellation.isCancelled)
                      TextButton.icon(
                        onPressed: () => setState(_stop),
                        icon: const Icon(Icons.stop_outlined),
                        label: const Text('Stop game'),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
