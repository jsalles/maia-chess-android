part of '../main.dart';

const drillQueuePreferenceKey = 'drillQueueV1';
const drillPresetsPreferenceKey = 'drillPresetsV1';
const drillDefaultsPreferenceKey = 'drillDefaultsV1';
const drillHistoryPreferenceKey = 'drillHistoryV2';
const _drillLegacyHistoryPreferenceKey = 'drillHistoryV1';
const drillDefaultTargetMoves = 10;
const drillMaximumTargetMoves = 20;
const drillDefaultEndgamePositions = 5;
const drillMaximumEndgamePositions = 20;
const drillMaximumPresets = 24;
const drillMaximumHistory = 50;
const drillMaximumQueue = 40;

/// Every Maia rating step, matching the website's drill rating estimate.
final drillRatingEstimateRatings = List<int>.unmodifiable([
  for (
    var rating = maiaMinimumRating;
    rating <= maiaMaximumRating;
    rating += maiaRatingStep
  )
    rating,
]);

/// One drill as configured in the setup screen. Opening and custom drills
/// carry their own PGN so saved presets survive dataset changes.
@immutable
class DrillSelection {
  const DrillSelection({
    required this.kind,
    required this.elo,
    this.side = PlayerSide.white,
    this.targetMoves = drillDefaultTargetMoves,
    this.lineId,
    this.openingName,
    this.variationName,
    this.pgn,
    this.endgameCategory,
    this.endgameMotif,
    this.endgameTraits = const [],
    this.positionCount = drillDefaultEndgamePositions,
  });

  final DrillKind kind;
  final int elo;

  /// Ignored for endgames, where the player takes the side to move.
  final PlayerSide side;

  /// Player moves before the drill ends; null plays until the game ends.
  final int? targetMoves;
  final String? lineId;
  final String? openingName;
  final String? variationName;
  final String? pgn;
  final String? endgameCategory;
  final String? endgameMotif;
  final List<EndgameTrait> endgameTraits;
  final int positionCount;

  DrillSelection copyWith({
    int? elo,
    PlayerSide? side,
    int? Function()? targetMoves,
    int? positionCount,
  }) => DrillSelection(
    kind: kind,
    elo: elo ?? this.elo,
    side: side ?? this.side,
    targetMoves: targetMoves == null ? this.targetMoves : targetMoves(),
    lineId: lineId,
    openingName: openingName,
    variationName: variationName,
    pgn: pgn,
    endgameCategory: endgameCategory,
    endgameMotif: endgameMotif,
    endgameTraits: endgameTraits,
    positionCount: positionCount ?? this.positionCount,
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    'kind': kind.name,
    'elo': elo,
    'side': side.name,
    'targetMoves': targetMoves,
    if (lineId != null) 'lineId': lineId,
    if (openingName != null) 'openingName': openingName,
    if (variationName != null) 'variationName': variationName,
    if (pgn != null) 'pgn': pgn,
    if (endgameCategory != null) 'endgameCategory': endgameCategory,
    if (endgameMotif != null) 'endgameMotif': endgameMotif,
    if (endgameTraits.isNotEmpty)
      'endgameTraits': [for (final trait in endgameTraits) trait.key],
    if (kind == DrillKind.endgame) 'positionCount': positionCount,
  };

  /// Returns null for malformed or unsupported stored data.
  static DrillSelection? fromJson(Object? value) {
    if (value is! Map || value['version'] != 1) return null;
    final kind = DrillKind.values
        .where((item) => item.name == value['kind'])
        .firstOrNull;
    final elo = _decodeMaiaRating(value['elo']);
    final side = PlayerSide.values
        .where((item) => item.name == value['side'])
        .firstOrNull;
    final target = value['targetMoves'];
    if (kind == null || elo == null || side == null) return null;
    if (target != null &&
        (target is! int || target < 1 || target > drillMaximumTargetMoves)) {
      return null;
    }
    String? text(String key) {
      final item = value[key];
      return item is String && item.isNotEmpty ? item : null;
    }

    switch (kind) {
      case DrillKind.opening:
      case DrillKind.custom:
        final pgn = text('pgn');
        if (pgn == null || pgn.length > 20000) return null;
        return DrillSelection(
          kind: kind,
          elo: elo,
          side: side,
          targetMoves: target as int?,
          lineId: text('lineId'),
          openingName: text('openingName'),
          variationName: text('variationName'),
          pgn: pgn,
        );
      case DrillKind.endgame:
        final category = text('endgameCategory');
        final rawTraits = value['endgameTraits'];
        final traits = rawTraits is List
            ? [
                for (final key in rawTraits)
                  ?EndgameTrait.fromKey(key),
              ]
            : const <EndgameTrait>[];
        final count = value['positionCount'];
        if (category == null ||
            traits.isEmpty ||
            count is! int ||
            count < 1 ||
            count > drillMaximumEndgamePositions) {
          return null;
        }
        return DrillSelection(
          kind: kind,
          elo: elo,
          side: side,
          targetMoves: target as int?,
          endgameCategory: category,
          endgameMotif: text('endgameMotif'),
          endgameTraits: List.unmodifiable(traits),
          positionCount: count,
        );
    }
  }

