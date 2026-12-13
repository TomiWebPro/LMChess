import 'package:flutter/material.dart';

import '../../chess/piece.dart';

/// Resolution-independent piece art shared by cells and motion layers.
class ChessPiecePainter extends CustomPainter {
  const ChessPiecePainter(this.type, this.fill, this.outline, this.lifted);

  final PieceType type;
  final Color fill;
  final Color outline;
  final bool lifted;

  static final _base = Path()
    ..addRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTRB(19, 76, 81, 87),
        const Radius.circular(4),
      ),
    );

  static final Map<PieceType, Path> _bodies = {
    PieceType.pawn: Path()
      ..moveTo(27, 77)
      ..quadraticBezierTo(29, 68, 37, 64)
      ..quadraticBezierTo(42, 59, 43, 52)
      ..cubicTo(29, 43, 35, 25, 50, 25)
      ..cubicTo(65, 25, 71, 43, 57, 52)
      ..quadraticBezierTo(58, 59, 63, 64)
      ..quadraticBezierTo(71, 68, 73, 77)
      ..close(),
    PieceType.rook: Path()
      ..moveTo(25, 77)
      ..lineTo(32, 68)
      ..lineTo(35, 41)
      ..lineTo(25, 34)
      ..lineTo(25, 16)
      ..lineTo(36, 16)
      ..lineTo(36, 24)
      ..lineTo(44, 24)
      ..lineTo(44, 16)
      ..lineTo(56, 16)
      ..lineTo(56, 24)
      ..lineTo(64, 24)
      ..lineTo(64, 16)
      ..lineTo(75, 16)
      ..lineTo(75, 34)
      ..lineTo(65, 41)
      ..lineTo(68, 68)
      ..lineTo(75, 77)
      ..close(),
    PieceType.knight: Path()
      ..moveTo(27, 77)
      ..cubicTo(27, 60, 39, 51, 52, 45)
      ..lineTo(45, 50)
      ..lineTo(32, 54)
      ..quadraticBezierTo(26, 62, 18, 54)
      ..quadraticBezierTo(14, 50, 17, 44)
      ..lineTo(30, 28)
      ..lineTo(38, 24)
      ..lineTo(37, 13)
      ..quadraticBezierTo(48, 14, 55, 22)
      ..cubicTo(74, 26, 80, 46, 77, 77)
      ..close(),
    PieceType.bishop: Path()
      ..moveTo(26, 77)
      ..quadraticBezierTo(34, 65, 43, 62)
      ..lineTo(43, 55)
      ..cubicTo(21, 48, 31, 31, 46, 20)
      ..cubicTo(40, 9, 60, 9, 54, 20)
      ..cubicTo(69, 31, 79, 48, 57, 55)
      ..lineTo(57, 62)
      ..quadraticBezierTo(66, 65, 74, 77)
      ..close(),
    PieceType.queen: Path()
      ..moveTo(25, 77)
      ..lineTo(32, 65)
      ..lineTo(19, 27)
      ..lineTo(39, 43)
      ..lineTo(50, 19)
      ..lineTo(61, 43)
      ..lineTo(81, 27)
      ..lineTo(68, 65)
      ..lineTo(75, 77)
      ..close()
      ..addOval(Rect.fromCircle(center: const Offset(19, 24), radius: 5))
      ..addOval(Rect.fromCircle(center: const Offset(50, 15), radius: 6))
      ..addOval(Rect.fromCircle(center: const Offset(81, 24), radius: 5)),
    PieceType.king: Path()
      ..moveTo(26, 77)
      ..lineTo(33, 65)
      ..cubicTo(10, 52, 17, 24, 39, 33)
      ..quadraticBezierTo(45, 35, 50, 43)
      ..quadraticBezierTo(55, 35, 61, 33)
      ..cubicTo(83, 24, 90, 52, 67, 65)
      ..lineTo(74, 77)
      ..close()
      ..moveTo(46, 10)
      ..lineTo(54, 10)
      ..lineTo(54, 17)
      ..lineTo(62, 17)
      ..lineTo(62, 25)
      ..lineTo(54, 25)
      ..lineTo(54, 33)
      ..lineTo(46, 33)
      ..lineTo(46, 25)
      ..lineTo(38, 25)
      ..lineTo(38, 17)
      ..lineTo(46, 17)
      ..close(),
  };

  static final Map<PieceType, Path> _details = {
    PieceType.rook: Path()
      ..moveTo(35, 41)
      ..lineTo(65, 41),
    PieceType.knight: Path()
      ..addOval(Rect.fromCircle(center: const Offset(35, 35), radius: 1.8))
      ..moveTo(57, 29)
      ..quadraticBezierTo(69, 41, 67, 64),
    PieceType.bishop: Path()
      ..moveTo(55, 30)
      ..lineTo(45, 42)
      ..moveTo(43, 55)
      ..lineTo(57, 55),
    PieceType.queen: Path()
      ..moveTo(32, 65)
      ..quadraticBezierTo(50, 58, 68, 65),
    PieceType.king: Path()
      ..moveTo(50, 43)
      ..lineTo(50, 61)
      ..moveTo(33, 65)
      ..quadraticBezierTo(50, 57, 67, 65),
  };

  @override
  void paint(Canvas canvas, Size size) {
    final unit = size.shortestSide / 100;
    final body = _bodies[type]!;
    canvas.save();
    canvas.scale(unit);
    final shadow = Paint()..color = const Color(0x41000000);
    canvas.drawOval(Rect.fromLTWH(20, 82, 60, lifted ? 12 : 9), shadow);
    final stroke = Paint()
      ..color = outline
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 2.8;
    final surface = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color.lerp(fill, outline, 0.12)!, fill],
      ).createShader(const Rect.fromLTWH(12, 8, 76, 80));
    canvas.drawPath(body, surface);
    canvas.drawPath(body, stroke);
    canvas.drawPath(_base, surface);
    canvas.drawPath(_base, stroke);
    final details = _details[type];
    if (details != null) {
      stroke
        ..strokeWidth = 2.4
        ..color = Color.lerp(outline, fill, 0.3)!;
      canvas.drawPath(details, stroke);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(ChessPiecePainter oldDelegate) =>
      type != oldDelegate.type ||
      fill != oldDelegate.fill ||
      outline != oldDelegate.outline ||
      lifted != oldDelegate.lifted;
}
