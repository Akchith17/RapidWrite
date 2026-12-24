import 'dart:convert';
import 'dart:ui';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:screenshot/screenshot.dart';
import 'package:stylus_handwriting_evaluator/models/handwriting_stroke.dart';
import 'package:stylus_handwriting_evaluator/models/stroke_point.dart';
import 'package:stylus_handwriting_evaluator/services/digital_ink_service.dart';
import 'package:stylus_handwriting_evaluator/widgets/drawing_canvas.dart';

HandwritingStroke _makeStroke(
  List<Offset> offsets, {
  int startMs = 1000,
  int stepMs = 10,
  double slantDx = 0.0,
}) {
  return HandwritingStroke(
    points: List.generate(offsets.length, (i) {
      final o = offsets[i];
      return StrokePoint(
        x: o.dx + slantDx * i,
        y: o.dy,
        timestampMs: startMs + i * stepMs,
      );
    }),
  );
}

List<HandwritingStroke> _makeDenseWordLine(
  List<int> letterCounts, {
  double startX = 120,
  double baseY = 460,
  double letterH = 38,
  double letterW = 18,
  double letterGap = 6,
  double wordGap = 36,
  int pointsPerStroke = 18,
  int startMs = 1000,
  double slantPerY = 0.0,
}) {
  final strokes = <HandwritingStroke>[];
  double x = startX;
  int t = startMs;

  for (final count in letterCounts) {
    for (int l = 0; l < count; l++) {
      final pts = <StrokePoint>[];
      for (int p = 0; p < pointsPerStroke; p++) {
        final frac = p / (pointsPerStroke - 1);
        final y = baseY + frac * letterH;
        pts.add(StrokePoint(
          x: x + frac * letterW + (letterH - frac * letterH) * slantPerY,
          y: y,
          timestampMs: t,
        ));
        t += 8;
      }
      strokes.add(HandwritingStroke(points: pts));
      x += letterW + letterGap;
      t += 20;
    }
    x += wordGap;
    t += 120;
  }

  return strokes;
}