  /// Identity used to avoid queueing the same drill twice.
  String get signature => jsonEncode(toJson());

  @override
  bool operator ==(Object other) =>
      other is DrillSelection && other.signature == signature;

  @override
  int get hashCode => signature.hashCode;
}

/// A queued drill resolved to a concrete starting line and side.
class DrillInstance {
  const DrillInstance({
    required this.selection,
    required this.start,
    required this.playerIsWhite,
    this.endgameMotif,
    this.endgameTrait,
  });

  final DrillSelection selection;

  /// Moves played automatically before the drill begins.
  final AnalysisSession start;
  final bool playerIsWhite;
  final String? endgameMotif;
  final EndgameTrait? endgameTrait;
}

/// Resolves random sides and samples endgame positions. Invalid stored lines
/// and unplayable positions are skipped rather than failing the session.
List<DrillInstance> expandDrillSelections(
  List<DrillSelection> selections,
  DrillCatalog catalog, {
  Random? random,
}) {
  final rng = random ?? Random();
  return [
    for (final selection in selections)
      ...switch (selection.kind) {
        DrillKind.opening || DrillKind.custom => _expandLine(selection, rng),
        DrillKind.endgame => _expandEndgame(selection, catalog, rng),
      },
  ];
}

List<DrillInstance> _expandLine(DrillSelection selection, Random random) {
  try {
    final start = AnalysisSession.fromPgn(selection.pgn!);
    if (drillPosition(start.positions.last).isGameOver) return const [];
    return [
      DrillInstance(
        selection: selection,
        start: start,
        playerIsWhite: switch (selection.side) {
          PlayerSide.white => true,
          PlayerSide.black => false,
          PlayerSide.random => random.nextBool(),
        },
      ),
    ];
  } catch (error, stackTrace) {
    unawaited(AppDiagnostics.record('drill-line', error, stackTrace));
    return const [];
  }
}

List<DrillInstance> _expandEndgame(
  DrillSelection selection,
  DrillCatalog catalog,
  Random random,
) {
  final category = catalog.endgameCategory(selection.endgameCategory!);
  if (category == null) return const [];
  final pool = category.positionsFor(
    selection.endgameMotif,
    selection.endgameTraits,
  )..shuffle(random);
  final result = <DrillInstance>[];
  for (final candidate in pool) {
    if (result.length >= selection.positionCount) break;
    final fen = normalizeDrillEndgameFen(candidate.fen);
    if (fen == null) continue;
    result.add(
      DrillInstance(
        selection: selection,
        start: AnalysisSession.fromFen(fen),
        playerIsWhite: fen.split(' ')[1] == 'w',
        endgameMotif: candidate.motif,
        endgameTrait: candidate.trait,
      ),
    );
  }
  return result;
}

enum DrillEndReason {
  target,
  checkmate,
  stalemate,
  repetition,
  insufficientMaterial,
  fiftyMoves,
  manual,
}

/// Rules state for one drill. It never talks to an engine; the page asks
/// Maia for replies and applies them through [play].
class DrillGame {
  DrillGame(this.instance)
    : _position = drillPosition(instance.start.positions.last),
      positions = [...instance.start.positions],
      uciMoves = [...instance.start.uciMoves],
      sanMoves = [...instance.start.sanMoves],
      targetMoves = instance.selection.targetMoves;

