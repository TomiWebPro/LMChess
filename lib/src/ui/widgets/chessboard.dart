/// [Chessboard]: the custom 8×8 board widget for standard and variant games.
///
/// Rendering strategy: a `LayoutBuilder`-driven square area (responsive —
/// it fills the tighter bounded dimension, with a 320px fallback when
/// neither dimension is bounded) containing 64
/// absolutely-positioned cells. Each cell is a `GestureDetector` + layered
/// `Container`s for the square color, state overlays, legal-move hints,
/// coordinate labels, variant badges and the piece glyph.
///
/// Snapshot changes without a move transition appear in the next frame.
///
/// Drag and drop (§15.1) is additive to the click-click tap path. A mouse
/// press on a draggable square lifts the piece immediately. Touch uses a
/// short movement threshold to distinguish taps from drags. Lifting selects
/// the piece through [onTapSquare], highlights the hovered square, and on
/// drop over a legal
/// square calls [onMoveAttempt] — or, when that callback is absent, taps the
/// destination through [onTapSquare]. The 64 per-square semantics nodes are
/// untouched: the drag layer is `IgnorePointer` + `ExcludeSemantics`, so
/// screen readers keep the same tap actions. Escape, a secondary-button
/// press, or releasing outside the board cancels the drag without a move.
///
/// Move animation (§15.2) is an explicit from→to motion layer driven by a
/// [BoardMove] passed through the [Chessboard.motion] parameter: when the
/// [squares] snapshot changes alongside a new transition, the moving piece
/// (plus a castling rook) slides from the origin to the destination over
/// ~160 ms (ease-out) in a separate `IgnorePointer` + `ExcludeSemantics`
/// overlay above the 64 stable square nodes. Captures fade the captured
/// glyph on its square, en passant fades it beside the destination, and
/// promotions swap the piece at the end of the slide. Interrupting a flight
/// retargets from the current visual position instead of jumping, and
/// reduced-motion builds (`MediaQuery.disableAnimations`) snap instead of
/// animating. Only the overlay layer rebuilds per frame — the 64 cells stay
/// static behind a `RepaintBoundary`.
///
/// Highlight precedence (first match wins): `inCheck` → `terminalSquare` →
/// [selected] → `lastFrom` → `lastTo`. Selection (blue family) is therefore
/// never confused with the last-move trail (amber family) or check (red),
/// matching the [BoardTheme] accessibility contract.
///
/// Cell value encoding: each entry of [squares] is either
///
/// * a single Unicode glyph (`♚`…`♟` for black, `♔`…`♙` for white), or
/// * a two-character code `'wK'…'bP'` (side + `KQRBNP` letter), e.g. from
///   [Piece.code].
///
/// Variant boards reuse the same 8×8 geometry; chaotic mutations surface via
/// [variantBadges] (square → short label such as `❄` frozen or `💣` volatile),
/// rendered as corner chips so they never collide with glyphs.
library;

import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../chess/move.dart';
import '../../chess/piece.dart';
import '../../theme/board_theme.dart';
import '../../theme/piece_theme.dart';
import 'board_motion.dart';
import 'chess_piece_painter.dart';

/// The 64 glyphs the board recognizes, mapping glyph → (glyph, isWhite).
///
/// Both outline (`♔`…`♙`) and filled (`♚`…`♟`) blocks are accepted; filled
/// glyphs always mean black, outline glyphs always mean white.
const Map<String, bool> _glyphSides = <String, bool>{
  '♚': false,
  '♛': false,
  '♜': false,
  '♝': false,
  '♞': false,
  '♟': false,
  '♔': true,
  '♕': true,
  '♖': true,
  '♗': true,
  '♘': true,
  '♙': true,
};

/// Parsed content of one board cell: the glyph to draw and its side.
class CellPiece {
  /// Creates a parsed cell value.
  const CellPiece({required this.glyph, required this.isWhite});

  /// Glyph to render (normalized to the filled variant for consistency).
  final String glyph;

  /// `true` for white pieces.
  final bool isWhite;

  PieceType get type => switch (glyph) {
    '♚' || '♔' => PieceType.king,
    '♛' || '♕' => PieceType.queen,
    '♜' || '♖' => PieceType.rook,
    '♝' || '♗' => PieceType.bishop,
    '♞' || '♘' => PieceType.knight,
    _ => PieceType.pawn,
  };

  /// Parses a raw [Chessboard.squares] value.
  ///
  /// Accepts single glyphs (side inferred from the Unicode block) and
  /// two-character codes (`'wK'`, `'bP'`, ...). Returns `null` for empty or
  /// unrecognized input, which the board renders as an empty square.
  static CellPiece? parse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    if (raw.length == 1) {
      final side = _glyphSides[raw];
      if (side == null) return null;
      return CellPiece(glyph: raw, isWhite: side);
    }
    if (raw.length == 2) {
      final sideChar = raw[0].toLowerCase();
      final type = PieceTypeX.fromLetter(raw[1]);
      if ((sideChar != 'w' && sideChar != 'b') || type == null) return null;
      return CellPiece(
        glyph: PieceTheme.glyphFor(type),
        isWhite: sideChar == 'w',
      );
    }
    return null;
  }
}

