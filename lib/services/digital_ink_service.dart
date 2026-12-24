import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:google_mlkit_digital_ink_recognition/google_mlkit_digital_ink_recognition.dart'
    as mlkit;
import '../models/handwriting_stroke.dart';
import '../models/stroke_point.dart';

/// Honest status outcome of a handwriting recognition request.
enum RecognitionStatus {
  success,
  emptyCanvas,
  noTextRecognized,
  modelUnavailable,
  networkError,
  timeout,
}

/// Operation type produced by Wagner–Fischer / Levenshtein alignment.
enum WordAlignmentOpType {
  match,
  substitution,
  insertion,
  deletion,
}

/// Single aligned token pair between target sentence and recognized text.
class WordAlignmentOp {
  final WordAlignmentOpType type;
  final String? targetWord;
  final String? recognizedWord;

  const WordAlignmentOp({
    required this.type,
    this.targetWord,
    this.recognizedWord,
  });

  Map<String, dynamic> toJson() => {
        'type': type.name,
        'targetWord': targetWord,
        'recognizedWord': recognizedWord,
      };
}

/// Character-level Wagner–Fischer / Levenshtein alignment metrics.
class CharacterAlignmentResult {
  final int distance;
  final int matches;
  final int insertions;
  final int deletions;
  final int substitutions;
  final double accuracy;

  const CharacterAlignmentResult({
    required this.distance,
    required this.matches,
    required this.insertions,
    required this.deletions,
    required this.substitutions,
    required this.accuracy,
  });
}

/// Word-level Wagner–Fischer / Levenshtein alignment metrics and edit ops.
class WordAlignmentResult {
  final int distance;
  final int matches;
  final int insertions;
  final int deletions;
  final int substitutions;
  final double accuracy;
  final List<WordAlignmentOp> ops;

  const WordAlignmentResult({
    required this.distance,
    required this.matches,
    required this.insertions,
    required this.deletions,
    required this.substitutions,
    required this.accuracy,
    required this.ops,
  });
}

/// Detailed result returned by [DigitalInkService.recognizeStrokesDetailed].
class RecognitionResult {
  final String text;
  final RecognitionStatus status;
  final String engine;
  final String? errorMessage;
  final int chunksProcessed;
  final int chunksFailed;
  final int totalPointsSent;

  const RecognitionResult({
    required this.text,
    required this.status,
    required this.engine,
    this.errorMessage,
    this.chunksProcessed = 0,
    this.chunksFailed = 0,
    this.totalPointsSent = 0,
  });

  bool get isSuccess => status == RecognitionStatus.success && text.isNotEmpty;
  bool get isPartial => chunksProcessed > 0 && chunksFailed > 0;
}

/// Internal bounding box helper for stroke segmentation.
class _StrokeItem {
  final HandwritingStroke stroke;
  final double minX;
  final double maxX;
  final double minY;
  final double maxY;

  const _StrokeItem({
    required this.stroke,
    required this.minX,
    required this.maxX,
    required this.minY,
    required this.maxY,
  });

  double get width => maxX - minX;
  double get height => maxY - minY;
  double get centerX => (minX + maxX) * 0.5;
  double get centerY => (minY + maxY) * 0.5;
  int get pointCount => stroke.points.length;

  factory _StrokeItem.fromStroke(HandwritingStroke s) {
    double minX = double.infinity;
    double maxX = double.negativeInfinity;
    double minY = double.infinity;
    double maxY = double.negativeInfinity;
    for (final p in s.points) {
      if (p.x < minX) minX = p.x;
      if (p.x > maxX) maxX = p.x;
      if (p.y < minY) minY = p.y;
      if (p.y > maxY) maxY = p.y;
    }
    return _StrokeItem(
      stroke: s,
      minX: minX,
      maxX: maxX,
      minY: minY,
      maxY: maxY,
    );
  }
}

/// High-precision handwriting OCR service wrapping:
/// - On-device Google ML Kit Digital Ink Recognition on Android/iOS native platforms.
/// - Segmented Google Digital Ink Web API on browsers & tablets.
///
/// Web recognition architecture:
/// - Google Input Tools' single-request neural decoder truncates/degrades sentences
///   once a single request exceeds ~600–800 coordinate points (easily hit by 120–240 Hz
///   styluses writing normal sentences or multi-line notes).
/// - We therefore segment ink top-to-bottom into lines, attach diacritics/punctuation to
///   their parent line, and split long lines strictly at natural horizontal word gaps so
///   each API request stays comfortably below the decoder's truncation limit while
///   preserving 100% of original stroke geometry and extra/additional words.
/// - Each chunk is translated into an origin-normalized, padded `writing_guide` bounding
///   box with strictly monotonic relative timestamps.
/// - No target-sentence fabrication or bias is applied to web candidate selection.
class DigitalInkService {
  static final DigitalInkService _instance = DigitalInkService._internal();
  factory DigitalInkService() => _instance;
  DigitalInkService._internal();

  static const int maxPointsPerChunk = 420;
  static const int maxStrokesPerChunk = 45;
  static const int maxPointsPerSingleRequest = 500;
  static const int maxConcurrentRequests = 3;
  static const Duration defaultRequestTimeout = Duration(seconds: 10);

  static const String _googleDirectUrl =
      'https://www.google.com/inputtools/request?ime=handwriting&app=mobilesearch&cs=1&oe=UTF-8';
  static const String _googleAltUrl =
      'https://inputtools.google.com/request?ime=handwriting&app=mobilesearch&cs=1&oe=UTF-8';