  final DrillInstance instance;

  /// History identity; kept when the drill is extended and saved again.
  final String id = drillRecordId();
  dc.Position _position;

  /// Positions reached in this drill, for repetition.
  late final List<dc.Position> _played = [_position];
  final List<String> positions;
  final List<String> uciMoves;
  final List<String> sanMoves;
  int? targetMoves;
  int playerMoves = 0;
  DrillEndReason? endReason;

  /// Index in [positions] of the first position the player and Maia play from.
  int get startPly => instance.start.uciMoves.length;
  String get fen => _position.fen;
  bool get finished => endReason != null;
  bool get whiteToMove => _position.turn == dc.Side.white;
  bool get playerToMove => whiteToMove == instance.playerIsWhite;
  bool get inCheck => _position.isCheck;
  dc.Position get position => _position;

  List<dc.NormalMove> get legalMoves => standardLegalMoves(_position);

  /// Applies a legal UCI move for whichever side is to move. Returns null for
  /// an illegal move or a finished drill.
  ({dc.NormalMove move, bool capture, bool check})? play(String uci) {
    if (finished) return null;
    final move = drillLegalMove(_position, uci);
    if (move == null) return null;
    final playerMoved = playerToMove;
    final capture = capturedRole(_position, move) != null;
    final normalized = standardUci(_position, move);
    final (next, san) = _position.makeSan(move);
    _position = next;
    _played.add(next);
    uciMoves.add(normalized);
    sanMoves.add(san);
    positions.add(next.fen);
    if (playerMoved) playerMoves++;
    endReason =
        _naturalEnd() ??
        (playerMoved && targetMoves != null && playerMoves >= targetMoves!
            ? DrillEndReason.target
            : null);
    return (move: move, capture: capture, check: next.isCheck);
  }

  DrillEndReason? _naturalEnd() {
    if (_position.isCheckmate) return DrillEndReason.checkmate;
    if (_position.isStalemate) return DrillEndReason.stalemate;
    if (_position.isInsufficientMaterial) {
      return DrillEndReason.insufficientMaterial;
    }
    if (repetitionCount(_position, _played) >= 3) {
      return DrillEndReason.repetition;
    }
    if (_position.halfmoves >= 100) return DrillEndReason.fiftyMoves;
    return null;
  }

  /// Continue a drill that reached its move target.
  bool extend(int moves) {
    if (endReason != DrillEndReason.target) return false;
    targetMoves = min(playerMoves + moves, playerMoves + drillMaximumTargetMoves);
    endReason = null;
    return true;
  }

  void endManually() => endReason ??= DrillEndReason.manual;

  /// Mainline PGN from the drill's starting position, for the Analysis Board.
  String pgn({required String event, required int elo}) => drillPgn(
    startFen: positions.first,
    sanMoves: sanMoves,
    playerIsWhite: instance.playerIsWhite,
    event: event,
    elo: elo,
  );

  /// The history record for this drill as it stands now.
  DrillRecord toRecord({required String title, DateTime? completedAt}) =>
      DrillRecord(
        id: id,
        title: title,
        completedAt: completedAt ?? DateTime.now(),
        elo: instance.selection.elo,
        playerIsWhite: instance.playerIsWhite,
        startFen: positions.first,
        uciMoves: List.unmodifiable(uciMoves),
        sanMoves: List.unmodifiable(sanMoves),
        startPly: startPly,
        playerMoves: playerMoves,
        endReason: endReason,
      );
}

String drillPgn({
  required String startFen,
  required List<String> sanMoves,
  required bool playerIsWhite,
  required String event,
  required int elo,
}) {
  var position = drillPosition(startFen);
  final start = position.fen;
  final played = <dc.Position>[position];
  final movetext = StringBuffer();
  for (var index = 0; index < sanMoves.length; index++) {
    final move = position.parseSan(sanMoves[index]);
    if (move == null) break;
    if (position.turn == dc.Side.white) {
      movetext.write('${position.fullmoves}. ');
    } else if (index == 0) {
      movetext.write('${position.fullmoves}... ');
    }
    movetext.write('${sanMoves[index]} ');
    position = position.playUnchecked(move);
    played.add(position);
  }
  final result = naturalGameResult(position, positions: played) ?? '*';
  final headers = <String, String>{
    'Event': event,
    'White': playerIsWhite ? 'Player' : 'Maia $elo',
    'Black': playerIsWhite ? 'Maia $elo' : 'Player',
    'Result': result,
    if (start != dc.kInitialFEN) 'SetUp': '1',
    if (start != dc.kInitialFEN) 'FEN': start,
  };
  return [
    for (final header in headers.entries) '[${header.key} "${header.value}"]',
    '',
    '$movetext$result',
    '',
  ].join('\n');
}