/// One queued premove to visualize on the board (§15.4 ghost layer).
///
/// The ghost shows the piece at [from] translucent and a numbered marker at
/// [to]; [promotion] (a lowercase letter such as `'q'`) is appended to the
/// marker as the premove's promotion indicator.
class BoardPremove {
  /// Creates a premove visual.
  const BoardPremove({required this.from, required this.to, this.promotion});

  /// Origin square (`'d2'`).
  final String from;

  /// Destination square (`'d4'`).
  final String to;

  /// Lowercase promotion letter, or `null` for a plain move.
  final String? promotion;

  @override
  bool operator ==(Object other) =>
      other is BoardPremove &&
      other.from == from &&
      other.to == to &&
      other.promotion == promotion;

  @override
  int get hashCode => Object.hash(from, to, promotion);
}

/// Interactive chessboard for 8×8 standard and variant games.
///
/// See the library docs above for rendering, animation, highlight
/// precedence, drag-and-drop, and the [squares] encoding contract.
class Chessboard extends StatefulWidget {
  /// Creates a chessboard.
  const Chessboard({
    super.key,
    required this.squares,
    this.orientationWhite = true,
    this.selected,
    this.lastFrom,
    this.lastTo,
    this.legalTargets = const <String>[],
    this.inCheck,
    this.terminalSquare,
    this.onTapSquare,
    this.onMoveAttempt,
    this.canDropOn,
    this.canDragSquare,
    this.motion,
    this.premoves = const <BoardPremove>[],
    this.onRightClick,
    required this.boardTheme,
    required this.pieceTheme,
    this.variantBadges = const <String, String>{},
    this.interactive = true,
    this.showCoordinates = true,
  });

  /// Square → raw piece value (glyph or two-char code). Missing keys and
  /// unparseable values render as empty squares.
  final Map<String, String> squares;

  /// `true` shows White at the bottom; `false` flips to Black's view.
  final bool orientationWhite;

  /// Currently selected square (selection/blue highlight), if any.
  final String? selected;

  /// Origin square of the last move (amber trail, weaker end).
  final String? lastFrom;

  /// Destination square of the last move (amber trail, stronger end).
  final String? lastTo;

  /// Legal destinations for the selected piece: dots on empty squares,
  /// capture rings on occupied ones.
  final List<String> legalTargets;

  /// King square to mark as in check (red overlay). Takes precedence over
  /// selection and last-move highlights.
  final String? inCheck;

  /// Square marking a terminal state (checkmate/stalemate king square,
  /// purple overlay). Extension prop beyond the base spec; `null` disables.
  final String? terminalSquare;

  /// Called with the tapped square name (`'e4'`). `null` disables taps
  /// (same as [interactive] `false`); used for mini/preview boards.
  final ValueChanged<String>? onTapSquare;

  /// Called when a drag ends on a legal destination: `(from, to)`.
  ///
  /// Only fires when [canDropOn] or [legalTargets] permits the drop. When `null`,
  /// the board falls back to [onTapSquare] on the destination so hosts that
  /// already implement click-click moves get drag support for free.
  final void Function(String from, String to)? onMoveAttempt;

  /// Optional synchronous check of the host's current selection and targets.
  ///
  /// Pointer-up can arrive before an updated [legalTargets] list is rendered.
  final bool Function(String from, String to)? canDropOn;

  /// Optional filter deciding which squares may start a drag.
  ///
  /// Drag is additive to the tap path, so the board does not know which side
  /// the human controls. Hosts pass a predicate (for example “white piece
  /// only”); `null` treats every occupied square as draggable.
  final bool Function(String square)? canDragSquare;

  /// Optional from→to transition to animate on the next [squares] change
  /// (§15.2 motion layer).
  ///
  /// When non-null and the snapshot changes, the board slides the moving
  /// piece over ~160 ms in an `IgnorePointer` + `ExcludeSemantics` overlay;
  /// see the library docs for capture/en-passant/castle/promotion handling.
  /// `null` keeps the board a static snapshot renderer (Arena mini-boards,
  /// settings previews). Hosts pass `null` while seeking so scrubbed
  /// snapshots snap instead of animating stale moves.
  final BoardMove? motion;

  /// Queued premoves to show as translucent ghost pieces + numbered
  /// destination markers (§15.4). Ghosts are purely visual —
  /// `IgnorePointer` + `ExcludeSemantics` — so neither hit testing nor the
  /// 64 square semantics nodes change while premoves are queued.
  final List<BoardPremove> premoves;

  /// Optional secondary-button (right-click) handler, invoked when a
  /// secondary pointer goes down while no drag is in flight (during a drag,
  /// right-click still cancels the drag). Hosts use this to cancel the last
  /// premove; `null` disables the callback.
  final VoidCallback? onRightClick;

  /// Board colors and overlay tints.
  final BoardTheme boardTheme;

