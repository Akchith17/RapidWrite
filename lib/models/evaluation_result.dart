import 'aesthetic_breakdown_model.dart';
import 'aesthetic_evaluation.dart';
import 'handwriting_metrics.dart';
import 'handwriting_stroke.dart';
import '../services/digital_ink_service.dart';

/// Complete evaluation result returned after submitting a handwritten sample.
/// Encapsulates:
/// 1. Raw / Gross handwriting speed (independent of text content)
/// 2. Text recognition accuracy & alignment (against target sentence)
/// 3. Actual / Net writing speed (speed scaled by accuracy)
/// 4. Holistic aesthetic and neatness evaluation
class EvaluationResult {
  final String targetSentence;
  final String recognizedText;
  final double characterAccuracy;
  final double wordAccuracy;
  final HandwritingMetrics metrics;
  final AestheticEvaluation aesthetic;
  final String? screenshotPath;
  final DateTime timestamp;
  final String ocrEngine;
  final List<HandwritingStroke>? strokes;

  AestheticBreakdown? get aestheticBreakdown => aesthetic.breakdown;

  // Raw / Gross Speed Metrics (pure physical writing speed, regardless of what they wrote)
  final double grossWpm;
  final double grossCpm;

  // Actual / Net Speed Metrics (calculated taking accuracy into account)
  final double netWpm;
  final double netCpm;
  final double effectiveVelocityPxPerSec;
  final double speedPenaltyWpm;
  final int correctCharacterCount;
  final int errorCount;

  // Exact Wagner–Fischer / Levenshtein alignment breakdown
  final int charInsertions;
  final int charDeletions;
  final int charSubstitutions;
  final int wordMatches;
  final int wordInsertions;
  final int wordDeletions;
  final int wordSubstitutions;
  final List<WordAlignmentOp> wordAlignment;

  // Recognition outcome status (for honest failure/retry UX)
  final RecognitionStatus recognitionStatus;
  final String? recognitionErrorMessage;
  final bool isUserCorrected;

  // Adaptive Target Benchmarks (for pacing & speed comparison)
  final int? targetWpm;
  final double? recommendedDurationSec;

  EvaluationResult({
    required this.targetSentence,
    required this.recognizedText,
    required this.characterAccuracy,
    required this.wordAccuracy,
    required this.metrics,
    required this.aesthetic,
    this.screenshotPath,
    required this.timestamp,
    this.strokes,
    String? ocrEngine,
    double? grossWpm,
    double? grossCpm,
    double? netWpm,
    double? netCpm,
    double? effectiveVelocityPxPerSec,
    double? speedPenaltyWpm,
    int? correctCharacterCount,
    int? errorCount,
    int? charInsertions,
    int? charDeletions,
    int? charSubstitutions,
    int? wordMatches,
    int? wordInsertions,
    int? wordDeletions,
    int? wordSubstitutions,
    List<WordAlignmentOp>? wordAlignment,
    RecognitionStatus? recognitionStatus,
    this.recognitionErrorMessage,
    this.isUserCorrected = false,
    this.targetWpm,
    this.recommendedDurationSec,
  })  : ocrEngine = ocrEngine ?? 'Google Digital Ink',
        grossCpm = grossCpm ?? _computeGrossCpm(recognizedText, targetSentence, metrics),
        grossWpm = grossWpm ?? (_computeGrossCpm(recognizedText, targetSentence, metrics) / 5.0),
        netCpm = netCpm ?? (_computeGrossCpm(recognizedText, targetSentence, metrics) * (characterAccuracy / 100.0).clamp(0.0, 1.0)),
        netWpm = netWpm ?? ((_computeGrossCpm(recognizedText, targetSentence, metrics) / 5.0) * (characterAccuracy / 100.0).clamp(0.0, 1.0)),
        effectiveVelocityPxPerSec = effectiveVelocityPxPerSec ?? (metrics.activeVelocityPxPerSec * (characterAccuracy / 100.0).clamp(0.0, 1.0)),
        speedPenaltyWpm = speedPenaltyWpm ?? (((_computeGrossCpm(recognizedText, targetSentence, metrics) / 5.0) * (1.0 - (characterAccuracy / 100.0).clamp(0.0, 1.0))).clamp(0.0, 999.0)),
        correctCharacterCount = correctCharacterCount ?? _computeCharAlignment(targetSentence, recognizedText).matches,
        errorCount = errorCount ?? _computeCharAlignment(targetSentence, recognizedText).distance,
        charInsertions = charInsertions ?? _computeCharAlignment(targetSentence, recognizedText).insertions,
        charDeletions = charDeletions ?? _computeCharAlignment(targetSentence, recognizedText).deletions,
        charSubstitutions = charSubstitutions ?? _computeCharAlignment(targetSentence, recognizedText).substitutions,
        wordMatches = wordMatches ?? _computeWordAlignment(targetSentence, recognizedText).matches,
        wordInsertions = wordInsertions ?? _computeWordAlignment(targetSentence, recognizedText).insertions,
        wordDeletions = wordDeletions ?? _computeWordAlignment(targetSentence, recognizedText).deletions,
        wordSubstitutions = wordSubstitutions ?? _computeWordAlignment(targetSentence, recognizedText).substitutions,
        wordAlignment = wordAlignment ?? _computeWordAlignment(targetSentence, recognizedText).ops,
        recognitionStatus = recognitionStatus ??
            (recognizedText.trim().isNotEmpty
                ? RecognitionStatus.success
                : RecognitionStatus.noTextRecognized);

