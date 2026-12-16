/// Small shared widgets used across play/watch/arena/review screens, plus
/// the responsive board+panel layout contract.
///
/// ## Responsive rule (applies everywhere a board meets a side panel)
///
/// * **Wide** (`width > 1100`): board and panel side-by-side in a [Row].
/// * **Medium** (`700–1100`): stacked with tabs — a [TabBar] switches between
///   the board and the panel in [BoardPanelLayout].
/// * **Narrow** (`< 700`): single scrollable column, board first. App-level
///   navigation additionally collapses into a drawer (see `AppShell`).
///
/// Use [layoutModeFor] / [ArenaBreakpoints] when a screen needs a custom
/// arrangement instead of [BoardPanelLayout].
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Width breakpoints for the board+panel responsive rule.
///
/// * [wide]: above this, board and panel sit side-by-side.
/// * [medium]: at or above this (and at most [wide]), stacked with tabs.
///   Below it, single column (+ app drawer for navigation).
class ArenaBreakpoints {
  /// Side-by-side threshold.
  static const double wide = 1100;

  /// Tabbed/stacked threshold.
  static const double medium = 700;
}

/// Responsive modes derived from [layoutModeFor].
enum ArenaLayoutMode {
  /// `width > 1100`: board + panel side-by-side.
  wide,

  /// `700 ≤ width ≤ 1100`: board/panel stacked behind tabs.
  medium,

  /// `width < 700`: single column; navigation moves to a drawer.
  narrow,
}

/// Maps a layout width to its [ArenaLayoutMode].
ArenaLayoutMode layoutModeFor(double width) {
  if (width > ArenaBreakpoints.wide) return ArenaLayoutMode.wide;
  if (width >= ArenaBreakpoints.medium) return ArenaLayoutMode.medium;
  return ArenaLayoutMode.narrow;
}

/// Debounces a breakpoint-derived value across live window-resize drags.
///
/// A Windows resize drag fires [LayoutBuilder] rebuilds dozens of times per
/// second. Adopting every intermediate value immediately tears down and
/// re-inflates large semantics subtrees (board <-> tabs <-> column) once per
/// frame, which is exactly the reparent storm that corrupts the engine-side
/// AXTree on Windows.
///
/// This holder keeps serving [stable] until [target] stays unchanged for
/// [settle], so a drag produces size-only updates (same nodes, new rects -
/// safe) and at most one structural switch after the user releases. The
/// pending switch is cancelled if the width drifts back before [settle].
class DebouncedBreakpoint<T> extends StatefulWidget {
  /// Creates a debounced breakpoint holder.
  const DebouncedBreakpoint({
    super.key,
    required this.target,
    required this.builder,
    this.settle = const Duration(milliseconds: 250),
  });

  /// Value derived from the current width (e.g. `layoutModeFor(width)`).
  final T target;

  /// Builds with the debounced (stable) value.
  final Widget Function(BuildContext context, T stable) builder;

  /// How long [target] must hold before it becomes [stable].
  final Duration settle;

  @override
  State<DebouncedBreakpoint<T>> createState() => _DebouncedBreakpointState<T>();
}

class _DebouncedBreakpointState<T> extends State<DebouncedBreakpoint<T>> {
  late T _stable;
  Timer? _timer;
  bool _initialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _stable = widget.target;
      _initialized = true;
    }
  }

  @override
  void didUpdateWidget(covariant DebouncedBreakpoint<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_initialized) {
      _stable = widget.target;
      _initialized = true;
      return;
    }
    if (widget.target == _stable) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    if (widget.target == oldWidget.target) return;
    _timer?.cancel();
    _timer = Timer(widget.settle, () {
      if (!mounted) return;
      if (widget.target != _stable) setState(() => _stable = widget.target);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _stable);
}