String drillRecordId() {
  final time = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final noise = Random().nextInt(1 << 30).toRadixString(36);
  return '$time-$noise';
}

class DrillRatingEstimate {
  const DrillRatingEstimate({
    required this.rating,
    required this.meanLogLikelihood,
    required this.sampleSize,
  });

  final int rating;

  /// Mean log-probability of the player's moves for each Maia rating.
  final Map<int, double> meanLogLikelihood;
  final int sampleSize;
}

/// Picks the Maia rating that best explains the player's moves, as on the
/// Maia website: highest mean log-probability, floored at 0.001 per move.
DrillRatingEstimate? estimateDrillRating(
  Map<int, List<double>> moveProbabilities,
) {
  final means = <int, double>{};
  var sampleSize = 0;
  for (final entry in moveProbabilities.entries) {
    if (entry.value.isEmpty) continue;
    sampleSize = max(sampleSize, entry.value.length);
    final total = entry.value.fold<double>(
      0,
      (sum, probability) => sum + log(max(probability, 0.001)),
    );
    means[entry.key] = total / entry.value.length;
  }
  if (means.isEmpty) return null;
  final ratings = means.keys.toList()..sort();
  var best = ratings.first;
  for (final rating in ratings.skip(1)) {
    if (means[rating]! > means[best]!) best = rating;
  }
  return DrillRatingEstimate(
    rating: best,
    meanLogLikelihood: Map.unmodifiable(means),
    sampleSize: sampleSize,
  );
}

/// Engine results for the moves played after the drill's preset line.
class DrillReport {
  const DrillReport({
    required this.positions,
    required this.uciMoves,
    required this.sanMoves,
    required this.playerIsWhite,
    required this.scores,
    required this.classifications,
  });

  final List<String> positions;
  final List<String> uciMoves;
  final List<String> sanMoves;
  final bool playerIsWhite;
  final List<StockfishReview> scores;
  final List<ClassifiedMove> classifications;

  bool whiteMovedAt(int ply) => positions[ply - 1].split(' ')[1] == 'w';
  bool isPlayerPly(int ply) => whiteMovedAt(ply) == playerIsWhite;

  int get playerMoveCount => [
    for (var ply = 1; ply < positions.length; ply++)
      if (isPlayerPly(ply)) ply,
  ].length;

  double? get accuracy {
    final accuracy = GameAccuracy.fromScores(
      scores,
      startsWithWhite: positions.first.split(' ')[1] == 'w',
    );
    return playerIsWhite ? accuracy.white : accuracy.black;
  }

  List<ClassifiedMove> get playerClassifications => [
    for (final move in classifications)
      if (move.whiteMoved == playerIsWhite) move,
  ];

  int count(MoveClassification classification) => playerClassifications
      .where((move) => move.classification == classification)
      .length;
}

/// A finished drill kept in history: its moves, then the Stockfish report and
/// rating estimate once background analysis has produced them.
class DrillRecord {
  DrillRecord({
    required this.id,
    required this.title,
    required this.completedAt,
    required this.elo,
    required this.playerIsWhite,
    required this.startFen,
    required this.uciMoves,
    required this.sanMoves,
    required this.startPly,
    required this.playerMoves,
    this.endReason,
    this.scores,
    this.classifications,
    this.ratingAttempted = false,
    this.estimatedRating,
    this.ratingLikelihoods,
    this.legacyAccuracy,
  });

  final String id;
  final String title;
  final DateTime completedAt;
  final int elo;
  final bool playerIsWhite;

  /// Null for entries saved before drills kept their moves.
  final String? startFen;

  /// Every move from [startFen], including the preset line.
  final List<String> uciMoves;
  final List<String> sanMoves;