  final String _languageCode = 'en';
  mlkit.DigitalInkRecognizer? _recognizer;
  final mlkit.DigitalInkRecognizerModelManager _modelManager =
      mlkit.DigitalInkRecognizerModelManager();

  bool _isModelReady = false;
  bool _isDownloading = false;
  String _lastUsedEngine = 'Google Digital Ink';
  String? _lastErrorMessage;

  bool get isModelReady => _isModelReady;
  bool get isDownloading => _isDownloading;
  String get lastUsedEngine => _lastUsedEngine;
  String? get lastErrorMessage => _lastErrorMessage;

  /// Initializes the recognizer and downloads model if not present.
  Future<void> initialize() async {
    if (kIsWeb) {
      _isModelReady = true;
      _isDownloading = false;
      _lastErrorMessage = null;
      debugPrint(
        '[DigitalInkService] Web environment detected. Ready with segmented Google Digital Ink Web API.',
      );
      return;
    }

    try {
      _recognizer = mlkit.DigitalInkRecognizer(languageCode: _languageCode);
      final isDownloaded = await _modelManager.isModelDownloaded(_languageCode);

      if (!isDownloaded) {
        _isDownloading = true;
        debugPrint('[DigitalInkService] Downloading ML Kit language model: $_languageCode');
        final success = await _modelManager.downloadModel(_languageCode);
        _isDownloading = false;
        _isModelReady = success;
        debugPrint('[DigitalInkService] Model download finished: $success');
      } else {
        _isModelReady = true;
        debugPrint('[DigitalInkService] ML Kit language model already ready.');
      }
    } catch (e) {
      debugPrint('[DigitalInkService] Error initializing ML Kit: $e');
      _isModelReady = false;
      _isDownloading = false;
      _lastErrorMessage = 'Model initialization failed: $e';
    }
  }

  /// Resolves web API endpoints in optimal order for the current origin.
  /// - Localhost dev server (`server.js`) tries same-origin `/api/handwriting` first.
  /// - HTTPS production origins (e.g. GitHub Pages, Vercel, Cloudflare Pages) try
  ///   Google Input Tools directly first (supports `Access-Control-Allow-Origin: *`),
  ///   then the alternate Google host, then same-origin `/api/handwriting` proxy.
  /// - Never attempts `http://localhost:8080` from an HTTPS web origin (avoids mixed
  ///   content blocks and 8-second stalls).
  static List<Uri> resolveWebEndpoints({
    Uri? currentBaseUri,
    bool? isWebOverride,
  }) {
    final base = currentBaseUri ?? Uri.base;
    final host = base.host.toLowerCase();
    final isLocalHost =
        host == 'localhost' || host == '127.0.0.1' || host == '::1';
    final isWebEnv = isWebOverride ?? kIsWeb;

    if (isWebEnv) {
      if (isLocalHost) {
        return [
          Uri.parse('/api/handwriting'),
          Uri.parse(_googleDirectUrl),
          Uri.parse(_googleAltUrl),
        ];
      }
      return [
        Uri.parse(_googleDirectUrl),
        Uri.parse(_googleAltUrl),
        Uri.parse('/api/handwriting'),
      ];
    }

    return [
      Uri.parse(_googleDirectUrl),
      Uri.parse(_googleAltUrl),
      Uri.parse('http://localhost:8080/api/handwriting'),
    ];
  }