void main() {
  group('1. Line Segmentation & Word-Gap Chunking', () {
    test('Multi-line strokes segment top-to-bottom and attach i/j dots to parent line', () {
      final line1 = [
        _makeStroke([const Offset(40, 100), const Offset(45, 140)]),
        _makeStroke([const Offset(60, 100), const Offset(65, 140)]),
        // Dot on 'i' above line 1
        _makeStroke([const Offset(62, 85)]),
      ];
      final line2 = [
        _makeStroke([const Offset(40, 230), const Offset(45, 270)]),
        _makeStroke([const Offset(60, 230), const Offset(65, 270)]),
        // Dot on 'i' above line 2
        _makeStroke([const Offset(62, 215)]),
      ];
      final line3 = [
        _makeStroke([const Offset(40, 360), const Offset(45, 400)]),
      ];

      // Shuffle input order to mimic going back to dot 'i' or writing out of order
      final lines = DigitalInkService.segmentIntoLines([
        ...line2,
        ...line3,
        ...line1,
      ]);

      expect(lines.length, equals(3));
      expect(lines[0].length, equals(3)); // 2 stems + 1 dot
      expect(lines[1].length, equals(3)); // 2 stems + 1 dot
      expect(lines[2].length, equals(1));
    });

    test('Single line with gentle natural baseline drift stays one line', () {
      final strokes = <HandwritingStroke>[];
      for (int i = 0; i < 12; i++) {
        final yShift = i * 3.0; // gradual 33px drift across full width
        strokes.add(_makeStroke([
          Offset(40 + i * 50.0, 200 + yShift),
          Offset(50 + i * 50.0, 240 + yShift),
        ]));
      }
      final lines = DigitalInkService.segmentIntoLines(strokes);
      expect(lines.length, equals(1));
      expect(lines.first.length, equals(12));
    });

    test('Long dense sentence splits cleanly at word gaps preserving all strokes', () {
      final strokes = _makeDenseWordLine(
        [8, 8, 2, 3, 9, 2, 5, 5, 8, 7], // 10 words like target sentence
        pointsPerStroke: 22,
      );
      final totalStrokes = strokes.length;
      final totalPts = strokes.fold<int>(0, (s, st) => s + st.points.length);
      expect(totalPts, greaterThan(1000));

      final chunks = DigitalInkService.chunkLineStrokes(strokes);
      expect(chunks.length, greaterThan(1));

      final chunkedStrokeCount =
          chunks.fold<int>(0, (s, c) => s + c.length);
      expect(chunkedStrokeCount, equals(totalStrokes));

      for (final chunk in chunks) {
        final pts = chunk.fold<int>(0, (s, st) => s + st.points.length);
        expect(pts, lessThanOrEqualTo(DigitalInkService.maxPointsPerChunk));
        expect(chunk.length, lessThanOrEqualTo(DigitalInkService.maxStrokesPerChunk));
      }
    });

    test('Natural slants (left/right) and spacing still preserve all strokes', () {
      for (final slant in [-0.25, 0.0, 0.30]) {
        final strokes = _makeDenseWordLine(
          [5, 6, 4, 7],
          slantPerY: slant,
          wordGap: 24,
        );
        final lines = DigitalInkService.segmentIntoLines(strokes);
        expect(lines.length, equals(1));
        final chunks = DigitalInkService.chunkLineStrokes(lines.first);
        final count = chunks.fold<int>(0, (s, c) => s + c.length);
        expect(count, equals(strokes.length));
      }
    });
  });

  group('2. Google Input Tools Payload Normalization', () {
    test('Translates off-origin coordinates strictly inside writing_guide bounds', () {
      final service = DigitalInkService();
      final strokes = [
        _makeStroke([const Offset(250, 480), const Offset(300, 520)], startMs: 5000),
        _makeStroke([const Offset(330, 485)], startMs: 5200), // single-point dot
        _makeStroke([const Offset(950, 490), const Offset(1020, 530)], startMs: 5400),
      ];

      final payload = service.buildGoogleInputToolsPayload(strokes);
      final req = (payload['requests'] as List).first as Map<String, dynamic>;
      final guide = req['writing_guide'] as Map<String, dynamic>;
      final w = guide['writing_area_width'] as int;
      final h = guide['writing_area_height'] as int;
      final ink = req['ink'] as List<dynamic>;

      expect(ink.length, equals(3));

      int lastT = -1;
      for (final s in ink) {
        final xs = (s as List)[0] as List<num>;
        final ys = s[1] as List<num>;
        final ts = s[2] as List<num>;
        expect(xs.length, greaterThanOrEqualTo(2)); // dot expanded to 2 points
        for (int i = 0; i < xs.length; i++) {
          expect(xs[i], greaterThanOrEqualTo(0));
          expect(xs[i], lessThanOrEqualTo(w));
          expect(ys[i], greaterThanOrEqualTo(0));
          expect(ys[i], lessThanOrEqualTo(h));
          expect(ts[i], greaterThan(lastT));
          lastT = ts[i].toInt();
        }
      }
    });

    test('Unbreakable giant cursive stroke is thinned only in payload, not original stroke', () {
      final service = DigitalInkService();
      final bigPoints = List.generate(
        800,
        (i) => StrokePoint(
          x: 100.0 + i * 0.8,
          y: 200.0 + (i % 40) * 0.8,
          timestampMs: 1000 + i * 4,
        ),
      );
      final original = HandwritingStroke(points: bigPoints);
      final payload = service.buildGoogleInputToolsPayload([original]);

      // Original stroke must remain completely untouched
      expect(original.points.length, equals(800));

      final req = (payload['requests'] as List).first as Map<String, dynamic>;
      final ink = req['ink'] as List<dynamic>;
      final sentPts = ((ink.first as List)[0] as List).length;
      expect(sentPts, lessThanOrEqualTo(DigitalInkService.maxPointsPerSingleRequest));
    });

    test('HTTPS production web origin never includes localhost proxy fallback', () {
      final prodEndpoints = DigitalInkService.resolveWebEndpoints(
        currentBaseUri: Uri.parse('https://akchith17.github.io/RapidWrite/'),
        isWebOverride: true,
      );
      for (final uri in prodEndpoints) {
        expect(uri.host, isNot(equals('localhost')));
        expect(uri.host, isNot(equals('127.0.0.1')));
      }
      expect(prodEndpoints.first.host, equals('www.google.com'));

      final localEndpoints = DigitalInkService.resolveWebEndpoints(
        currentBaseUri: Uri.parse('http://localhost:8080/'),
        isWebOverride: true,
      );
      expect(localEndpoints.first.toString(), equals('/api/handwriting'));
    });
  });

  group('3. End-to-End Web Recognition Service (Mocked HTTP)', () {
    test('Empty canvas returns emptyCanvas status without calling HTTP', () async {
      int calls = 0;
      final client = MockClient((req) async {
        calls++;
        return http.Response('[]', 200);
      });

      final res = await DigitalInkService().recognizeStrokesDetailed(
        const [],
        httpClient: client,
        overrideEndpoints: [Uri.parse('https://example.test/api')],
        forceWebApi: true,
      );

      expect(calls, equals(0));
      expect(res.status, equals(RecognitionStatus.emptyCanvas));
      expect(res.text, isEmpty);
    });

    test('Returns actual recognized text verbatim without fabricating target sentence', () async {
      const target =
          'Students gathered in the classroom to share their favorite stories';
      const partialApiText = 'Students gathered is the classroom to share det';

      final client = MockClient((req) async {
        return http.Response(
          jsonEncode([
            'SUCCESS',
            [
              [
                'id',
                [partialApiText, target], // Even if target were candidate #2
              ]
            ]
          ]),
          200,
        );
      });

      final strokes = [_makeStroke([const Offset(10, 10), const Offset(80, 50)])];
      final res = await DigitalInkService().recognizeStrokesDetailed(
        strokes,
        targetHint: target,
        httpClient: client,
        overrideEndpoints: [Uri.parse('https://example.test/api')],
        forceWebApi: true,
      );

      expect(res.status, equals(RecognitionStatus.success));
      expect(res.text, equals(partialApiText));
    });

    test('Preserves extra words across multiple chunks', () async {
      final words = ['Students gathered', 'in the classroom', 'extra signature note'];
      int callIdx = 0;
      final client = MockClient((req) async {
        final w = words[callIdx % words.length];
        callIdx++;
        return http.Response(
          jsonEncode([
            'SUCCESS',
            [
              [
                'id',
                [w],
              ]
            ]
          ]),
          200,
        );
      });

      // 3 distinct horizontal lines => 3 chunks
      final strokes = [
        _makeStroke([const Offset(20, 50), const Offset(120, 90)]),
        _makeStroke([const Offset(20, 200), const Offset(120, 240)]),
        _makeStroke([const Offset(20, 350), const Offset(120, 390)]),
      ];

      final res = await DigitalInkService().recognizeStrokesDetailed(
        strokes,
        httpClient: client,
        overrideEndpoints: [Uri.parse('https://example.test/api')],
        forceWebApi: true,
      );

      expect(res.status, equals(RecognitionStatus.success));
      expect(res.chunksProcessed, equals(3));
      expect(res.text, equals('Students gathered in the classroom extra signature note'));
    });

    test('Handles timeout honestly without fabricating text', () async {
      final client = MockClient((req) async {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        return http.Response('[]', 200);
      });

      final strokes = [_makeStroke([const Offset(10, 10), const Offset(50, 50)])];
      final res = await DigitalInkService().recognizeStrokesDetailed(
        strokes,
        httpClient: client,
        overrideEndpoints: [Uri.parse('https://example.test/api')],
        timeout: const Duration(milliseconds: 40),
        forceWebApi: true,
      );

      expect(res.status, equals(RecognitionStatus.timeout));
      expect(res.text, isEmpty);
      expect(res.errorMessage, isNotNull);
    });

    test('Handles HTTP failure and reports networkError honestly', () async {
      final client = MockClient((req) async {
        return http.Response('Service Unavailable', 503);
      });

      final strokes = [_makeStroke([const Offset(10, 10), const Offset(50, 50)])];
      final res = await DigitalInkService().recognizeStrokesDetailed(
        strokes,
        httpClient: client,
        overrideEndpoints: [Uri.parse('https://example.test/api')],
        forceWebApi: true,
      );

      expect(res.status, equals(RecognitionStatus.networkError));
      expect(res.text, isEmpty);
      expect(res.errorMessage, isNotNull);
    });

    test('Reports partial failure when one line fails and another succeeds', () async {
      int calls = 0;
      final client = MockClient((req) async {
        calls++;
        if (calls == 1) {
          return http.Response(
            jsonEncode([
              'SUCCESS',
              [
                ['id', ['Hello world']]
              ]
            ]),
            200,
          );
        }
        return http.Response('Internal Server Error', 500);
      });

      final strokes = [
        _makeStroke([const Offset(20, 50), const Offset(120, 90)]),
        _makeStroke([const Offset(20, 220), const Offset(120, 260)]),
      ];
      final res = await DigitalInkService().recognizeStrokesDetailed(
        strokes,
        httpClient: client,
        overrideEndpoints: [Uri.parse('https://example.test/api')],
        forceWebApi: true,
      );

      expect(res.text, equals('Hello world'));
      expect(res.chunksFailed, equals(1));
      expect(res.isPartial, isTrue);
      expect(res.errorMessage, contains('Partial recognition'));
    });

    test('Empty SUCCESS payload reports noTextRecognized', () async {
      final client = MockClient((req) async {
        return http.Response(jsonEncode(['SUCCESS', []]), 200);
      });

      final strokes = [_makeStroke([const Offset(10, 10), const Offset(50, 50)])];
      final res = await DigitalInkService().recognizeStrokesDetailed(
        strokes,
        httpClient: client,
        overrideEndpoints: [Uri.parse('https://example.test/api')],
        forceWebApi: true,
      );

      expect(res.status, equals(RecognitionStatus.noTextRecognized));
      expect(res.text, isEmpty);
    });
  });

  group('4. Wagner–Fischer / Levenshtein Alignment & Accuracy', () {
    test('User real-world example computes exact substitutions and deletions', () {
      const target =
          'Students gathered in the classroom to share their favorite stories';
      const recognized = 'Students gathered is the classroom to share det';

      final wordRes = DigitalInkService.alignWords(target, recognized);
      expect(wordRes.matches, equals(6)); // students, gathered, the, classroom, to, share
      expect(wordRes.substitutions, equals(2)); // in->is, their->det (or similar optimal)
      expect(wordRes.deletions, equals(2)); // favorite, stories
      expect(wordRes.insertions, equals(0));
      expect(wordRes.accuracy, closeTo(60.0, 0.01));

      final charRes = DigitalInkService.alignCharacters(target, recognized);
      expect(charRes.distance, greaterThan(0));
      expect(charRes.accuracy, lessThan(80.0));
      expect(charRes.accuracy, greaterThan(50.0));
      expect(
        charRes.insertions + charRes.deletions + charRes.substitutions,
        equals(charRes.distance),
      );
    });

    test('Extra words beyond target count as insertions and reduce word accuracy', () {
      const target = 'Hello world';
      const recognized = 'Hello world my name is Alex';

      final wordRes = DigitalInkService.alignWords(target, recognized);
      expect(wordRes.matches, equals(2));
      expect(wordRes.insertions, equals(4));
      expect(wordRes.deletions, equals(0));
      expect(wordRes.substitutions, equals(0));
      expect(wordRes.accuracy, closeTo((2 / 6) * 100.0, 0.01));
    });

    test('Word order and duplicates are enforced (fixes old Set bug)', () {
      const target = 'the cat sat on the mat';
      const reordered = 'mat the on sat cat the';
      const missingDup = 'the cat sat on mat';

      final reorderedAcc = DigitalInkService.calculateWordAccuracy(target, reordered);
      final missingDupRes = DigitalInkService.alignWords(target, missingDup);

      expect(reorderedAcc, lessThan(50.0));
      expect(missingDupRes.deletions, equals(1));
      expect(missingDupRes.accuracy, closeTo((5 / 6) * 100.0, 0.01));
    });

    test('Contractions are preserved during word tokenization', () {
      final tokens = DigitalInkService.tokenizeWords("  Don't   stop,  believe! ");
      expect(tokens, equals(["don't", 'stop', 'believe']));
    });
  });

  group('5. DrawingCanvas Stylus, Palm Guard & PointerCancel Widget Tests', () {
    testWidgets('Commits complete stylus stroke including pointerUp position', (tester) async {
      final key = GlobalKey<DrawingCanvasState>();
      final controller = ScreenshotController();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 400,
              child: DrawingCanvas(
                key: key,
                screenshotController: controller,
                strictStylusMode: true,
              ),
            ),
          ),
        ),
      );

      final gesture = await tester.startGesture(
        const Offset(100, 120),
        kind: PointerDeviceKind.stylus,
        pointer: 1,
      );
      await gesture.moveTo(const Offset(140, 130));
      await gesture.moveTo(const Offset(180, 140));
      await gesture.up();
      await tester.pump();

      expect(key.currentState!.strokes.length, equals(1));
      expect(key.currentState!.strokes.first.points.length, greaterThanOrEqualTo(3));
    });

    testWidgets('pointerCancel commits captured points instead of discarding stroke', (tester) async {
      final key = GlobalKey<DrawingCanvasState>();
      final controller = ScreenshotController();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 400,
              child: DrawingCanvas(
                key: key,
                screenshotController: controller,
                strictStylusMode: true,
              ),
            ),
          ),
        ),
      );

      final gesture = await tester.startGesture(
        const Offset(120, 120),
        kind: PointerDeviceKind.stylus,
        pointer: 7,
      );
      await gesture.moveTo(const Offset(160, 150));
      await gesture.cancel();
      await tester.pump();

      expect(key.currentState!.strokes.length, equals(1));
      expect(key.currentState!.strokes.first.points.length, greaterThanOrEqualTo(2));
    });

    testWidgets('Ignores secondary concurrent pointer without dropping active stroke', (tester) async {
      final key = GlobalKey<DrawingCanvasState>();
      final controller = ScreenshotController();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 400,
              child: DrawingCanvas(
                key: key,
                screenshotController: controller,
                strictStylusMode: false,
              ),
            ),
          ),
        ),
      );

      final p1 = await tester.startGesture(
        const Offset(100, 100),
        kind: PointerDeviceKind.stylus,
        pointer: 10,
      );
      await p1.moveTo(const Offset(140, 110));

      // Accidental second pointer presses and releases mid-stroke
      final p2 = await tester.startGesture(
        const Offset(500, 300),
        kind: PointerDeviceKind.touch,
        pointer: 11,
      );
      await p2.moveTo(const Offset(520, 310));
      await p2.up();

      // Primary stylus finishes
      await p1.moveTo(const Offset(180, 120));
      await p1.up();
      await tester.pump();

      expect(key.currentState!.strokes.length, equals(1));
      // Account for DrawingCanvas's 1.5px Container border around the inner Listener
      expect(key.currentState!.strokes.first.points.last.x, closeTo(178.5, 1.0));
    });

    testWidgets('Palm Guard rejects touch when ON and allows touch when OFF', (tester) async {
      final key = GlobalKey<DrawingCanvasState>();
      final controller = ScreenshotController();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 400,
              child: DrawingCanvas(
                key: key,
                screenshotController: controller,
                strictStylusMode: true,
              ),
            ),
          ),
        ),
      );

      final touch1 = await tester.startGesture(
        const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        pointer: 20,
      );
      await touch1.moveTo(const Offset(160, 120));
      await touch1.up();
      await tester.pump();
      expect(key.currentState!.strokes.length, equals(0));

      // Now turn Palm Guard OFF
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              height: 400,
              child: DrawingCanvas(
                key: key,
                screenshotController: controller,
                strictStylusMode: false,
              ),
            ),
          ),
        ),
      );

      final touch2 = await tester.startGesture(
        const Offset(100, 100),
        kind: PointerDeviceKind.touch,
        pointer: 21,
      );
      await touch2.moveTo(const Offset(160, 120));
      await touch2.up();
      await tester.pump();
      expect(key.currentState!.strokes.length, equals(1));
    });

    testWidgets('Canvas resizing preserves captured stroke coordinates intact', (tester) async {
      final key = GlobalKey<DrawingCanvasState>();
      final controller = ScreenshotController();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 1000,
              height: 500,
              child: DrawingCanvas(
                key: key,
                screenshotController: controller,
                strictStylusMode: true,
              ),
            ),
          ),
        ),
      );

      final g = await tester.startGesture(
        const Offset(200, 200),
        kind: PointerDeviceKind.stylus,
        pointer: 30,
      );
      await g.moveTo(const Offset(350, 220));
      await g.up();
      await tester.pump();

      final beforeX = key.currentState!.strokes.first.points.first.x;
      final beforeY = key.currentState!.strokes.first.points.first.y;

      // Resize container (e.g. window resize or result card expanding above canvas)
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 700,
              height: 320,
              child: DrawingCanvas(
                key: key,
                screenshotController: controller,
                strictStylusMode: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(key.currentState!.strokes.first.points.first.x, equals(beforeX));
      expect(key.currentState!.strokes.first.points.first.y, equals(beforeY));
    });
  });
}