  /// Number of preset moves before the player and Maia took over.
  final int startPly;
  final int playerMoves;
  final DrillEndReason? endReason;

  /// Stockfish results for each position from [startPly] on.
  final List<StockfishReview>? scores;
  final List<ClassifiedMove>? classifications;
  final bool ratingAttempted;
  final int? estimatedRating;
  final Map<int, double>? ratingLikelihoods;

  /// Accuracy saved by entries from before reports were stored.
  final double? legacyAccuracy;

  /// Positions from [startFen], one more than [uciMoves] when valid.
  late final List<String> positions = _replay();

  List<String> _replay() {
    final fen = startFen;
    if (fen == null) return const [];
    try {
      var position = drillPosition(fen);
      final result = <String>[position.fen];
      for (final uci in uciMoves) {
        final move = drillLegalMove(position, uci);
        if (move == null) return const [];
        position = position.playUnchecked(move);
        result.add(position.fen);
      }
      return List.unmodifiable(result);
    } catch (_) {
      return const [];
    }
  }

  bool get hasMoves =>
      startFen != null &&
      uciMoves.length > startPly &&
      sanMoves.length == uciMoves.length &&
      positions.length == uciMoves.length + 1;

  bool get analyzed =>
      hasMoves &&
      scores != null &&
      classifications != null &&
      scores!.length == positions.length - startPly;

  /// Nothing left for background analysis to add.
  bool get complete => !hasMoves || (analyzed && ratingAttempted);

  DrillReport? get report => analyzed
      ? DrillReport(
          positions: positions.sublist(startPly),
          uciMoves: uciMoves.sublist(startPly),
          sanMoves: sanMoves.sublist(startPly),
          playerIsWhite: playerIsWhite,
          scores: scores!,
          classifications: classifications!,
        )
      : null;

  double? get accuracy => report?.accuracy ?? legacyAccuracy;

  DrillRatingEstimate? get rating => estimatedRating == null
      ? null
      : DrillRatingEstimate(
          rating: estimatedRating!,
          meanLogLikelihood: ratingLikelihoods ?? const {},
          sampleSize: playerMoves,
        );

  /// Same drill and the same moves, so stored analysis still applies.
  bool sameMoves(DrillRecord other) =>
      other.id == id &&
      other.startFen == startFen &&
      other.uciMoves.length == uciMoves.length;

  DrillRecord _copy({
    List<StockfishReview>? scores,
    List<ClassifiedMove>? classifications,
    bool? ratingAttempted,
    int? Function()? estimatedRating,
    Map<int, double>? Function()? ratingLikelihoods,
  }) => DrillRecord(
    id: id,
    title: title,
    completedAt: completedAt,
    elo: elo,
    playerIsWhite: playerIsWhite,
    startFen: startFen,
    uciMoves: uciMoves,
    sanMoves: sanMoves,
    startPly: startPly,
    playerMoves: playerMoves,
    endReason: endReason,
    scores: scores ?? this.scores,
    classifications: classifications ?? this.classifications,
    ratingAttempted: ratingAttempted ?? this.ratingAttempted,
    estimatedRating: estimatedRating == null
        ? this.estimatedRating
        : estimatedRating(),
    ratingLikelihoods: ratingLikelihoods == null
        ? this.ratingLikelihoods
        : ratingLikelihoods(),
    legacyAccuracy: legacyAccuracy,
  );

  DrillRecord withAnalysis(DrillReport report) => _copy(
    scores: List.unmodifiable(report.scores),
    classifications: List.unmodifiable(report.classifications),
  );

  DrillRecord withRating(DrillRatingEstimate? estimate) => _copy(
    ratingAttempted: true,
    estimatedRating: () => estimate?.rating,
    ratingLikelihoods: () => estimate == null
        ? null
        : Map.unmodifiable(estimate.meanLogLikelihood),
  );

  String pgn({required String event}) => drillPgn(
    startFen: startFen ?? dc.kInitialFEN,
    sanMoves: sanMoves,
    playerIsWhite: playerIsWhite,
    event: event,
    elo: elo,
  );