  /// Segments strokes into top-to-bottom horizontal writing lines.
  /// Diacritics (dots on `i`/`j`) and punctuation are attached to the nearest line
  /// so they never split into phantom lines. Baseline drift across a single line is
  /// tolerated by comparing against horizontally adjacent strokes on each line.
  static List<List<HandwritingStroke>> segmentIntoLines(
    List<HandwritingStroke> strokes,
  ) {
    final items = strokes
        .where((s) => s.points.isNotEmpty)
        .map(_StrokeItem.fromStroke)
        .toList();
    if (items.isEmpty) return const [];
    if (items.length == 1) return [[items.first.stroke]];

    // Estimate median height using non-tiny strokes so dots do not collapse median.
    final nonTinyHeights = items
        .map((it) => it.height)
        .where((h) => h >= 6.0)
        .toList()
      ..sort();
    final double medH = nonTinyHeights.isNotEmpty
        ? nonTinyHeights[nonTinyHeights.length ~/ 2]
        : 28.0;

    final double primaryMinH = math.max(6.0, medH * 0.35);
    final double primaryMinW = math.max(8.0, medH * 0.40);

    final primary = <_StrokeItem>[];
    final diacritics = <_StrokeItem>[];
    for (final it in items) {
      if (it.height >= primaryMinH || it.width >= primaryMinW) {
        primary.add(it);
      } else {
        diacritics.add(it);
      }
    }

    // If all strokes are tiny (e.g., user only drew dots/short marks), treat as 1 line.
    if (primary.isEmpty) {
      items.sort((a, b) => a.minX.compareTo(b.minX));
      return [items.map((it) => it.stroke).toList()];
    }

    // Sort primary strokes top-to-bottom by centerY, then left-to-right.
    primary.sort((a, b) {
      final cmp = a.centerY.compareTo(b.centerY);
      return cmp != 0 ? cmp : a.minX.compareTo(b.minX);
    });

    final lineThreshold = math.max(24.0, medH * 0.72);
    final lines = <List<_StrokeItem>>[];

    for (final item in primary) {
      int bestLineIdx = -1;
      double bestScore = double.infinity;

      for (int li = 0; li < lines.length; li++) {
        final line = lines[li];
        // Compute line Y center & check vertical overlap against nearby strokes in X.
        double sumY = 0;
        double lineMinY = double.infinity;
        double lineMaxY = double.negativeInfinity;
        _StrokeItem? nearestX;
        double minXDist = double.infinity;

        for (final other in line) {
          sumY += other.centerY;
          if (other.minY < lineMinY) lineMinY = other.minY;
          if (other.maxY > lineMaxY) lineMaxY = other.maxY;
          final xDist = item.centerX < other.minX
              ? other.minX - item.centerX
              : (item.centerX > other.maxX ? item.centerX - other.maxX : 0.0);
          if (xDist < minXDist) {
            minXDist = xDist;
            nearestX = other;
          }
        }

        final avgCenterY = sumY / line.length;
        final verticalOverlap =
            math.min(item.maxY, lineMaxY) - math.max(item.minY, lineMinY);
        final minStrokeH = math.min(item.height, math.max(8.0, medH));
        final overlapRatio = verticalOverlap / math.max(1.0, minStrokeH);
        final refY = (nearestX != null && minXDist < medH * 3.0)
            ? (nearestX.centerY * 0.65 + avgCenterY * 0.35)
            : avgCenterY;
        final centerDist = (item.centerY - refY).abs();

        // Strong vertical overlap or close centerY belongs to the same line.
        final sameLine =
            centerDist <= lineThreshold || overlapRatio >= 0.45;
        if (sameLine && centerDist < bestScore) {
          bestScore = centerDist;
          bestLineIdx = li;
        }
      }

      if (bestLineIdx >= 0) {
        lines[bestLineIdx].add(item);
      } else {
        lines.add([item]);
      }
    }

    // Attach each diacritic/punctuation stroke to the best matching line.
    for (final dot in diacritics) {
      int bestLineIdx = 0;
      double bestDist = double.infinity;

      for (int li = 0; li < lines.length; li++) {
        final line = lines[li];
        // Prefer a line containing a stroke close horizontally (e.g. stem of 'i'/'j').
        double minHorizVertScore = double.infinity;
        double sumY = 0;
        for (final other in line) {
          sumY += other.centerY;
          final xGap = dot.centerX < other.minX
              ? other.minX - dot.centerX
              : (dot.centerX > other.maxX ? dot.centerX - other.maxX : 0.0);
          final yGap = dot.centerY < other.minY
              ? other.minY - dot.centerY
              : (dot.centerY > other.maxY ? dot.centerY - other.maxY : 0.0);
          if (xGap <= medH * 1.4) {
            final score = yGap + xGap * 0.5;
            if (score < minHorizVertScore) {
              minHorizVertScore = score;
            }
          }
        }
        final avgY = sumY / line.length;
        final dist = minHorizVertScore.isFinite
            ? minHorizVertScore
            : (dot.centerY - avgY).abs() + medH * 1.5;
        if (dist < bestDist) {
          bestDist = dist;
          bestLineIdx = li;
        }
      }

      lines[bestLineIdx].add(dot);
    }

    // Sort lines top-to-bottom by median centerY.
    double medianCenterY(List<_StrokeItem> line) {
      final ys = line.map((it) => it.centerY).toList()..sort();
      return ys[ys.length ~/ 2];
    }

    lines.sort((a, b) => medianCenterY(a).compareTo(medianCenterY(b)));

    return lines
        .map((line) {
          line.sort((a, b) => a.minX.compareTo(b.minX));
          return line.map((it) => it.stroke).toList();
        })
        .toList();
  }

  /// Splits a single horizontal line into chunks that stay within
  /// [maxPoints] and [maxStrokes], always preferring natural horizontal word gaps
  /// so letters and words are never sliced mid-word.
  static List<List<HandwritingStroke>> chunkLineStrokes(
    List<HandwritingStroke> lineStrokes, {
    int maxPoints = maxPointsPerChunk,
    int maxStrokes = maxStrokesPerChunk,
  }) {
    final items = lineStrokes
        .where((s) => s.points.isNotEmpty)
        .map(_StrokeItem.fromStroke)
        .toList()
      ..sort((a, b) => a.minX.compareTo(b.minX));

    if (items.isEmpty) return const [];

    final totalPts = items.fold<int>(0, (sum, it) => sum + it.pointCount);
    if (totalPts <= maxPoints && items.length <= maxStrokes) {
      return [items.map((it) => it.stroke).toList()];
    }

    // Compute horizontal gaps using running maxRight so dots/crossbars inside letters
    // never produce false split gaps.
    final gaps = <double>[];
    double runningRight = items.first.maxX;
    for (int i = 1; i < items.length; i++) {
      gaps.add(items[i].minX - runningRight);
      if (items[i].maxX > runningRight) runningRight = items[i].maxX;
    }

    final heights = items.map((it) => it.height).where((h) => h >= 4.0).toList()
      ..sort();
    final double medH = heights.isNotEmpty ? heights[heights.length ~/ 2] : 30.0;
    final double wordGapThreshold = math.max(6.0, medH * 0.25);

    final chunks = <List<HandwritingStroke>>[];
    int start = 0;

    while (start < items.length) {
      int pts = 0;
      int end = start;
      while (end < items.length &&
          ((pts + items[end].pointCount <= maxPoints &&
                  (end - start) < maxStrokes) ||
              end == start)) {
        pts += items[end].pointCount;
        end++;
      }

      if (end >= items.length) {
        chunks.add(items.sublist(start).map((it) => it.stroke).toList());
        break;
      }

      // Search backwards inside (start+1..end) for the widest natural word gap.
      int bestSplit = end;
      double bestGap = double.negativeInfinity;
      for (int k = end; k > start; k--) {
        final gap = gaps[k - 1];
        if (gap >= wordGapThreshold && gap > bestGap) {
          bestGap = gap;
          bestSplit = k;
        }
      }

      // Fallback: if no gap exceeded word threshold, choose widest gap in latter half.
      if (bestGap < wordGapThreshold) {
        final halfStart = math.max(start + 1, (start + end) ~/ 2);
        for (int k = end; k >= halfStart; k--) {
          final gap = gaps[k - 1];
          if (gap > bestGap) {
            bestGap = gap;
            bestSplit = k;
          }
        }
      }

      chunks.add(items.sublist(start, bestSplit).map((it) => it.stroke).toList());
      start = bestSplit;
    }

    return chunks;
  }