  /// Piece glyph colors.
  final PieceTheme pieceTheme;

  /// Variant mutation badges: square → short label (`❄`, `💣`, ...).
  final Map<String, String> variantBadges;

  /// Master tap switch; `false` renders a non-interactive board.
  final bool interactive;

  /// Whether to draw file/rank coordinate labels on the rim squares.
  final bool showCoordinates;

  @override
  State<Chessboard> createState() => _ChessboardState();
}

class _ChessboardState extends State<Chessboard> with TickerProviderStateMixin {
  final FocusNode _focusNode = FocusNode(debugLabel: 'chessboard-drag');

  /// Origin square of the in-flight drag, or `null` when not dragging.
  String? _dragFrom;

  /// Pointer position in board-local coordinates while dragging.
  final _dragPointer = ValueNotifier<Offset?>(null);

  /// Pointer-down position and square, used to detect the drag threshold.
  Offset? _pressPosition;
  String? _pressSquare;
  int? _activePointer;
  int _gestureRevision = 0;
  bool _touchDrag = false;
  bool _dragMoved = false;
  bool _selectedOnPress = false;
  bool _suppressTap = false;

  bool get _dragging => _dragFrom != null;

  /// In-flight move animation (§15.2 motion layer), or `null` when idle.
  _BoardFlight? _flight;

  /// Drives the §15.2 motion slide; reused (and retargeted) across flights.
  late final AnimationController _motionController;

  /// Curved (ease-out) view of the motion controller.
  late final Animation<double> _motionCurve;

