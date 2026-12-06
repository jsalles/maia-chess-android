part of '../main.dart';

typedef DrillStockfishEvaluator = Future<StockfishReview> Function(String fen);
typedef DrillMaiaPolicyEvaluator =
    Future<List<double>?> Function(List<String> positions, int elo);

/// Runs Stockfish over a finished drill, then classifies the moves with the
/// same pipeline as Game Review. Maia ratings are scored separately so the
/// report can appear before the slower rating estimate finishes.
class DrillAnalyzer {
  DrillAnalyzer({
    this.evaluator,
    this.maiaPolicyEvaluator,
    this.quality = GameAnalysisQuality.fast,
    this.useMoveHistory = false,
    this.throttle,
  });

  final DrillStockfishEvaluator? evaluator;

  /// Awaited before each engine request so background work yields to play.
  final Future<void> Function()? throttle;
  final DrillMaiaPolicyEvaluator? maiaPolicyEvaluator;
  final GameAnalysisQuality quality;
  final bool useMoveHistory;
  final MaiaInferenceScope _scope = MaiaInferenceScope();
  MoveClassificationJob? _job;
  bool _cancelled = false;

  void cancel() {
    _cancelled = true;
    _scope.invalidate();
    StockfishAnalyzer.instance.cancel(_scope);
    _job?.cancel();
  }

  Future<DrillReport?> analyze(
    DrillRecord record, {
    void Function(int completed, int total)? onProgress,
  }) async {
    if (!record.hasMoves) return null;
    final start = record.startPly;
    final positions = List<String>.unmodifiable(
      record.positions.sublist(start),
    );
    final uciMoves = List<String>.unmodifiable(record.uciMoves.sublist(start));
    final sanMoves = List<String>.unmodifiable(record.sanMoves.sublist(start));
    final analysisSession = Object();
    final evaluate =
        evaluator ??
        (String fen) => StockfishAnalyzer.instance.evaluate(
          fen,
          scope: _scope,
          background: true,
          gameAnalysisQuality: quality,
          analysisSession: analysisSession,
        );
    final scores = <StockfishReview>[];
    for (final fen in positions) {
      await throttle?.call();
      if (_cancelled) return null;
      scores.add(await evaluate(fen));
      onProgress?.call(scores.length, positions.length);
    }
    if (_cancelled) return null;
    // Same classifier inputs as Game Review, including the Brilliant
    // exchange model; injected test engines classify by thresholds only.
    final exchangeModel = evaluator == null
        ? await OpenBrillyFinderAssets.load()
        : null;
    if (_cancelled) return null;
    var materialCache = <String, int>{};
    if (evaluator == null) {
      // Match Game Review: confirm provisional standout moves with a deeper
      // search before publishing the final classification.
      final provisional = MoveClassifier.startOffMainIsolate(
        scores: scores,
        positions: positions,
        uciMoves: uciMoves,
        requireReliableComparisons: false,
        exchangeModelJson: exchangeModel,
      );
      _job = provisional;
      final List<ClassifiedMove> provisionalMoves;
      try {
        provisionalMoves = await provisional.result;
        materialCache = provisional.materialCache;
      } finally {
        await provisional.terminated;
        _job = null;
      }
      if (_cancelled) return null;
      final confirmed = await StockfishAnalyzer.instance.confirmAnnotations(
        quality: quality,
        scores: scores,
        positions: positions,
        uciMoves: uciMoves,
        classifiedMoves: provisionalMoves,
        scope: _scope,
        isCurrent: () => !_cancelled,
      );
      scores
        ..clear()
        ..addAll(confirmed);
    }
    if (_cancelled) return null;
    final job = MoveClassifier.startOffMainIsolate(
      scores: scores,
      positions: positions,
      uciMoves: uciMoves,
      materialCache: materialCache,
      exchangeModelJson: exchangeModel,
    );
    _job = job;
    final List<ClassifiedMove> classifications;
    try {
      classifications = await job.result;
    } finally {
      await job.terminated;
      _job = null;
    }
    if (_cancelled) return null;
    return DrillReport(
      positions: positions,
      uciMoves: uciMoves,
      sanMoves: sanMoves,
      playerIsWhite: record.playerIsWhite,
      scores: List.unmodifiable(scores),
      classifications: classifications,
    );
  }