  Map<String, Object?> toJson() => {
    'version': 2,
    'id': id,
    'title': title,
    'completedAt': completedAt.toUtc().toIso8601String(),
    'elo': elo,
    'playerIsWhite': playerIsWhite,
    'startFen': ?startFen,
    'uciMoves': uciMoves,
    'sanMoves': sanMoves,
    'startPly': startPly,
    'playerMoves': playerMoves,
    'endReason': ?endReason?.name,
    if (scores case final scores?)
      'scores': [
        for (final score in scores)
          [score.evaluation, score.mate, score.bestMove],
      ],
    if (classifications case final classifications?)
      'classifications': [
        for (final move in classifications)
          [move.ply, move.classification.name, move.moverIsWhite],
      ],
    'ratingAttempted': ratingAttempted,
    'estimatedRating': ?estimatedRating,
    if (ratingLikelihoods case final likelihoods?)
      'ratingLikelihoods': {
        for (final entry in likelihoods.entries) '${entry.key}': entry.value,
      },
    'legacyAccuracy': ?legacyAccuracy,
  };

  /// Returns null for malformed entries; reads version 1 summaries too.
  static DrillRecord? fromJson(Object? value) {
    if (value is! Map) return null;
    if (value['version'] != 2) return _fromLegacy(value);
    final id = value['id'];
    final title = value['title'];
    final completed = DateTime.tryParse('${value['completedAt']}');
    final elo = _decodeMaiaRating(value['elo']);
    final playerIsWhite = value['playerIsWhite'];
    final startFen = value['startFen'];
    final uci = value['uciMoves'];
    final san = value['sanMoves'];
    final startPly = value['startPly'];
    final playerMoves = value['playerMoves'];
    if (id is! String ||
        title is! String ||
        completed == null ||
        elo == null ||
        playerIsWhite is! bool ||
        (startFen != null && startFen is! String) ||
        uci is! List ||
        san is! List ||
        uci.any((move) => move is! String) ||
        san.any((move) => move is! String) ||
        startPly is! int ||
        startPly < 0 ||
        playerMoves is! int ||
        playerMoves < 0) {
      return null;
    }
    final rating = value['estimatedRating'];
    final legacyAccuracy = value['legacyAccuracy'];
    return DrillRecord(
      id: id,
      title: title,
      completedAt: completed,
      elo: elo,
      playerIsWhite: playerIsWhite,
      startFen: startFen as String?,
      uciMoves: List.unmodifiable(uci.cast<String>()),
      sanMoves: List.unmodifiable(san.cast<String>()),
      startPly: startPly,
      playerMoves: playerMoves,
      endReason: DrillEndReason.values
          .where((reason) => reason.name == value['endReason'])
          .firstOrNull,
      scores: _decodeScores(value['scores']),
      classifications: _decodeClassifications(value['classifications']),
      ratingAttempted: value['ratingAttempted'] == true,
      estimatedRating: _decodeMaiaRating(rating),
      ratingLikelihoods: _decodeLikelihoods(value['ratingLikelihoods']),
      legacyAccuracy: legacyAccuracy is num ? legacyAccuracy.toDouble() : null,
    );
  }

  static DrillRecord? _fromLegacy(Map<dynamic, dynamic> value) {
    final title = value['title'];
    final completed = DateTime.tryParse('${value['completedAt']}');
    final moves = value['playerMoves'];
    final elo = _decodeMaiaRating(value['elo']);
    final accuracy = value['accuracy'];
    if (title is! String || completed == null || moves is! int || elo == null) {
      return null;
    }
    return DrillRecord(
      id: 'legacy-${completed.microsecondsSinceEpoch}-${title.hashCode}',
      title: title,
      completedAt: completed,
      elo: elo,
      playerIsWhite: true,
      startFen: null,
      uciMoves: const [],
      sanMoves: const [],
      startPly: 0,
      playerMoves: moves,
      ratingAttempted: true,
      estimatedRating: _decodeMaiaRating(value['estimatedRating']),
      legacyAccuracy: accuracy is num ? accuracy.toDouble() : null,
    );
  }

  static List<StockfishReview>? _decodeScores(Object? value) {
    if (value is! List) return null;
    final result = <StockfishReview>[];
    for (final item in value) {
      if (item is! List || item.length != 3) return null;
      final evaluation = item[0];
      final mate = item[1];
      final best = item[2];
      if (evaluation is! int ||
          (mate != null && mate is! int) ||
          best is! String) {
        return null;
      }
      result.add(StockfishReview(evaluation, best, mate: mate as int?));
    }
    return List.unmodifiable(result);
  }