  @override
  void initState() {
    super.initState();
    _motionController =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 160),
        )..addStatusListener((status) {
          if (status == AnimationStatus.completed && _flight != null) {
            if (mounted) {
              setState(() => _flight = null);
            } else {
              _flight = null;
            }
          }
        });
    _motionCurve = CurvedAnimation(
      parent: _motionController,
      curve: Curves.easeOut,
    );
  }

  @override
  void didUpdateWidget(covariant Chessboard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.interactive ||
        widget.orientationWhite != oldWidget.orientationWhite) {
      _cancelDrag();
    }
    final motion = widget.motion;
    if (motion == null ||
        widget.orientationWhite != oldWidget.orientationWhite) {
      _motionController.stop();
      _flight = null;
      return;
    }
    if (motion == oldWidget.motion && widget.squares == oldWidget.squares) {
      return;
    }
    _startFlight(motion, oldWidget.squares);
  }

  @override
  void dispose() {
    _motionController.dispose();
    _dragPointer.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// Begins (or retargets) the §15.2 sliding-piece animation for [move].
  ///
  /// Everything the overlay renders is derived from the old→new [squares]
  /// diff: the moving piece's raw value at [BoardMove.from], a fading
  /// captured glyph (at the destination, or beside it for en passant), a
  /// castling rook when the king moved two files with its rook shadowing,
  /// and the promotion swap that happens naturally at landing. Reduced-motion
  /// builds snap: the freshly-shipped snapshot already shows the final
  /// position, so no flight is created.
  void _startFlight(BoardMove move, Map<String, String> oldSquares) {
    final fromRaw = oldSquares[move.from.name];
    if (fromRaw == null || fromRaw.isEmpty) {
      return;
    }
    if (MediaQuery.disableAnimationsOf(context)) {
      return;
    }

    final from = move.from.name;
    final to = move.to.name;
    final fromPos = parseSquare(from);
    final toPos = parseSquare(to);
    if (fromPos == null || toPos == null) return;
    final fromFile = fromPos.$1;
    final fromRank = fromPos.$2;
    final toFile = toPos.$1;
    final movingGlyph = CellPiece.parse(fromRaw);
    final isKing = movingGlyph != null && (fromRaw == 'wK' || fromRaw == 'bK');

    // A diff component is "the build-up": any retarget continues from the
    // current visual position rather than jumping back to the new origin.
    Offset? startForThis;
    final old = _flight;
    if (old != null && old.to == from && _motionController.isAnimating) {
      final t = _motionCurve.value;
      final oldToCenter = _squareCenter(old.to, 1);
      startForThis = Offset.lerp(old.startOffset, oldToCenter, t);
    }

    String? capturedSquare;
    String? capturedRaw;
    final looksLikeEnPassant =
        move.flag == MoveFlag.enPassant ||
        (movingGlyph != null &&
            (fromRaw == 'wP' || fromRaw == 'bP') &&
            toFile != fromFile &&
            oldSquares[to] == null &&
            oldSquares[squareName(toFile, fromRank)] != null);
    if (looksLikeEnPassant) {
      capturedSquare = squareName(toFile, fromRank);
      capturedRaw = oldSquares[capturedSquare];
    } else if (oldSquares[to] != null) {
      capturedSquare = to;
      capturedRaw = oldSquares[to];
    }

    String? rookFrom;
    String? rookTo;
    String? rookRaw;
    if (isKing && (toFile - fromFile).abs() == 2) {
      final kingside = toFile > fromFile;
      final rFrom = squareName(kingside ? 7 : 0, fromRank);
      final rTo = squareName(kingside ? 5 : 3, fromRank);
      final rRaw = oldSquares[rFrom];
      if (rRaw != null &&
          widget.squares[rTo] == rRaw &&
          widget.squares[rFrom] == null) {
        rookFrom = rFrom;
        rookTo = rTo;
        rookRaw = rRaw;
      }
    }

    setState(() {
      _flight = _BoardFlight(
        from: from,
        to: to,
        fromRaw: fromRaw,
        startOffset: startForThis ?? _squareCenter(from, 1),
        capturedSquare: capturedSquare,
        capturedRaw: capturedRaw,
        rookFrom: rookFrom,
        rookTo: rookTo,
        rookRaw: rookRaw,
      );
    });
    _motionController.forward(from: 0);
  }

  /// Center of [square] in board-local coordinates for the given cell size.
  Offset _squareCenter(String square, double cell) {
    final pos = parseSquare(square);
    if (pos == null) return Offset.zero;
    final displayCol = widget.orientationWhite ? pos.$1 : 7 - pos.$1;
    final displayRow = widget.orientationWhite ? 7 - pos.$2 : pos.$2;
    return Offset((displayCol + 0.5) * cell, (displayRow + 0.5) * cell);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = math.min(constraints.maxWidth, constraints.maxHeight);
        final size = available.isFinite ? available : 320.0;
        if (size <= 0) return const SizedBox.shrink();
        final cell = size / 8;
        final canDrag = widget.interactive && widget.onTapSquare != null;
        final dragPiece = _dragFrom == null
            ? null
            : CellPiece.parse(widget.squares[_dragFrom]);
        return Focus(
          focusNode: _focusNode,
          canRequestFocus: canDrag,
          skipTraversal: true,
          // Keyboard-only scope: must not contribute a Semantics node.
          // A default `includeSemantics: true` Focus inserts an annotated
          // `Semantics(focusable: …)` node that appears/merges/splits as
          // `canRequestFocus` toggles, which is exactly the nested-reparent
          // shape that trips the Windows engine bug (flutter/flutter#175041).
          includeSemantics: false,
          onKeyEvent: _handleKeyEvent,
          child: Center(
            child: SizedBox(
              width: size,
              height: size,
              child: MouseRegion(
                cursor: _dragging
                    ? SystemMouseCursors.grabbing
                    : MouseCursor.defer,
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (event) => _handlePointerDown(event, size),
                  onPointerMove: _handlePointerMove,
                  onPointerUp: (event) => _handlePointerUp(event, size),
                  onPointerCancel: (event) {
                    if (event.pointer == _activePointer) _cancelDrag();
                  },
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      boxShadow: kElevationToShadow[2],
                      color: widget.boardTheme.darkSquare,
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: RepaintBoundary(
                        child: Stack(
                          children: <Widget>[
                            for (
                              var displayRow = 0;
                              displayRow < 8;
                              displayRow++
                            )
                              for (
                                var displayCol = 0;
                                displayCol < 8;
                                displayCol++
                              )
                                _buildCell(displayRow, displayCol, cell),
                            // §15.4 premove ghosts: translucent source
                            // pieces + numbered destination markers. Purely
                            // visual (IgnorePointer + ExcludeSemantics) so
                            // neither hit testing nor the 64 square
                            // semantics nodes change while premoves queue.
                            if (widget.premoves.isNotEmpty)
                              Positioned.fill(
                                key: const ValueKey<String>(
                                  'chessboard-premove-overlay',
                                ),
                                child: IgnorePointer(
                                  child: ExcludeSemantics(
                                    child: _buildPremoveLayer(cell),
                                  ),
                                ),
                              ),
                            // Lifted piece follows the pointer. IgnorePointer +
                            // ExcludeSemantics keep the drag purely visual so
                            // neither hit testing nor the 64 square semantics
                            // nodes change mid-gesture.
                            if (_dragging && dragPiece != null)
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: ExcludeSemantics(
                                    child: RepaintBoundary(
                                      child: ValueListenableBuilder<Offset?>(
                                        valueListenable: _dragPointer,
                                        child: Transform.scale(
                                          scale: 1.1,
                                          child: Center(
                                            child: _buildGlyph(
                                              dragPiece,
                                              cell,
                                              lifted: true,
                                            ),
                                          ),
                                        ),
                                        builder: (context, pointer, piece) {
                                          if (pointer == null) {
                                            return const SizedBox.shrink();
                                          }
                                          final square = _squareAt(
                                            pointer,
                                            size,
                                          );
                                          final hover = square == null
                                              ? null
                                              : _squareCenter(square, cell);
                                          return Stack(
                                            children: [
                                              if (hover != null)
                                                Positioned(
                                                  left: hover.dx - cell / 2,
                                                  top: hover.dy - cell / 2,
                                                  width: cell,
                                                  height: cell,
                                                  child: DecoratedBox(
                                                    key: ValueKey<String>(
                                                      'drag-hover-$square',
                                                    ),
                                                    decoration: BoxDecoration(
                                                      border: Border.all(
                                                        color: const Color(
                                                          0xDBFFFFFF,
                                                        ),
                                                        width: (cell * 0.045)
                                                            .clamp(1.0, 3.0),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                              Positioned(
                                                key: const ValueKey<String>(
                                                  'chessboard-drag-overlay',
                                                ),
                                                left: pointer.dx - cell / 2,
                                                top:
                                                    pointer.dy -
                                                    cell / 2 -
                                                    (_touchDrag
                                                        ? cell * 0.46
                                                        : 0),
                                                width: cell,
                                                height: cell,
                                                child: piece!,
                                              ),
                                            ],
                                          );
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            // §15.2 motion layer: the sliding piece (and any
                            // castling rook) live above the 64 cells. Only
                            // this subtree rebuilds per frame; the cells are
                            // static for the flight's duration. IgnorePointer
                            // + ExcludeSemantics keep hit testing and the AX
                            // tree identical to the idle board.
                            if (_flight != null)
                              Positioned.fill(
                                key: const ValueKey<String>(
                                  'chessboard-motion-overlay',
                                ),
                                child: IgnorePointer(
                                  child: ExcludeSemantics(
                                    child: RepaintBoundary(
                                      child: AnimatedBuilder(
                                        animation: _motionCurve,
                                        builder: (context, _) =>
                                            _buildFlightLayer(cell),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  /// Builds one absolutely-positioned cell for display coordinates.
  Widget _buildCell(int displayRow, int displayCol, double cell) {
    // Map display position back to logical file/rank honoring orientation.
    final file = widget.orientationWhite ? displayCol : 7 - displayCol;
    final rank = widget.orientationWhite ? 7 - displayRow : displayRow;
    final square = squareName(file, rank);
    final isLight = (file + rank).isOdd;

    final base = isLight
        ? widget.boardTheme.lightSquare
        : widget.boardTheme.darkSquare;
    final overlay = _overlayFor(square);
    final raw = widget.squares[square];
    final piece = CellPiece.parse(raw);
    final isTarget = widget.legalTargets.contains(square);
    final hiddenByFlight = _flight?.hides(square) ?? false;
    final badge = widget.variantBadges[square];
    final labelColor = widget.boardTheme.labelColorFor(isLight);
    final canTap = widget.interactive && widget.onTapSquare != null;

    return Positioned(
      left: displayCol * cell,
      top: displayRow * cell,
      width: cell,
      height: cell,
      // One real semantics node per square. `container` keeps the 64 cells
      // from collapsing into a single ancestor node, while `excludeSemantics`
      // hides the piece glyph / coordinate labels — so the per-cell
      // visuals can change without adding or removing semantics
      // nodes mid-frame (which produced engine AXTree deserialization
      // errors). The tap action is declared here so it survives the
      // descendant exclusion.
      child: Semantics(
        container: true,
        excludeSemantics: true,
        button: canTap,
        label: _semanticLabel(square, raw),
        onTap: canTap ? () => widget.onTapSquare!(square) : null,
        child: MouseRegion(
          cursor: _dragging
              ? SystemMouseCursors.grabbing
              : _canLift(square)
              ? SystemMouseCursors.grab
              : canTap && isTarget
              ? SystemMouseCursors.click
              : MouseCursor.defer,
          child: RawGestureDetector(
            // Playable pieces own touch gestures. Starting on other squares
            // leaves vertical gestures available to a surrounding scroll view.
            gestures: _canLift(square)
                ? <Type, GestureRecognizerFactory>{
                    EagerGestureRecognizer:
                        GestureRecognizerFactoryWithHandlers<
                          EagerGestureRecognizer
                        >(
                          () => EagerGestureRecognizer(
                            supportedDevices: const {PointerDeviceKind.touch},
                          ),
                          (_) {},
                        ),
                  }
                : const <Type, GestureRecognizerFactory>{},
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: canTap
                  ? () {
                      if (!_suppressTap) widget.onTapSquare!(square);
                    }
                  : null,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  Container(color: base),
                  if (overlay != null)
                    Container(
                      // Translucent so the square tone shows through; keeps the
                      // blue/amber/red families distinguishable per the theme
                      // accessibility contract.
                      color: overlay.withValues(alpha: 0.55),
                    ),
                  if (isTarget && piece == null)
                    Center(
                      child: Container(
                        width: cell * 0.23,
                        height: cell * 0.23,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: widget.boardTheme.legalDot.withValues(
                            alpha: 0.85,
                          ),
                        ),
                      ),
                    ),
                  if (isTarget && piece != null)
                    Center(
                      child: Container(
                        width: cell * 0.92,
                        height: cell * 0.92,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: widget.boardTheme.captureRing.withValues(
                              alpha: 0.9,
                            ),
                            width: math.max(2, cell * 0.05),
                          ),
                        ),
                      ),
                    ),
                  if (piece != null)
                    Center(
                      key: ValueKey<String>('piece-$square-$raw'),
                      child: Opacity(
                        opacity: (_dragFrom == square || hiddenByFlight)
                            ? 0
                            : 1,
                        child: _buildGlyph(piece, cell),
                      ),
                    ),
                  if (badge != null)
                    Positioned(
                      right: cell * 0.04,
                      top: cell * 0.04,
                      child: Container(
                        padding: EdgeInsets.all(cell * 0.03),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.65),
                          borderRadius: BorderRadius.circular(cell * 0.08),
                        ),
                        child: Text(
                          badge,
                          style: TextStyle(fontSize: cell * 0.2, height: 1),
                        ),
                      ),
                    ),
                  if (widget.showCoordinates) ...<Widget>[
                    // Rank numbers down the left edge (top of each cell).
                    if (displayCol == 0)
                      Positioned(
                        left: cell * 0.08,
                        top: cell * 0.04,
                        child: Text(
                          '${rank + 1}',
                          style: TextStyle(
                            color: labelColor,
                            fontSize: (cell * 0.19).clamp(0.0, 16.0),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    // File letters along the bottom edge (right of each cell).
                    if (displayRow == 7)
                      Positioned(
                        right: cell * 0.08,
                        bottom: cell * 0.04,
                        child: Text(
                          kFiles[file],
                          style: TextStyle(
                            color: labelColor,
                            fontSize: (cell * 0.19).clamp(0.0, 16.0),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Renders one piece glyph with the theme fill/stroke treatment.
  Widget _buildGlyph(CellPiece piece, double cell, {bool lifted = false}) {
    final fill = piece.isWhite
        ? widget.pieceTheme.whiteFill
        : widget.pieceTheme.blackFill;
    final stroke = piece.isWhite
        ? widget.pieceTheme.whiteStroke
        : widget.pieceTheme.blackStroke;
    if (widget.pieceTheme.fontFamily == null) {
      return CustomPaint(
        size: Size.square(cell * 0.94),
        painter: ChessPiecePainter(piece.type, fill, stroke, lifted),
      );
    }
    final strokeWidth = (cell * 0.05).clamp(1.5, 4.0);
    return Stack(
      alignment: Alignment.center,
      children: <Widget>[
        Text(
          piece.glyph,
          style: TextStyle(
            fontFamily: widget.pieceTheme.fontFamily,
            fontSize: cell * 0.72,
            height: 1,
            foreground: Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = strokeWidth
              ..strokeJoin = StrokeJoin.round
              ..color = stroke,
          ),
        ),
        Text(
          piece.glyph,
          style: TextStyle(
            fontFamily: widget.pieceTheme.fontFamily,
            fontSize: cell * 0.72,
            height: 1,
            color: fill,
            shadows: <Shadow>[
              if (lifted)
                Shadow(
                  offset: Offset(0, cell * 0.05),
                  blurRadius: cell * 0.12,
                  color: Colors.black.withValues(alpha: 0.45),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// Builds the per-frame §15.2 overlay: the sliding moving piece, a
  /// castling rook, and a fading captured glyph (capture at the destination,
  /// en passant beside it).
  Widget _buildFlightLayer(double cell) {
    final flight = _flight!;
    final t = _motionCurve.value;
    final pieces = <Widget>[];
    final toCenter = _squareCenter(flight.to, cell);
    final pos = Offset.lerp(flight.startOffset * cell, toCenter, t);
    if (pos != null) {
      pieces.add(
        _motionPiece('chessboard-motion-piece', flight.fromRaw, pos, cell),
      );
    }
    final rFrom = flight.rookFrom;
    final rTo = flight.rookTo;
    final rRaw = flight.rookRaw;
    if (rFrom != null && rTo != null && rRaw != null) {
      final rPos = Offset.lerp(
        _squareCenter(rFrom, cell),
        _squareCenter(rTo, cell),
        t,
      );
      if (rPos != null) {
        pieces.add(_motionPiece('chessboard-motion-rook', rRaw, rPos, cell));
      }
    }
    final cSquare = flight.capturedSquare;
    final cRaw = flight.capturedRaw;
    final capturedGlyph = CellPiece.parse(cRaw);
    if (cSquare != null && capturedGlyph != null) {
      final cCenter = _squareCenter(cSquare, cell);
      pieces.add(
        Positioned(
          key: const ValueKey<String>('chessboard-motion-captured'),
          left: cCenter.dx - cell / 2,
          top: cCenter.dy - cell / 2,
          width: cell,
          height: cell,
          child: Center(
            child: Opacity(
              opacity: 1 - t,
              child: Transform.scale(
                scale: 1 - 0.3 * t,
                child: _buildGlyph(capturedGlyph, cell),
              ),
            ),
          ),
        ),
      );
    }
    return Stack(children: pieces);
  }

  /// One flying glyph positioned by [center] with the lifted treatment.
  Widget _motionPiece(String key, String raw, Offset center, double cell) {
    final glyph = CellPiece.parse(raw);
    if (glyph == null) return const SizedBox.shrink();
    return Positioned(
      key: ValueKey<String>(key),
      left: center.dx - cell / 2,
      top: center.dy - cell / 2,
      width: cell,
      height: cell,
      child: Center(child: _buildGlyph(glyph, cell, lifted: true)),
    );
  }

  /// One §15.4 premove overlay layer: translucent ghosts at each queued
  /// premove's origin + a numbered marker on its destination.
  Widget _buildPremoveLayer(double cell) {
    return Stack(
      children: <Widget>[
        for (var i = 0; i < widget.premoves.length; i++) ...[
          _buildPremoveGhost(widget.premoves[i], i, cell),
          _buildPremoveMarker(widget.premoves[i], i, cell),
        ],
      ],
    );
  }

  /// Translucent copy of the piece at [premove.from] on the current board.
  ///
  /// The source piece is still on the board (the premove is a future move),
  /// so the ghost reads as a placeholder. Missing sources (the piece was
  /// captured while the queue drained) render nothing.
  Widget _buildPremoveGhost(BoardPremove premove, int index, double cell) {
    final piece = CellPiece.parse(widget.squares[premove.from]);
    if (piece == null) return const SizedBox.shrink();
    final center = _squareCenter(premove.from, cell);
    return Positioned(
      key: ValueKey<String>('chessboard-premove-ghost-${premove.from}'),
      left: center.dx - cell / 2,
      top: center.dy - cell / 2,
      width: cell,
      height: cell,
      child: Center(
        child: Opacity(opacity: 0.45, child: _buildGlyph(piece, cell)),
      ),
    );
  }

  /// Numbered marker on [premove.to] showing the queue position (1-based)
  /// and, for promotion premoves, the default promotion letter.
  Widget _buildPremoveMarker(BoardPremove premove, int index, double cell) {
    final center = _squareCenter(premove.to, cell);
    final radius = cell * 0.18;
    return Positioned(
      key: ValueKey<String>('chessboard-premove-marker-${premove.to}'),
      left: center.dx - radius,
      top: center.dy - radius,
      width: radius * 2,
      height: radius * 2,
      child: Center(
        child: Container(
          alignment: Alignment.center,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            color: Colors.black87,
          ),
          child: Text(
            '${index + 1}${premove.promotion ?? ''}',
            style: TextStyle(
              color: Colors.white,
              fontSize: math.max(9, cell * 0.26),
              height: 1,
              fontWeight: FontWeight.bold,
            ),
          ),
        ),
      ),
    );
  }

  /// Lifts on mouse-down and records the press for click or touch handling.
  void _handlePointerDown(PointerDownEvent event, double size) {
    if (!widget.interactive || widget.onTapSquare == null) return;
    if ((event.buttons & kSecondaryButton) != 0) {
      if (_dragging) {
        _cancelDrag();
      } else {
        widget.onRightClick?.call();
      }
      return;
    }
    if (_activePointer != null || (event.buttons & kPrimaryButton) == 0) return;
    _gestureRevision++;
    _suppressTap = false;
    final square = _squareAt(event.localPosition, size);
    if (square == null || !_canLift(square)) return;
    _activePointer = event.pointer;
    _touchDrag = event.kind == PointerDeviceKind.touch;
    _dragMoved = false;
    _selectedOnPress = false;
    _pressPosition = event.localPosition;
    _pressSquare = square;
    if (event.kind == PointerDeviceKind.mouse) {
      _liftPiece(square, event.localPosition);
    }
  }

  /// Tracks the pointer immediately for lifted pieces and starts touch drags
  /// once the pointer travels far enough to distinguish them from taps.
  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointer) return;
    final start = _pressPosition!;
    final position = event.localPosition;
    final distanceSquared = (position - start).distanceSquared;
    if (_dragging) {
      _dragMoved = _dragMoved || distanceSquared >= 16;
      _dragPointer.value = position;
      return;
    }
    final threshold = _touchDrag ? 8.0 : 4.0;
    final from = _pressSquare!;
    if (distanceSquared >= threshold * threshold && _canLift(from)) {
      _dragMoved = true;
      _liftPiece(from, position);
    }
  }

  bool _canLift(String square) =>
      widget.interactive &&
      widget.onTapSquare != null &&
      !widget.legalTargets.contains(square) &&
      CellPiece.parse(widget.squares[square]) != null &&
      (widget.canDragSquare?.call(square) ?? true);

  /// Begins a drag from [from] at [position].
  ///
  /// The host is notified through [Chessboard.onTapSquare] so its existing
  /// selection/legal-target logic runs unchanged. Squares that are already
  /// legal targets are left to the tap path: tapping a target must keep
  /// performing the click-click move.
  void _liftPiece(String from, Offset position) {
    _suppressTap = true;
    _dragPointer.value = position;
    setState(() => _dragFrom = from);
    _focusNode.requestFocus();
    _selectedOnPress = widget.selected != from;
    if (_selectedOnPress) widget.onTapSquare!.call(from);
  }

  /// Completes a drag: a legal drop calls [Chessboard.onMoveAttempt] (or the
  /// click-click fallback), everything else snaps back without a move.
  void _handlePointerUp(PointerUpEvent event, double size) {
    if (event.pointer != _activePointer) return;
    _activePointer = null;
    final pressed = _pressSquare;
    _pressPosition = null;
    _pressSquare = null;
    final from = _dragFrom;
    final to = _squareAt(event.localPosition, size);
    if (from == null) {
      if (_touchDrag && pressed != null && pressed == to) {
        widget.onTapSquare?.call(pressed);
      }
      return;
    }
    setState(() => _dragFrom = null);
    if (to == null) return;
    if (to == from) {
      if (!_dragMoved && !_selectedOnPress) widget.onTapSquare?.call(to);
      return;
    }
    if (widget.canDropOn != null || widget.selected == from) {
      _commitDrop(from, to);
    } else {
      // Move and up events can arrive before selection and its targets have
      // reached the board in the next frame.
      final revision = _gestureRevision;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && revision == _gestureRevision) {
          _commitDrop(from, to);
        }
      });
    }
  }

  void _commitDrop(String from, String to) {
    if (!widget.interactive) return;
    final legal =
        widget.canDropOn?.call(from, to) ?? widget.legalTargets.contains(to);
    if (!legal) return;
    final attempt = widget.onMoveAttempt;
    if (attempt != null) {
      attempt(from, to);
    } else {
      widget.onTapSquare?.call(to);
    }
  }

  /// Cancels the in-flight drag without a move (Esc, right-click, pointer
  /// cancellation).
  void _cancelDrag() {
    _gestureRevision++;
    _activePointer = null;
    _pressPosition = null;
    _pressSquare = null;
    if (_dragging) setState(() => _dragFrom = null);
  }

  /// Escape aborts a drag while the board owns focus.
  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        _dragging) {
      _cancelDrag();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Maps a board-local pointer position to a square, honoring orientation.
  ///
  /// Returns `null` when the pointer is outside the board bounds (drop
  /// outside / drag cancel).
  String? _squareAt(Offset position, double size) {
    if (position.dx < 0 ||
        position.dy < 0 ||
        position.dx >= size ||
        position.dy >= size) {
      return null;
    }
    final cell = size / 8;
    final displayCol = (position.dx / cell).floor().clamp(0, 7);
    final displayRow = (position.dy / cell).floor().clamp(0, 7);
    final file = widget.orientationWhite ? displayCol : 7 - displayCol;
    final rank = widget.orientationWhite ? 7 - displayRow : displayRow;
    return squareName(file, rank);
  }

  /// Overlay color for [square] following highlight precedence:
  /// check → terminal → selection → last-move trail.
  Color? _overlayFor(String square) {
    if (widget.inCheck != null && square == widget.inCheck) {
      return widget.boardTheme.check;
    }
    if (widget.terminalSquare != null && square == widget.terminalSquare) {
      return widget.boardTheme.terminal;
    }
    if (widget.selected != null && square == widget.selected) {
      return widget.boardTheme.selection;
    }
    if (widget.lastFrom != null && square == widget.lastFrom) {
      return widget.boardTheme.lastMoveFrom;
    }
    if (widget.lastTo != null && square == widget.lastTo) {
      return widget.boardTheme.lastMoveTo;
    }
    return null;
  }

  /// Screen-reader label for a square.
  String _semanticLabel(String square, String? raw) {
    final piece = CellPiece.parse(raw);
    if (piece == null) return 'Empty square $square';
    return '${piece.isWhite ? 'White' : 'Black'} piece on $square';
  }
}

/// One in-flight §15.2 move transition.
///
/// All values are derived by [_ChessboardState._startFlight] from the
/// old→new squares diff; the overlay only consumes these, so the 64 cells
/// stay static for the whole flight.
class _BoardFlight {
  /// Creates a flight.
  _BoardFlight({
    required this.from,
    required this.to,
    required this.fromRaw,
    required this.startOffset,
    this.capturedSquare,
    this.capturedRaw,
    this.rookFrom,
    this.rookTo,
    this.rookRaw,
  });

  /// Origin square (the piece's start in the old snapshot).
  final String from;

  /// Destination square.
  final String to;

  /// Raw value of the moving piece (from the old snapshot).
  final String fromRaw;

  /// Board-local position the slide starts from — the origin square center,
  /// or the interrupted flight's current visual position on a retarget.
  final Offset startOffset; // In cell units so resizing preserves the flight.

  /// Square where a captured glyph fades (destination for captures, beside
  /// it for en passant), or `null`.
  final String? capturedSquare;

  /// Raw value of the fading captured piece.
  final String? capturedRaw;

  /// Castling rook origin square, or `null`.
  final String? rookFrom;

  /// Castling rook destination square, or `null`.
  final String? rookTo;

  /// Raw value of the castling rook.
  final String? rookRaw;

  /// Whether [square] must hide its static glyph during this flight (the
  /// destination, and a castling rook's destination).
  bool hides(String square) =>
      square == to || (rookTo != null && square == rookTo);
}