  /// Scores every player move under each Maia rating. Uses the full game
  /// history, including the preset line, as Maia's move-history input.
  Future<DrillRatingEstimate?> estimateRating(
    DrillRecord record, {
    List<int>? ratings,
    void Function(int completed, int total)? onProgress,
  }) async {
    if (!record.hasMoves) return null;
    final positions = record.positions;
    final levels = ratings ?? drillRatingEstimateRatings;
    final plies = [
      for (var ply = record.startPly + 1; ply < positions.length; ply++)
        if ((positions[ply - 1].split(' ')[1] == 'w') == record.playerIsWhite)
          ply,
    ];
    if (plies.isEmpty) return null;
    final policy = maiaPolicyEvaluator ?? _predict;
    final probabilities = {for (final rating in levels) rating: <double>[]};
    final total = plies.length * levels.length;
    var completed = 0;
    for (final ply in plies) {
      final history = positions.sublist(0, ply);
      final before = drillPosition(history.last);
      final played = record.uciMoves[ply - 1];
      for (final rating in levels) {
        await throttle?.call();
        if (_cancelled) return null;
        final logits = await policy(history, rating);
        if (_cancelled) return null;
        completed++;
        if (logits != null && logits.length == 4352) {
          probabilities[rating]!.add(
            MaiaEncoding.legalMoveProbabilities(before, logits)
                    .where((candidate) => candidate.uci == played)
                    .firstOrNull
                    ?.probability ??
                0,
          );
        }
        onProgress?.call(completed, total);
      }
    }
    return estimateDrillRating(probabilities);
  }

  Future<List<double>?> _predict(List<String> positions, int elo) async {
    final tokens = MaiaEncoding.historicalTokens(
      positions,
      useMoveHistory: useMoveHistory,
    );
    // No replaceable scope: each request supersedes the previous one in a
    // scope, which would cancel this sequential batch against itself.
    final response = await MaiaInferenceQueue.predict({
      'tokens': tokens,
      'selfElo': elo,
      'opponentElo': elo,
    });
    if (response == null || response.any((value) => !value.isFinite)) {
      return null;
    }
    return response.toList(growable: false);
  }
}

enum DrillAnalysisPhase { queued, stockfish, rating, failed }

class DrillAnalysisProgress {
  const DrillAnalysisProgress(this.phase, {this.completed = 0, this.total = 0});

  final DrillAnalysisPhase phase;
  final int completed;
  final int total;
}

/// Analyzes finished drills in the background, one at a time, and stores the
/// report and rating estimate in drill history as each part finishes. Pages
/// listen to it rather than running their own analysis, so a drill is only
/// analyzed once however it is opened.
class DrillAnalysisService extends ChangeNotifier {
  DrillAnalysisService._();

  static final DrillAnalysisService instance = DrillAnalysisService._();

  /// Tests replace the engines; null uses Stockfish and Maia.
  DrillAnalyzer Function(GameAnalysisQuality quality, bool useMoveHistory)?
  analyzerFactory;

  /// Widget tests turn this off to keep records queued without starting
  /// engine isolates inside the fake-async test zone.
  @visibleForTesting
  bool autoRun = true;

  final Map<String, DrillRecord> _records = {};
  final Map<String, DrillAnalysisProgress> _progress = {};
  final List<String> _queue = [];
  String? _running;
  DrillRecord? _runningRecord;
  DrillAnalyzer? _analyzer;
  int _gameplayBusy = 0;
  Completer<void>? _gameplayIdle;

  /// Latest known version of [id], including results not yet re-read from
  /// storage.
  DrillRecord? record(String id) => _records[id];

  DrillAnalysisProgress? progress(String id) => _progress[id];

  /// Called around Maia's moves in a drill: background engine work waits so
  /// the next reply is not queued behind it.
  void gameplayStarted() => _gameplayBusy++;

  void gameplayFinished() {
    if (_gameplayBusy > 0) _gameplayBusy--;
    if (_gameplayBusy == 0) {
      _gameplayIdle?.complete();
      _gameplayIdle = null;
    }
  }

  Future<void> _waitForGameplay() async {
    while (_gameplayBusy > 0) {
      await (_gameplayIdle ??= Completer<void>()).future;
    }
  }

  /// Queues [record] for whatever analysis it is missing. A newer save of a
  /// drill being analyzed (after Keep playing) restarts its analysis.
  void enqueue(DrillRecord record, {bool urgent = false}) {
    final known = _records[record.id];
    var current = record;
    if (known != null && known.sameMoves(record)) {
      // Keep whichever copy already has more results.
      current = known;
      if (!current.analyzed && record.analyzed) {
        current = current.withAnalysis(record.report!);
      }
      if (!current.ratingAttempted && record.ratingAttempted) {
        current = current.withRating(record.rating);
      }
    }
    _records[record.id] = current;
    if (current.complete) {
      _progress.remove(record.id);
      notifyListeners();
      return;
    }
    if (_running == record.id) {
      if (_runningRecord != null && _runningRecord!.sameMoves(current)) return;
      _analyzer?.cancel();
    }
    _queue.remove(record.id);
    if (urgent) {
      _queue.insert(0, record.id);
    } else {
      _queue.add(record.id);
    }
    if (_progress[record.id]?.phase != DrillAnalysisPhase.stockfish &&
        _progress[record.id]?.phase != DrillAnalysisPhase.rating) {
      _progress[record.id] = const DrillAnalysisProgress(
        DrillAnalysisPhase.queued,
      );
    }
    notifyListeners();
    unawaited(_pump());
  }