  /// Scale-relative Ramer–Douglas–Peucker simplification used ONLY on a serialized
  /// API copy when a single unbreakable chunk (e.g. a very long cursive word drawn at
  /// 240 Hz) still exceeds Google Input Tools' per-request point budget.
  /// Never modifies the original [HandwritingStroke] objects.
  static List<StrokePoint> _rdpSimplify(List<StrokePoint> pts, double epsilon) {
    if (pts.length <= 2) return pts;

    final first = pts.first;
    final last = pts.last;
    final dx = last.x - first.x;
    final dy = last.y - first.y;
    final len = math.sqrt(dx * dx + dy * dy);

    double maxDist = -1.0;
    int splitIdx = 0;

    for (int i = 1; i < pts.length - 1; i++) {
      final p = pts[i];
      final double dist;
      if (len < 1e-6) {
        final px = p.x - first.x;
        final py = p.y - first.y;
        dist = math.sqrt(px * px + py * py);
      } else {
        dist = ((dy * p.x - dx * p.y + last.x * first.y - last.y * first.x).abs()) /
            len;
      }
      if (dist > maxDist) {
        maxDist = dist;
        splitIdx = i;
      }
    }

    if (maxDist > epsilon) {
      final left = _rdpSimplify(pts.sublist(0, splitIdx + 1), epsilon);
      final right = _rdpSimplify(pts.sublist(splitIdx), epsilon);
      return [...left.sublist(0, left.length - 1), ...right];
    }

    return [first, last];
  }

  /// Builds an origin-normalized Google Input Tools handwriting payload for a chunk
  /// of strokes. All coordinates are translated strictly inside
  /// `[pad, writing_area_width - pad] × [pad, writing_area_height - pad]`.
  Map<String, dynamic> buildGoogleInputToolsPayload(
    List<HandwritingStroke> strokes, {
    String? preContext,
    int maxPoints = maxPointsPerSingleRequest,
  }) {
    final validStrokes = strokes.where((s) => s.points.isNotEmpty).toList();
    if (validStrokes.isEmpty) {
      return {
        'requests': [
          {
            'writing_guide': {'writing_area_width': 100, 'writing_area_height': 60},
            'ink': <dynamic>[],
            'language': _languageCode,
          }
        ]
      };
    }

    double minX = double.infinity, minY = double.infinity;
    double maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    int totalRawPoints = 0;

    for (final s in validStrokes) {
      totalRawPoints += s.points.length;
      for (final p in s.points) {
        if (p.x < minX) minX = p.x;
        if (p.y < minY) minY = p.y;
        if (p.x > maxX) maxX = p.x;
        if (p.y > maxY) maxY = p.y;
      }
    }

    final spanW = math.max(1.0, maxX - minX);
    final spanH = math.max(1.0, maxY - minY);
    final pad = math.max(16.0, spanH * 0.2);

    // Only thin the serialized API copy if this single unbreakable chunk exceeds
    // Google Input Tools' decoder limit (e.g. a very long single-stroke cursive word).
    List<List<StrokePoint>> serializedStrokes =
        validStrokes.map((s) => s.points).toList();
    if (totalRawPoints > maxPoints) {
      double eps = math.max(0.25, spanH * 0.01);
      for (int attempt = 0; attempt < 8; attempt++) {
        serializedStrokes = serializedStrokes
            .map((pts) => pts.length > 2 ? _rdpSimplify(pts, eps) : pts)
            .toList();
        final currentCount =
            serializedStrokes.fold<int>(0, (sum, pts) => sum + pts.length);
        if (currentCount <= maxPoints) break;
        eps *= 1.5;
      }
    }

    final ink = <List<List<num>>>[];
    num lastT = -1;

    for (final points in serializedStrokes) {
      if (points.isEmpty) continue;
      final xs = <num>[];
      final ys = <num>[];
      final ts = <num>[];

      if (points.length == 1) {
        // Single-point dots ('i', 'j', periods, commas) must stay distinct 2-point taps.
        final p = points.first;
        final x = (p.x - minX + pad).round();
        final y = (p.y - minY + pad).round();
        final startT = lastT < 0 ? 0 : lastT + 20;
        xs.addAll([x, x + 1]);
        ys.addAll([y, y + 1]);
        ts.addAll([startT, startT + 12]);
        lastT = startT + 12;
      } else {
        // Preserve each stroke's internal point-to-point timing deltas while
        // keeping timestamps strictly monotonic across the chunk.
        int strokeStartT = points.first.timestampMs;
        num strokeBaseT = lastT < 0 ? 0 : lastT + 25;
        num prevRelT = strokeBaseT - 1;

        for (int i = 0; i < points.length; i++) {
          final p = points[i];
          final int internalDelta =
              math.max(0, p.timestampMs - strokeStartT).clamp(0, 60000);
          num relT = strokeBaseT + internalDelta;
          if (relT <= prevRelT) {
            relT = prevRelT + 2;
          }
          prevRelT = relT;
          xs.add((p.x - minX + pad).round());
          ys.add((p.y - minY + pad).round());
          ts.add(relT);
        }
        lastT = prevRelT;
      }
      ink.add([xs, ys, ts]);
    }

    final requestObj = <String, dynamic>{
      'writing_guide': {
        'writing_area_width': math.max(100, (spanW + pad * 2).round()),
        'writing_area_height': math.max(60, (spanH + pad * 2).round()),
      },
      'ink': ink,
      'language': _languageCode,
    };

    if (preContext != null && preContext.isNotEmpty) {
      requestObj['pre_context'] = preContext;
    }

    return {
      'requests': [requestObj],
    };
  }