  static List<ClassifiedMove>? _decodeClassifications(Object? value) {
    if (value is! List) return null;
    final result = <ClassifiedMove>[];
    for (final item in value) {
      if (item is! List || item.length != 3) return null;
      final ply = item[0];
      final classification = MoveClassification.values
          .where((candidate) => candidate.name == item[1])
          .firstOrNull;
      final mover = item[2];
      if (ply is! int ||
          classification == null ||
          (mover != null && mover is! bool)) {
        return null;
      }
      result.add(
        ClassifiedMove(
          ply: ply,
          classification: classification,
          moverIsWhite: mover as bool?,
        ),
      );
    }
    return List.unmodifiable(result);
  }

  static Map<int, double>? _decodeLikelihoods(Object? value) {
    if (value is! Map) return null;
    final result = <int, double>{};
    for (final entry in value.entries) {
      final rating = int.tryParse('${entry.key}');
      final likelihood = entry.value;
      if (rating == null || likelihood is! num || !likelihood.isFinite) {
        return null;
      }
      result[rating] = likelihood.toDouble();
    }
    return Map.unmodifiable(result);
  }
}

class DrillPreset {
  const DrillPreset({required this.name, required this.selections});

  final String name;
  final List<DrillSelection> selections;

  Map<String, Object?> toJson() => {
    'name': name,
    'selections': [for (final selection in selections) selection.toJson()],
  };

  static DrillPreset? fromJson(Object? value) {
    if (value is! Map || value['name'] is! String) return null;
    final raw = value['selections'];
    if (raw is! List) return null;
    final selections = [
      for (final item in raw)
        ?DrillSelection.fromJson(item),
    ];
    if (selections.isEmpty) return null;
    return DrillPreset(
      name: value['name'] as String,
      selections: List.unmodifiable(selections),
    );
  }
}

/// Default settings applied to newly added drills.
class DrillDefaults {
  const DrillDefaults({
    this.side = PlayerSide.white,
    this.elo = defaultMaiaPlayElo,
    this.targetMoves = drillDefaultTargetMoves,
    this.positionCount = drillDefaultEndgamePositions,
  });

  final PlayerSide side;
  final int elo;
  final int? targetMoves;
  final int positionCount;

  Map<String, Object?> toJson() => {
    'side': side.name,
    'elo': elo,
    'targetMoves': targetMoves,
    'positionCount': positionCount,
  };

  static DrillDefaults fromJson(Object? value) {
    if (value is! Map) return const DrillDefaults();
    final side = PlayerSide.values
        .where((item) => item.name == value['side'])
        .firstOrNull;
    final target = value['targetMoves'];
    final count = value['positionCount'];
    final int? targetMoves;
    if (target == null && value.containsKey('targetMoves')) {
      targetMoves = null;
    } else if (target is int &&
        target >= 1 &&
        target <= drillMaximumTargetMoves) {
      targetMoves = target;
    } else {
      targetMoves = drillDefaultTargetMoves;
    }
    return DrillDefaults(
      side: side ?? PlayerSide.white,
      elo: _decodeMaiaRating(value['elo']) ?? defaultMaiaPlayElo,
      targetMoves: targetMoves,
      positionCount:
          count is int && count >= 1 && count <= drillMaximumEndgamePositions
          ? count
          : drillDefaultEndgamePositions,
    );
  }
}

/// Drill preferences. Corrupt values fall back to defaults and never affect
/// saved games or other preferences.
class DrillStore {
  static Future<SharedPreferences> _preferences() =>
      SharedPreferences.getInstance();

  static Object? _decode(SharedPreferences preferences, String key) {
    try {
      final raw = preferences.getString(key);
      return raw == null ? null : jsonDecode(raw);
    } catch (error, stackTrace) {
      unawaited(AppDiagnostics.record('drill-read:$key', error, stackTrace));
      return null;
    }
  }

  static Future<List<DrillSelection>> readQueue() async {
    final value = _decode(await _preferences(), drillQueuePreferenceKey);
    if (value is! List) return const [];
    return [
      for (final item in value.take(drillMaximumQueue))
        ?DrillSelection.fromJson(item),
    ];
  }