/// Formats a clock value in seconds as `m:ss` (or `h:mm:ss` past one hour).
String formatClock(int totalSeconds) {
  final s = math.max(0, totalSeconds);
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = s % 60;
  if (h > 0) {
    return '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }
  return '$m:${sec.toString().padLeft(2, '0')}';
}

/// Responsive board + side-panel scaffold used by play/watch screens.
///
/// * wide → `Row(board flex 3, panel 400px)`;
/// * medium → tabs switching board ↔ panel;
/// * narrow → scrollable column (board, then panel).
class BoardPanelLayout extends StatelessWidget {
  /// Creates a responsive board/panel layout.
  const BoardPanelLayout({
    super.key,
    required this.board,
    required this.panel,
    this.boardLabel = 'Board',
    this.panelLabel = 'Panel',
    this.panelWidth = 400,
  });

  /// The board widget (usually [Chessboard]).
  final Widget board;

  /// The side-panel widget (activity tabs, history, ...).
  final Widget panel;

  /// Tab label for the board in medium mode.
  final String boardLabel;

  /// Tab label for the panel in medium mode.
  final String panelLabel;

  /// Fixed panel width in wide mode.
  final double panelWidth;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final mode = layoutModeFor(
          constraints.maxWidth.isFinite ? constraints.maxWidth : 800,
        );
        switch (mode) {
          case ArenaLayoutMode.wide:
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(flex: 3, child: board),
                const SizedBox(width: 16),
                SizedBox(width: panelWidth, child: panel),
              ],
            );
          case ArenaLayoutMode.medium:
            return DefaultTabController(
              length: 2,
              child: Column(
                children: <Widget>[
                  TabBar(
                    tabs: <Widget>[
                      Tab(text: boardLabel),
                      Tab(text: panelLabel),
                    ],
                  ),
                  Expanded(
                    child: TabBarView(
                      children: <Widget>[
                        SingleChildScrollView(child: board),
                        panel,
                      ],
                    ),
                  ),
                ],
              ),
            );
          case ArenaLayoutMode.narrow:
            // Narrow screens stack board over panel. The panel gets a
            // BOUNDED slice of the height (panels commonly contain
            // Expanded/TabBarView content, which cannot live inside an
            // unbounded scroll view); the board scrolls if it overflows
            // its share instead.
            return Column(
              children: <Widget>[
                Flexible(flex: 3, child: SingleChildScrollView(child: board)),
                const SizedBox(height: 12),
                Flexible(flex: 4, child: panel),
              ],
            );
        }
      },
    );
  }
}

/// Player identity + config + clock card.
///
/// Shows a human/bot avatar, display [name], one-line config [subtitle]
/// (e.g. `gpt-4 · t=0.7`), and a [clockSeconds] countdown. The active side's
/// card gets an accent border via [isActive].
class PlayerCard extends StatelessWidget {
  /// Height of a player row alongside the board.
  static const double height = 54;

  /// Creates a player card.
  const PlayerCard({
    super.key,
    required this.name,
    this.subtitle = '',
    this.clockSeconds,
    this.isActive = false,
    this.isHuman = false,
    this.isWhite = true,
    this.onTap,
  });

  /// Display name (agent id or "You").
  final String name;

  /// One-line config summary (`model · params`).
  final String subtitle;

  /// Remaining clock in seconds; `null` hides the clock.
  final int? clockSeconds;

  /// Whether this side is to move (accent border + clock emphasis).
  final bool isActive;

  /// Avatar style: person for humans, robot for agents.
  final bool isHuman;

  /// Shows a white/black pip for side identity.
  final bool isWhite;