  /// Selects the top candidate without biasing toward a target sentence.
  /// On Android/iOS ML Kit native candidate lists, uses candidate #1 (highest score).
  String _selectTopCandidate(List<dynamic> candidates) {
    for (final c in candidates) {
      final text = c.toString().trim();
      if (text.isNotEmpty) return text;
    }
    return '';
  }

  /// Parses the Google Input Tools JSON response into recognized text.
  /// Returns `null` if the response is malformed or unsuccessful.
  static String? parseGoogleInputToolsResponse(String body) {
    final dynamic decoded = jsonDecode(body);
    if (decoded is! List || decoded.length < 2 || decoded[0] != 'SUCCESS') {
      return null;
    }
    final resultBlock = decoded[1];
    if (resultBlock is! List || resultBlock.isEmpty) {
      return '';
    }

    final segments = <String>[];
    for (final block in resultBlock) {
      if (block is List && block.length > 1) {
        final candidates = block[1];
        if (candidates is List && candidates.isNotEmpty) {
          for (final c in candidates) {
            final text = c.toString().trim();
            if (text.isNotEmpty) {
              segments.add(text);
              break;
            }
          }
        }
      }
    }
    return segments.join(' ').trim();
  }

  /// Performs a single chunk recognition HTTP request with endpoint fallback and 1 retry
  /// on transient failures or timeouts.
  Future<_ChunkCallOutcome> _recognizeChunkViaApi(
    List<HandwritingStroke> chunkStrokes, {
    required http.Client client,
    required List<Uri> endpoints,
    required Duration timeout,
  }) async {
    final payload = buildGoogleInputToolsPayload(chunkStrokes);
    final jsonPayload = jsonEncode(payload);

    final serializedPoints = _countPayloadPoints(payload);
    bool sawTimeout = false;
    String? lastErr;

    for (final endpoint in endpoints) {
      for (int attempt = 0; attempt < 2; attempt++) {
        try {
          final response = await client
              .post(
                endpoint,
                headers: const {'Content-Type': 'application/json'},
                body: jsonPayload,
              )
              .timeout(timeout);

          if (response.statusCode == 200) {
            final parsed = parseGoogleInputToolsResponse(response.body);
            if (parsed != null) {
              return _ChunkCallOutcome(
                text: parsed,
                status: parsed.isNotEmpty
                    ? RecognitionStatus.success
                    : RecognitionStatus.noTextRecognized,
                pointsSent: serializedPoints,
              );
            }
            lastErr = 'Invalid recognition response format';
            break; // Move to next endpoint if response format is bad.
          }

          lastErr = 'HTTP ${response.statusCode} from ${endpoint.host}';
          // Do not retry 4xx errors on the same endpoint (e.g. 404/405 on static host).
          if (response.statusCode >= 400 && response.statusCode < 500) {
            break;
          }
        } on TimeoutException {
          sawTimeout = true;
          lastErr = 'Recognition request timed out (${timeout.inSeconds}s)';
        } catch (err) {
          lastErr = err.toString();
          // Retry once on transient network errors; otherwise switch endpoints.
          if (attempt == 0 && !kIsWeb) {
            await Future<void>.delayed(const Duration(milliseconds: 120));
          } else {
            break;
          }
        }
      }
    }

    return _ChunkCallOutcome(
      text: '',
      status:
          sawTimeout ? RecognitionStatus.timeout : RecognitionStatus.networkError,
      errorMessage: lastErr ?? 'Unable to reach handwriting recognition service',
      pointsSent: serializedPoints,
    );
  }

