import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import '../../repositories/invoice_signature_repository.dart';

/// صفحه‌ی سفید امضای مشتری. خروجی: تصویر PNG، یا null = انصراف.
class SignatureScreen extends StatefulWidget {
  final String summary;
  const SignatureScreen({super.key, required this.summary});

  @override
  State<SignatureScreen> createState() => _SignatureScreenState();
}

class _SignatureScreenState extends State<SignatureScreen> {
  final List<List<Offset>> _strokes = [];
  Size _padSize = Size.zero;
  int? _pointer;
  bool _accepted = false;
  bool? _wantsPaper; // null = انتخاب نشده
  bool _saving = false;

  /// طول کل خطوط؛ یک نقطه یا لمس تصادفی امضا حساب نمی‌شود.
  double get _length {
    var sum = 0.0;
    for (final s in _strokes) {
      for (var i = 1; i < s.length; i++) {
        sum += (s[i] - s[i - 1]).distance;
      }
    }
    return sum;
  }

  Offset _clamp(Offset p) => Offset(
      p.dx.clamp(0.0, _padSize.width), p.dy.clamp(0.0, _padSize.height));

  Future<void> _confirm() async {
    setState(() => _saving = true);
    final points = _strokes.expand((s) => s).toList();
    final minX = points.map((p) => p.dx).reduce(min);
    final maxX = points.map((p) => p.dx).reduce(max);
    final minY = points.map((p) => p.dy).reduce(min);
    final maxY = points.map((p) => p.dy).reduce(max);
    // ضخامت خط متناسب با اندازه‌ی امضا، تا بعد از کوچک‌شدن در PDF خوانا بماند.
    final stroke = max(2.8, max(maxY - minY, (maxX - minX) / 5) / 32);
    final pad = stroke + 6;
    final left = minX - pad;
    final top = minY - pad;
    final width = maxX - minX + pad * 2;
    final height = maxY - minY + pad * 2;
    const scale = 3.0;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(scale);
    canvas.drawColor(Colors.white, BlendMode.src);
    canvas.translate(-left, -top);
    _StrokesPainter(_strokes, stroke).paint(canvas, _padSize);
    final image = await recorder
        .endRecording()
        .toImage((width * scale).ceil(), (height * scale).ceil());
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (!mounted) return;
    InvoiceSignatureRepository.pendingWantsPaper = _wantsPaper;
    if (_wantsPaper == true) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('مشتری درخواست فاکتور دستی یا فیزیکی را دارد'),
          duration: Duration(seconds: 6)));
    }
    Navigator.of(context).pop<Uint8List>(data!.buffer.asUint8List());
  }

  Widget _paperOption(String label, bool value) => InkWell(
        onTap: () =>
            setState(() => _wantsPaper = _wantsPaper == value ? null : value),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Checkbox(
            value: _wantsPaper == value,
            onChanged: (v) =>
                setState(() => _wantsPaper = v == true ? value : null),
          ),
          Text(label,
              style: const TextStyle(color: Colors.black, fontSize: 14)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    const black = TextStyle(color: Colors.black, fontSize: 14, height: 1.7);
    final ready = _accepted && _length > 60 && !_saving;
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Theme(
          data: ThemeData.light(useMaterial3: true),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(widget.summary,
                  style: const TextStyle(color: Colors.black54, fontSize: 12)),
              const SizedBox(height: 8),
              const Text(
                  'توجه: لطفاً قبل از امضا، متن زیر را با دقت مطالعه فرمایید.',
                  style: TextStyle(
                      color: Colors.black,
                      fontWeight: FontWeight.bold,
                      fontSize: 15)),
              const SizedBox(height: 8),
              const Text('«${InvoiceSignatureRepository.consentText}»',
                  style: black),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _accepted,
                onChanged: (v) => setState(() => _accepted = v ?? false),
                title: const Text(
                    'بنده متن فاکتور و توضیحات آن را کامل مطالعه نمودم و اقلام و نرخ‌های درج‌شده در فاکتور را تأیید می‌نمایم.',
                    style: black),
              ),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                children: [
                  const Text('بنده درخواست فاکتور دستی یا فیزیکی:',
                      style: black),
                  _paperOption('دارم', true),
                  _paperOption('ندارم', false),
                ],
              ),
              const SizedBox(height: 4),
              Expanded(
                child: Container(
                  decoration: BoxDecoration(
                      color: Colors.white,
                      border: Border.all(color: Colors.black38)),
                  child: LayoutBuilder(builder: (context, box) {
                    _padSize = box.biggest;
                    return Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: (e) {
                        if (_pointer != null) return;
                        _pointer = e.pointer;
                        setState(() => _strokes.add([_clamp(e.localPosition)]));
                      },
                      onPointerMove: (e) {
                        if (e.pointer != _pointer) return;
                        setState(
                            () => _strokes.last.add(_clamp(e.localPosition)));
                      },
                      onPointerUp: (e) {
                        if (e.pointer == _pointer) _pointer = null;
                      },
                      onPointerCancel: (e) {
                        if (e.pointer == _pointer) _pointer = null;
                      },
                      child: ClipRect(
                        child: CustomPaint(
                            painter: _StrokesPainter(_strokes),
                            size: Size.infinite),
                      ),
                    );
                  }),
                ),
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('پاک کردن امضا'),
                  onPressed: () => setState(() {
                    _strokes.clear();
                    _pointer = null;
                  }),
                ),
              ),
              Row(children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('انصراف'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElevatedButton(
                    onPressed: ready ? _confirm : null,
                    child: const Text('تأیید و ثبت امضا'),
                  ),
                ),
              ]),
            ]),
          ),
        ),
      ),
    );
  }
}

class _StrokesPainter extends CustomPainter {
  final List<List<Offset>> strokes;
  final double strokeWidth;
  _StrokesPainter(this.strokes, [this.strokeWidth = 2.8]);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.black
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    for (final s in strokes) {
      if (s.isEmpty) continue;
      final path = Path()..moveTo(s.first.dx, s.first.dy);
      for (var i = 1; i < s.length; i++) {
        final mid = (s[i - 1] + s[i]) / 2;
        path.quadraticBezierTo(s[i - 1].dx, s[i - 1].dy, mid.dx, mid.dy);
      }
      path.lineTo(s.last.dx, s.last.dy);
      canvas.drawPath(path, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _StrokesPainter old) => true;
}