  /// Tap to swap White/Black seats. `null` disables.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final lowClock = isActive && clockSeconds != null && clockSeconds! <= 20;
    final clockBg = !isActive
        ? colors.surfaceContainerHighest
        : lowClock
        ? colors.error
        : colors.primary;
    final clockFg = !isActive
        ? colors.onSurfaceVariant
        : lowClock
        ? colors.onError
        : colors.onPrimary;
    final card = SizedBox(
      height: height,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isActive ? colors.primary : colors.outlineVariant,
            width: isActive ? 1.5 : 1,
          ),
          color: isActive
              ? colors.primaryContainer.withValues(alpha: 0.42)
              : colors.surfaceContainerLow,
        ),
        child: Row(
          children: <Widget>[
            CircleAvatar(
              radius: 16,
              backgroundColor: isActive
                  ? colors.primary.withValues(alpha: 0.16)
                  : colors.surfaceContainerHighest,
              foregroundColor: isActive
                  ? colors.primary
                  : colors.onSurfaceVariant,
              child: Icon(
                isHuman ? Icons.person : Icons.smart_toy_outlined,
                size: 17,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Container(
                        width: 11,
                        height: 11,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(3),
                          color: isWhite
                              ? const Color(0xFFFDFCFB)
                              : const Color(0xFF1F1D24),
                          border: Border.all(
                            color: isWhite
                                ? colors.outline
                                : colors.outlineVariant,
                          ),
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          name,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  if (subtitle.isNotEmpty)
                    Text(
                      subtitle,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
            if (clockSeconds != null) ...<Widget>[
              const SizedBox(width: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 74),
                child: ExcludeSemantics(
                  // The countdown repaints (and would re-announce) on every
                  // second while a timed game runs. A 1 Hz live text node
                  // spams screen readers and churns the semantics tree on
                  // every tick, which widens the Windows
                  // accessibility-bridge crash window
                  // (flutter/flutter#175041: the bridge fatally mishandles
                  // updates that race node churn). The clock is decorative
                  // — the mover, position, and result are all announced
                  // through stable nodes — so it stays purely visual.
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: clockBg,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      formatClock(clockSeconds!),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                        color: clockFg,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
    if (onTap == null) return card;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Tooltip(message: 'Tap to swap seats', child: card),
    );
  }
}

/// SAN move list with quality/error icons and tap-to-seek.
///
/// [moves] are SAN plies (`['e4', 'e5', 'Nf3', …]`); [currentIndex] is the
/// viewed ply (`-1` = start). [qualityMarks] maps ply → mark (`'!!'`, `'!'`,
/// `'!?'`, `'?'`, `'??'`) and [errorPlies] flags engine/illegal-move plies.
/// Tapping a move calls [onTapMove] with its ply index.
class MoveList extends StatelessWidget {
  /// Creates a move list.
  const MoveList({
    super.key,
    required this.moves,
    this.currentIndex = -1,
    this.qualityMarks = const <int, String>{},
    this.errorPlies = const <int>{},
    this.onTapMove,
    this.maxHeight = 220,
  });

  /// SAN plies in order.
  final List<String> moves;

  /// Viewed ply index; `-1` means the initial position.
  final int currentIndex;

  /// Optional quality marks per ply.
  final Map<int, String> qualityMarks;

  /// Plies flagged with errors (illegal attempt, engine fault, ...).
  final Set<int> errorPlies;

  /// Tap-to-seek callback with the tapped ply index.
  final ValueChanged<int>? onTapMove;

  /// Scroll viewport cap so the list never pushes panels off-screen.
  final double maxHeight;

  @override
  Widget build(BuildContext context) {
    if (moves.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Text(
          'No moves yet.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    }
    final rows = (moves.length / 2).ceil();
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: ListView.builder(
        shrinkWrap: true,
        itemCount: rows,
        itemBuilder: (context, row) {
          final white = row * 2;
          final black = white + 1;
          return Container(
            color: row.isEven
                ? Colors.transparent
                : Theme.of(context).colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.35),
            child: Row(
              children: <Widget>[
                SizedBox(
                  width: 40,
                  child: Text(
                    '${row + 1}.',
                    textAlign: TextAlign.right,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                Expanded(child: _moveCell(context, white)),
                Expanded(
                  child: black < moves.length
                      ? _moveCell(context, black)
                      : const SizedBox(),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// One clickable ply cell with quality/error adornments.
  Widget _moveCell(BuildContext context, int ply) {
    final theme = Theme.of(context);
    final isCurrent = ply == currentIndex;
    final mark = qualityMarks[ply];
    final isError = errorPlies.contains(ply);
    return InkWell(
      onTap: onTapMove == null ? null : () => onTapMove!(ply),
      child: Container(
        // Interactive target at/above the 48px minimum touch size.
        constraints: const BoxConstraints(minHeight: 48),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        decoration: BoxDecoration(
          color: isCurrent ? theme.colorScheme.primaryContainer : null,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Flexible(
              child: Text(
                moves[ply],
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: isCurrent ? FontWeight.w700 : FontWeight.w500,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            // Marks are text (not icon-only) so meaning survives without
            // relying on color alone.
            if (mark != null) ...<Widget>[
              const SizedBox(width: 4),
              Semantics(
                container: true,
                excludeSemantics: true,
                label: 'move quality $mark',
                child: Text(
                  mark,
                  style: theme.textTheme.labelSmall?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: qualityColorFor(mark, brightness: theme.brightness),
                  ),
                ),
              ),
            ],
            if (isError) ...<Widget>[
              const SizedBox(width: 4),
              Semantics(
                container: true,
                excludeSemantics: true,
                label: 'Fallback move',
                child: Tooltip(
                  message: 'Fallback move',
                  child: Text(
                    '⚠',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Icon for a move-quality mark (`'!!'`, `'!'`, `'!?'`, `'?'`, `'??'`).
IconData qualityIconFor(String mark) {
  return switch (mark) {
    '!!' => Icons.star,
    '!' => Icons.check_circle_outline,
    '!?' => Icons.lightbulb_outline,
    '?' => Icons.warning_amber_outlined,
    '??' => Icons.cancel_outlined,
    _ => Icons.circle_outlined,
  };
}

/// Color for a move-quality mark.
///
/// [brightness] selects a light- or dark-theme-appropriate shade so the mark
/// keeps contrast on both `colorScheme` surfaces (dark themes get lighter
/// tints). Defaults to the light palette for callers without a `ThemeData`.
Color qualityColorFor(String mark, {Brightness brightness = Brightness.light}) {
  final dark = brightness == Brightness.dark;
  return switch (mark) {
    '!!' => dark ? const Color(0xFFFFCA28) : const Color(0xFFB8860B),
    '!' => dark ? const Color(0xFF81C784) : const Color(0xFF2E7D32),
    '!?' => dark ? const Color(0xFF64B5F6) : const Color(0xFF1565C0),
    '?' => dark ? const Color(0xFFFFB74D) : const Color(0xFFE65100),
    '??' => dark ? const Color(0xFFEF9A9A) : const Color(0xFFC62828),
    _ => dark ? const Color(0xFFBDBDBD) : const Color(0xFF616161),
  };
}

/// White-relative evaluation bar.
///
/// [score] is pawns from White's perspective (positive favors White); it is
/// mapped through a logistic curve so `+2` already reads as decisive.
/// [isHeuristic] overlays a `heuristic` watermark reminding viewers this is
/// a rules-based estimate, not engine search.
class EvalBar extends StatelessWidget {
  /// Creates an eval bar.
  const EvalBar({
    super.key,
    required this.score,
    this.isHeuristic = true,
    this.height = 22,
    this.direction = Axis.horizontal,
    this.width = 24,
  });

  /// White-relative score in pawns.
  final double score;

  /// Whether the score is a heuristic estimate (shows the watermark).
  final bool isHeuristic;

  /// Bar height when [direction] is [Axis.horizontal].
  final double height;

  /// Orientation: horizontal (stacked/panel) or vertical (beside chessboard).
  final Axis direction;

  /// Bar width when [direction] is [Axis.vertical].
  final double width;

  /// Logistic mapping from pawn score to white fraction (0..1).
  static double fractionFor(double pawns) {
    final f = 1 / (1 + math.pow(10, -pawns / 4));
    return f.clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fraction = fractionFor(score);
    final label = score >= 0
        ? '+${score.toStringAsFixed(1)}'
        : score.toStringAsFixed(1);
    if (direction == Axis.vertical) {
      final whiteAhead = score >= 0;
      return Tooltip(
        message: isHeuristic
            ? 'Eval $label (White-relative, heuristic)'
            : 'Eval $label (White-relative)',
        child: Container(
          width: width,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: theme.colorScheme.outlineVariant),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              const ColoredBox(color: Color(0xFF2B2B2E)),
              FractionallySizedBox(
                alignment: Alignment.bottomCenter,
                heightFactor: fraction,
                child: const ColoredBox(color: Color(0xFFF5F5F5)),
              ),
              Center(
                child: Container(
                  height: 1.5,
                  color: theme.colorScheme.outline.withValues(alpha: 0.45),
                ),
              ),
              Align(
                alignment: whiteAhead
                    ? Alignment.bottomCenter
                    : Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        fontFeatures: const <FontFeature>[
                          FontFeature.tabularFigures(),
                        ],
                        color: whiteAhead
                            ? const Color(0xFF1F1D24)
                            : const Color(0xFFF5F5F5),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          height: height,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            // Outline keeps the black/white bar (semantic chess-side tones)
            // visible against dark surfaces too.
            border: Border.all(color: theme.colorScheme.outline),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              Container(color: const Color(0xFF2B2B2E)),
              FractionallySizedBox(
                alignment: Alignment.centerLeft,
                widthFactor: fraction,
                child: Container(color: const Color(0xFFF5F5F5)),
              ),
              Center(
                child: Container(width: 2, color: theme.colorScheme.error),
              ),
              if (isHeuristic)
                Center(
                  child: Text(
                    'heuristic',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 2),
        Text('Eval $label (White-relative)', style: theme.textTheme.labelSmall),
      ],
    );
  }
}

/// One-line `label: value` statistic chip with an optional icon.
class StatChip extends StatelessWidget {
  /// Creates a stat chip.
  const StatChip({
    super.key,
    required this.label,
    required this.value,
    this.icon,
    this.color,
  });

  /// Chip label (`'Accuracy'`).
  final String label;

  /// Chip value (`'92%'`).
  final String value;

  /// Optional leading icon.
  final IconData? icon;

  /// Optional icon/accent color.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Chip(
      avatar: icon == null
          ? null
          : Icon(icon, size: 16, color: color ?? theme.colorScheme.primary),
      label: Text('$label: $value'),
      visualDensity: VisualDensity.compact,
    );
  }
}