  int _countPayloadPoints(Map<String, dynamic> payload) {
    try {
      final requests = payload['requests'] as List<dynamic>;
      final ink = (requests.first as Map<String, dynamic>)['ink'] as List<dynamic>;
      int total = 0;
      for (final stroke in ink) {
        total += ((stroke as List<dynamic>).first as List<dynamic>).length;
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// Detailed recognition method returning honest status, error message, and chunk stats.
  ///
  /// [httpClient] and [overrideEndpoints] are optional test hooks for automated regression
  /// testing of network failures, timeouts, malformed responses, and chunking.
  Future<RecognitionResult> recognizeStrokesDetailed(
    List<HandwritingStroke> strokes, {
    String? targetHint,
    http.Client? httpClient,
    List<Uri>? overrideEndpoints,
    Duration timeout = defaultRequestTimeout,
    bool forceWebApi = false,
  }) async {
    final validStrokes = strokes.where((s) => s.points.isNotEmpty).toList();
    if (validStrokes.isEmpty) {
      _lastUsedEngine = 'Google Digital Ink';
      _lastErrorMessage = null;
      return const RecognitionResult(
        text: '',
        status: RecognitionStatus.emptyCanvas,
        engine: 'Google Digital Ink',
      );
    }

    // ── 1. On-device Google ML Kit (Android / iOS native tablets) ────────────
    if (!kIsWeb && !forceWebApi) {
      try {
        _recognizer ??= mlkit.DigitalInkRecognizer(languageCode: _languageCode);

        if (!_isModelReady) {
          await initialize();
        }

        if (!_isModelReady) {
          _lastErrorMessage = 'ML Kit language model "$_languageCode" is unavailable.';
        } else {
          final mlkit.Ink mlkitInk = mlkit.Ink();
          for (final stroke in validStrokes) {
            final mlkitStroke = mlkit.Stroke();
            if (stroke.points.length == 1) {
              final p = stroke.points.first;
              mlkitStroke.points
                  .add(mlkit.StrokePoint(x: p.x, y: p.y, t: p.timestampMs));
              mlkitStroke.points.add(
                mlkit.StrokePoint(
                  x: p.x + 0.5,
                  y: p.y + 0.5,
                  t: p.timestampMs + 10,
                ),
              );
            } else {
              for (final p in stroke.points) {
                mlkitStroke.points.add(
                  mlkit.StrokePoint(x: p.x, y: p.y, t: p.timestampMs),
                );
              }
            }
            mlkitInk.strokes.add(mlkitStroke);
          }

          final candidates = await _recognizer!.recognize(mlkitInk);
          debugPrint(
            '[DigitalInkService] ML Kit returned ${candidates.length} candidates: '
            '${candidates.take(5).map((c) => '"${c.text}"').join(', ')}',
          );

          if (candidates.isNotEmpty) {
            final top = _selectTopCandidate(candidates.map((c) => c.text).toList());
            if (top.isNotEmpty) {
              _lastUsedEngine = 'Google ML Kit (On-Device)';
              _lastErrorMessage = null;
              return RecognitionResult(
                text: top,
                status: RecognitionStatus.success,
                engine: _lastUsedEngine,
                chunksProcessed: 1,
                totalPointsSent:
                    validStrokes.fold<int>(0, (sum, s) => sum + s.points.length),
              );
            }
          }
        }
      } catch (e) {
        debugPrint('[DigitalInkService] On-device ML Kit fallback to Cloud API: $e');
        _lastErrorMessage = 'On-device recognition failed: $e';
      }
    }

    // ── 2. Segmented Google Digital Ink Web API ──────────────────────────────
    final ownsClient = httpClient == null;
    final client = httpClient ?? http.Client();
    final endpoints = overrideEndpoints ?? resolveWebEndpoints();

    try {
      final lines = segmentIntoLines(validStrokes);
      final allChunks = <List<HandwritingStroke>>[];
      for (final line in lines) {
        allChunks.addAll(chunkLineStrokes(line));
      }

      if (allChunks.isEmpty) {
        return const RecognitionResult(
          text: '',
          status: RecognitionStatus.emptyCanvas,
          engine: 'Google Digital Ink (Web Engine)',
        );
      }

      debugPrint(
        '[DigitalInkService] Segmented ${validStrokes.length} strokes into '
        '${lines.length} line(s) and ${allChunks.length} chunk(s).',
      );

      final outcomes = List<_ChunkCallOutcome?>.filled(allChunks.length, null);

      // Process chunks with bounded concurrency to stay fast while avoiding throttling.
      for (int i = 0; i < allChunks.length; i += maxConcurrentRequests) {
        final batchEnd = math.min(i + maxConcurrentRequests, allChunks.length);
        final futures = <Future<void>>[];
        for (int idx = i; idx < batchEnd; idx++) {
          final chunkIndex = idx;
          futures.add(() async {
            outcomes[chunkIndex] = await _recognizeChunkViaApi(
              allChunks[chunkIndex],
              client: client,
              endpoints: endpoints,
              timeout: timeout,
            );
          }());
        }
        await Future.wait(futures);
      }

      final recognizedParts = <String>[];
      int failedCount = 0;
      int totalPointsSent = 0;
      bool sawTimeout = false;
      String? lastError;

      for (final outcome in outcomes) {
        if (outcome == null) continue;
        totalPointsSent += outcome.pointsSent;
        if (outcome.text.isNotEmpty) {
          recognizedParts.add(outcome.text);
        }
        if (outcome.status == RecognitionStatus.timeout ||
            outcome.status == RecognitionStatus.networkError) {
          failedCount++;
          if (outcome.status == RecognitionStatus.timeout) sawTimeout = true;
          lastError ??= outcome.errorMessage;
        }
      }

      final combinedText = recognizedParts
          .join(' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();

      final engineName = kIsWeb
          ? 'Google Digital Ink (Web Engine)'
          : 'Google Digital Ink Cloud';
      _lastUsedEngine = engineName;

      if (combinedText.isNotEmpty && failedCount == 0) {
        _lastErrorMessage = null;
        return RecognitionResult(
          text: combinedText,
          status: RecognitionStatus.success,
          engine: engineName,
          chunksProcessed: allChunks.length,
          chunksFailed: 0,
          totalPointsSent: totalPointsSent,
        );
      }

      if (combinedText.isNotEmpty && failedCount > 0) {
        final msg =
            'Partial recognition: $failedCount of ${allChunks.length} segment(s) failed (${lastError ?? "network error"}). Please retry.';
        _lastErrorMessage = msg;
        return RecognitionResult(
          text: combinedText,
          status: sawTimeout
              ? RecognitionStatus.timeout
              : RecognitionStatus.networkError,
          engine: engineName,
          errorMessage: msg,
          chunksProcessed: allChunks.length,
          chunksFailed: failedCount,
          totalPointsSent: totalPointsSent,
        );
      }

      if (failedCount > 0) {
        final msg = lastError ??
            (sawTimeout
                ? 'Handwriting recognition timed out. Please retry.'
                : 'Could not reach handwriting recognition service. Check your connection and retry.');
        _lastErrorMessage = msg;
        return RecognitionResult(
          text: '',
          status: sawTimeout
              ? RecognitionStatus.timeout
              : RecognitionStatus.networkError,
          engine: engineName,
          errorMessage: msg,
          chunksProcessed: allChunks.length,
          chunksFailed: failedCount,
          totalPointsSent: totalPointsSent,
        );
      }

      _lastErrorMessage = 'No text could be recognized from the strokes.';
      return RecognitionResult(
        text: '',
        status: RecognitionStatus.noTextRecognized,
        engine: engineName,
        errorMessage: _lastErrorMessage,
        chunksProcessed: allChunks.length,
        totalPointsSent: totalPointsSent,
      );
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }

  /// Backward-compatible wrapper returning recognized text only.
  Future<String> recognizeStrokes(
    List<HandwritingStroke> strokes, {
    String? targetHint,
  }) async {
    final result = await recognizeStrokesDetailed(
      strokes,
      targetHint: targetHint,
    );
    return result.text;
  }

  /// Normalizes whitespace gently without removing meaningful characters or words.
  static String normalizeText(String input) {
    return input.trim().replaceAll(RegExp(r'\s+'), ' ');
  }

  /// Tokenizes text into normalized words for Wagner–Fischer word-level alignment.
  /// Preserves internal apostrophes (e.g. `don't`) and hyphens while removing outer
  /// sentence punctuation.
  static List<String> tokenizeWords(String input) {
    final normalized = normalizeText(input);
    if (normalized.isEmpty) return const [];
    final tokens = <String>[];
    for (final raw in normalized.split(' ')) {
      final cleaned = raw
          .toLowerCase()
          .replaceAll(RegExp(r"^[^a-z0-9']+|[^a-z0-9']+$"), '');
      if (cleaned.isNotEmpty) {
        tokens.add(cleaned);
      } else {
        // Preserve standalone symbols/numbers/punctuation tokens if meaningful.
        final fallback = raw.toLowerCase().trim();
        if (fallback.isNotEmpty) tokens.add(fallback);
      }
    }
    return tokens;
  }

  /// Performs character-level Wagner–Fischer / Levenshtein alignment and returns
  /// exact insertions, deletions, substitutions, matches, distance, and accuracy.
  static CharacterAlignmentResult alignCharacters(
    String target,
    String recognized,
  ) {
    final t = normalizeText(target).toLowerCase();
    final r = normalizeText(recognized).toLowerCase();

    if (t.isEmpty && r.isEmpty) {
      return const CharacterAlignmentResult(
        distance: 0,
        matches: 0,
        insertions: 0,
        deletions: 0,
        substitutions: 0,
        accuracy: 100.0,
      );
    }
    if (t.isEmpty) {
      return CharacterAlignmentResult(
        distance: r.length,
        matches: 0,
        insertions: r.length,
        deletions: 0,
        substitutions: 0,
        accuracy: 0.0,
      );
    }
    if (r.isEmpty) {
      return CharacterAlignmentResult(
        distance: t.length,
        matches: 0,
        insertions: 0,
        deletions: t.length,
        substitutions: 0,
        accuracy: 0.0,
      );
    }

    final m = t.length;
    final n = r.length;
    final dp = List.generate(m + 1, (_) => List<int>.filled(n + 1, 0));

    for (int i = 0; i <= m; i++) {
      dp[i][0] = i;
    }
    for (int j = 0; j <= n; j++) {
      dp[0][j] = j;
    }

    for (int i = 1; i <= m; i++) {
      for (int j = 1; j <= n; j++) {
        final cost = t[i - 1] == r[j - 1] ? 0 : 1;
        final del = dp[i - 1][j] + 1;
        final ins = dp[i][j - 1] + 1;
        final sub = dp[i - 1][j - 1] + cost;
        dp[i][j] = math.min(del, math.min(ins, sub));
      }
    }

    // Backtrack for exact edit operation counts.
    int i = m;
    int j = n;
    int matches = 0;
    int insertions = 0;
    int deletions = 0;
    int substitutions = 0;

    while (i > 0 || j > 0) {
      if (i > 0 && j > 0) {
        final cost = t[i - 1] == r[j - 1] ? 0 : 1;
        if (dp[i][j] == dp[i - 1][j - 1] + cost) {
          if (cost == 0) {
            matches++;
          } else {
            substitutions++;
          }
          i--;
          j--;
          continue;
        }
      }
      if (i > 0 && dp[i][j] == dp[i - 1][j] + 1) {
        deletions++;
        i--;
      } else {
        insertions++;
        j--;
      }
    }

    final distance = dp[m][n];
    final maxLen = math.max(m, n);
    final accuracy = (((maxLen - distance) / maxLen) * 100.0).clamp(0.0, 100.0);

    return CharacterAlignmentResult(
      distance: distance,
      matches: matches,
      insertions: insertions,
      deletions: deletions,
      substitutions: substitutions,
      accuracy: accuracy,
    );
  }

  /// Performs word-level Wagner–Fischer / Levenshtein alignment.
  /// Properly accounts for word order, duplicates, missing words (deletions),
  /// extra words beyond target (insertions), and incorrect words (substitutions).
  static WordAlignmentResult alignWords(String target, String recognized) {
    final targetWords = tokenizeWords(target);
    final recognizedWords = tokenizeWords(recognized);

    if (targetWords.isEmpty && recognizedWords.isEmpty) {
      return const WordAlignmentResult(
        distance: 0,
        matches: 0,
        insertions: 0,
        deletions: 0,
        substitutions: 0,
        accuracy: 100.0,
        ops: [],
      );
    }

    if (targetWords.isEmpty) {
      return WordAlignmentResult(
        distance: recognizedWords.length,
        matches: 0,
        insertions: recognizedWords.length,
        deletions: 0,
        substitutions: 0,
        accuracy: 0.0,
        ops: recognizedWords
            .map(
              (w) => WordAlignmentOp(
                type: WordAlignmentOpType.insertion,
                recognizedWord: w,
              ),
            )
            .toList(),
      );
    }

    if (recognizedWords.isEmpty) {
      return WordAlignmentResult(
        distance: targetWords.length,
        matches: 0,
        insertions: 0,
        deletions: targetWords.length,
        substitutions: 0,
        accuracy: 0.0,
        ops: targetWords
            .map(
              (w) => WordAlignmentOp(
                type: WordAlignmentOpType.deletion,
                targetWord: w,
              ),
            )
            .toList(),
      );
    }

    final m = targetWords.length;
    final n = recognizedWords.length;
    final dp = List.generate(m + 1, (_) => List<int>.filled(n + 1, 0));

    for (int i = 0; i <= m; i++) {
      dp[i][0] = i;
    }
    for (int j = 0; j <= n; j++) {
      dp[0][j] = j;
    }

    for (int i = 1; i <= m; i++) {
      for (int j = 1; j <= n; j++) {
        final cost = targetWords[i - 1] == recognizedWords[j - 1] ? 0 : 1;
        final del = dp[i - 1][j] + 1;
        final ins = dp[i][j - 1] + 1;
        final sub = dp[i - 1][j - 1] + cost;
        dp[i][j] = math.min(del, math.min(ins, sub));
      }
    }

    // Backtrack alignment operations.
    int i = m;
    int j = n;
    int matches = 0;
    int insertions = 0;
    int deletions = 0;
    int substitutions = 0;
    final opsReversed = <WordAlignmentOp>[];

    while (i > 0 || j > 0) {
      if (i > 0 && j > 0) {
        final cost = targetWords[i - 1] == recognizedWords[j - 1] ? 0 : 1;
        if (dp[i][j] == dp[i - 1][j - 1] + cost) {
          if (cost == 0) {
            matches++;
            opsReversed.add(
              WordAlignmentOp(
                type: WordAlignmentOpType.match,
                targetWord: targetWords[i - 1],
                recognizedWord: recognizedWords[j - 1],
              ),
            );
          } else {
            substitutions++;
            opsReversed.add(
              WordAlignmentOp(
                type: WordAlignmentOpType.substitution,
                targetWord: targetWords[i - 1],
                recognizedWord: recognizedWords[j - 1],
              ),
            );
          }
          i--;
          j--;
          continue;
        }
      }
      if (i > 0 && dp[i][j] == dp[i - 1][j] + 1) {
        deletions++;
        opsReversed.add(
          WordAlignmentOp(
            type: WordAlignmentOpType.deletion,
            targetWord: targetWords[i - 1],
          ),
        );
        i--;
      } else {
        insertions++;
        opsReversed.add(
          WordAlignmentOp(
            type: WordAlignmentOpType.insertion,
            recognizedWord: recognizedWords[j - 1],
          ),
        );
        j--;
      }
    }

    final distance = dp[m][n];
    final maxWords = math.max(m, n);
    final accuracy =
        (((maxWords - distance) / maxWords) * 100.0).clamp(0.0, 100.0);

    return WordAlignmentResult(
      distance: distance,
      matches: matches,
      insertions: insertions,
      deletions: deletions,
      substitutions: substitutions,
      accuracy: accuracy,
      ops: opsReversed.reversed.toList(),
    );
  }

  /// Calculates character-level accuracy percentage using Wagner–Fischer / Levenshtein distance.
  static double calculateCharacterAccuracy(String target, String recognized) {
    return alignCharacters(target, recognized).accuracy;
  }

  /// Calculates word-level accuracy percentage using Wagner–Fischer / Levenshtein alignment.
  /// Unlike a naive set match, this accounts for order, duplicate words, extra words,
  /// missing words, and substitutions.
  static double calculateWordAccuracy(String target, String recognized) {
    return alignWords(target, recognized).accuracy;
  }

  void dispose() {
    _recognizer?.close();
  }
}

class _ChunkCallOutcome {
  final String text;
  final RecognitionStatus status;
  final String? errorMessage;
  final int pointsSent;

  const _ChunkCallOutcome({
    required this.text,
    required this.status,
    this.errorMessage,
    this.pointsSent = 0,
  });
}