  static Future<void> writeQueue(List<DrillSelection> selections) async {
    await (await _preferences()).setString(
      drillQueuePreferenceKey,
      jsonEncode([for (final selection in selections) selection.toJson()]),
    );
  }

  static Future<DrillDefaults> readDefaults() async =>
      DrillDefaults.fromJson(
        _decode(await _preferences(), drillDefaultsPreferenceKey),
      );

  static Future<void> writeDefaults(DrillDefaults defaults) async {
    await (await _preferences()).setString(
      drillDefaultsPreferenceKey,
      jsonEncode(defaults.toJson()),
    );
  }

  static Future<List<DrillPreset>> readPresets() async {
    final value = _decode(await _preferences(), drillPresetsPreferenceKey);
    if (value is! List) return const [];
    return [
      for (final item in value.take(drillMaximumPresets))
        ?DrillPreset.fromJson(item),
    ];
  }

  static Future<void> writePresets(List<DrillPreset> presets) async {
    await (await _preferences()).setString(
      drillPresetsPreferenceKey,
      jsonEncode([
        for (final preset in presets.take(drillMaximumPresets)) preset.toJson(),
      ]),
    );
  }

  // History writes are read-modify-write; run them one at a time so a save
  // and a background analysis update cannot overwrite each other. Waiters are
  // completers created by each caller, never a shared long-lived future.
  static bool _historyBusy = false;
  static final List<Completer<void>> _historyWaiters = [];

  static Future<T> _serializeHistory<T>(Future<T> Function() action) async {
    if (_historyBusy) {
      final waiter = Completer<void>();
      _historyWaiters.add(waiter);
      await waiter.future;
    }
    _historyBusy = true;
    try {
      return await action();
    } finally {
      if (_historyWaiters.isEmpty) {
        _historyBusy = false;
      } else {
        _historyWaiters.removeAt(0).complete();
      }
    }
  }

  static Future<List<DrillRecord>> readHistory() async {
    final preferences = await _preferences();
    final value =
        _decode(preferences, drillHistoryPreferenceKey) ??
        _decode(preferences, _drillLegacyHistoryPreferenceKey);
    if (value is! List) return const [];
    return [
      for (final item in value.take(drillMaximumHistory))
        ?DrillRecord.fromJson(item),
    ];
  }

  static Future<void> _writeHistory(List<DrillRecord> records) async {
    final preferences = await _preferences();
    await preferences.setString(
      drillHistoryPreferenceKey,
      jsonEncode([
        for (final record in records.take(drillMaximumHistory)) record.toJson(),
      ]),
    );
    await preferences.remove(_drillLegacyHistoryPreferenceKey);
  }

  /// Saves [record] as the newest entry, replacing an older save of the same
  /// drill. Analysis stored for identical moves is kept.
  static Future<void> saveRecord(DrillRecord record) => _serializeHistory(
    () async {
      final existing = await readHistory();
      final previous = existing.where((item) => item.id == record.id);
      var saved = record;
      if (previous.firstOrNull case final old? when old.sameMoves(record)) {
        if (old.analyzed && !record.analyzed) {
          saved = saved.withAnalysis(old.report!);
        }
        if (old.ratingAttempted && !record.ratingAttempted) {
          saved = saved.withRating(old.rating);
        }
      }
      await _writeHistory([
        saved,
        for (final item in existing)
          if (item.id != record.id) item,
      ]);
    },
  );

  /// Applies [update] to the stored entry [id], if it still exists.
  static Future<DrillRecord?> updateRecord(
    String id,
    DrillRecord? Function(DrillRecord stored) update,
  ) => _serializeHistory(() async {
    final existing = await readHistory();
    DrillRecord? updated;
    final next = [
      for (final item in existing)
        if (item.id == id) (updated = update(item)) ?? item else item,
    ];
    if (updated != null) await _writeHistory(next);
    return updated;
  });

  static Future<void> clearHistory() => _serializeHistory(() async {
    final preferences = await _preferences();
    await preferences.remove(drillHistoryPreferenceKey);
    await preferences.remove(_drillLegacyHistoryPreferenceKey);
  });
}