  void _setProgress(String id, DrillAnalysisProgress progress) {
    _progress[id] = progress;
    notifyListeners();
  }

  Future<void> _pump() async {
    if (_running != null || !autoRun) return;
    while (_queue.isNotEmpty) {
      final id = _queue.removeAt(0);
      final record = _records[id];
      if (record == null || record.complete) continue;
      _running = id;
      _runningRecord = record;
      try {
        await _run(record);
      } catch (error, stackTrace) {
        unawaited(AppDiagnostics.record('drill-analysis', error, stackTrace));
        if (_records[id]?.sameMoves(record) == true) {
          _setProgress(id, const DrillAnalysisProgress(DrillAnalysisPhase.failed));
        }
      } finally {
        _running = null;
        _runningRecord = null;
        _analyzer = null;
      }
    }
  }

  Future<void> _run(DrillRecord record) async {
    final settings = await _settings();
    final analyzer = (analyzerFactory ?? _defaultAnalyzer)(
      settings.quality,
      settings.useMoveHistory,
    );
    _analyzer = analyzer;
    var current = record;
    if (!current.analyzed) {
      _setProgress(
        record.id,
        const DrillAnalysisProgress(DrillAnalysisPhase.stockfish),
      );
      final DrillReport? report;
      try {
        report = await analyzer.analyze(
          current,
          onProgress: (completed, total) => _setProgress(
            record.id,
            DrillAnalysisProgress(
              DrillAnalysisPhase.stockfish,
              completed: completed,
              total: total,
            ),
          ),
        );
      } on AnalysisCancelled {
        return;
      } on MoveClassificationCancelled {
        return;
      }
      if (report == null || !_isLatest(current)) return;
      final finished = report;
      current = current.withAnalysis(finished);
      _records[record.id] = current;
      notifyListeners();
      await _store(current, (stored) => stored.withAnalysis(finished));
    }
    if (!current.ratingAttempted) {
      _setProgress(
        record.id,
        const DrillAnalysisProgress(DrillAnalysisPhase.rating),
      );
      final estimate = await analyzer.estimateRating(
        current,
        onProgress: (completed, total) => _setProgress(
          record.id,
          DrillAnalysisProgress(
            DrillAnalysisPhase.rating,
            completed: completed,
            total: total,
          ),
        ),
      );
      if (!_isLatest(current) || analyzer._cancelled) return;
      current = current.withRating(estimate);
      _records[record.id] = current;
      _progress.remove(record.id);
      notifyListeners();
      await _store(current, (stored) => stored.withRating(estimate));
    }
    _progress.remove(record.id);
    notifyListeners();
  }

  bool _isLatest(DrillRecord record) =>
      _records[record.id]?.sameMoves(record) == true;

  Future<void> _store(
    DrillRecord record,
    DrillRecord Function(DrillRecord stored) update,
  ) async {
    try {
      await DrillStore.updateRecord(
        record.id,
        (stored) => stored.sameMoves(record) ? update(stored) : null,
      );
    } catch (error, stackTrace) {
      unawaited(AppDiagnostics.record('drill-analysis-store', error, stackTrace));
    }
  }

  DrillAnalyzer _defaultAnalyzer(
    GameAnalysisQuality quality,
    bool useMoveHistory,
  ) => DrillAnalyzer(
    quality: quality,
    useMoveHistory: useMoveHistory,
    throttle: _waitForGameplay,
  );

  Future<({GameAnalysisQuality quality, bool useMoveHistory})>
  _settings() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final quality = preferences.get(gameAnalysisQualityPreferenceKey);
      final history = preferences.get('maiaUseMoveHistoryV1');
      return (
        quality: GameAnalysisQuality.fromStoredName(
          quality is String ? quality : null,
        ),
        useMoveHistory: history is bool && history,
      );
    } catch (error, stackTrace) {
      unawaited(AppDiagnostics.record('drill-analysis-settings', error, stackTrace));
      return (quality: GameAnalysisQuality.fast, useMoveHistory: false);
    }
  }

  @visibleForTesting
  void resetForTest() {
    _analyzer?.cancel();
    _records.clear();
    _progress.clear();
    _queue.clear();
    _running = null;
    _runningRecord = null;
    _analyzer = null;
    _gameplayBusy = 0;
    _gameplayIdle = null;
    analyzerFactory = null;
    autoRun = true;
  }
}