  static CharacterAlignmentResult _computeCharAlignment(String target, String recognized) {
    return DigitalInkService.alignCharacters(target, recognized);
  }

  static WordAlignmentResult _computeWordAlignment(String target, String recognized) {
    return DigitalInkService.alignWords(target, recognized);
  }

  static double _computeGrossCpm(String recognized, String target, HandwritingMetrics metrics) {
    final text = recognized.trim();
    final int chars = text.isNotEmpty
        ? text.length
        : (metrics.strokeCount > 0
            ? (metrics.strokeCount / 2.2).round().clamp(1, target.length)
            : target.length);

    // Active writing duration in minutes (at least 0.5s to avoid division by zero)
    final double activeMin = (metrics.activeDrawingTimeMs / 60000.0).clamp(0.0083, 999.0);
    return (chars / activeMin).clamp(0.0, 500.0);
  }

  Map<String, dynamic> toJson() => {
        'targetSentence': targetSentence,
        'recognizedText': recognizedText,
        'characterAccuracy': characterAccuracy,
        'wordAccuracy': wordAccuracy,
        'ocrEngine': ocrEngine,
        'grossWpm': grossWpm,
        'grossCpm': grossCpm,
        'netWpm': netWpm,
        'netCpm': netCpm,
        'effectiveVelocityPxPerSec': effectiveVelocityPxPerSec,
        'speedPenaltyWpm': speedPenaltyWpm,
        'correctCharacterCount': correctCharacterCount,
        'errorCount': errorCount,
        'charInsertions': charInsertions,
        'charDeletions': charDeletions,
        'charSubstitutions': charSubstitutions,
        'wordMatches': wordMatches,
        'wordInsertions': wordInsertions,
        'wordDeletions': wordDeletions,
        'wordSubstitutions': wordSubstitutions,
        'wordAlignment': wordAlignment.map((op) => op.toJson()).toList(),
        'recognitionStatus': recognitionStatus.name,
        'recognitionErrorMessage': recognitionErrorMessage,
        'isUserCorrected': isUserCorrected,
        'metrics': metrics.toJson(),
        'aesthetic': aesthetic.toJson(),
        'screenshotPath': screenshotPath,
        'timestamp': timestamp.toIso8601String(),
        'targetWpm': targetWpm,
        'recommendedDurationSec': recommendedDurationSec,
      };
}
