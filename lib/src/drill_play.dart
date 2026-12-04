part of '../main.dart';

const _drillMaiaMinimumReplyDelay = Duration(milliseconds: 350);

String drillEndReasonLabel(BuildContext context, DrillGame game) =>
    switch (game.endReason) {
      DrillEndReason.target => l10n(context).drillEndTarget,
      DrillEndReason.checkmate =>
        game.playerToMove
            ? l10n(context).checkmateMaiaWins
            : l10n(context).checkmateYouWin,
      DrillEndReason.stalemate => l10n(context).drillEndStalemate,
      DrillEndReason.repetition => l10n(context).drillEndRepetition,
      DrillEndReason.insufficientMaterial =>
        l10n(context).drillEndInsufficientMaterial,
      DrillEndReason.fiftyMoves => l10n(context).drillEndFiftyMoves,
      DrillEndReason.manual => l10n(context).drillEndManual,
      null => '',
    };

/// Subtitle for one concrete drill, including the sampled endgame position.
String? drillInstanceSubtitle(BuildContext context, DrillInstance instance) {
  final selection = instance.selection;
  if (selection.kind != DrillKind.endgame) {
    return drillSubtitle(context, selection);
  }
  return [
    if (instance.endgameMotif case final motif?)
      drillMotifLabel(context, motif),
    if (instance.endgameTrait case final trait?)
      drillTraitLabel(context, trait),
  ].join(' · ');
}

/// Move text with numbers. Moves before [highlightFrom] are the preset line.
InlineSpan drillMoveText(
  BuildContext context, {
  required List<String> positions,
  required List<String> sanMoves,
  required int highlightFrom,
}) {
  final muted = Theme.of(context).colorScheme.onSurfaceVariant;
  final spans = <InlineSpan>[];
  for (var index = 0; index < sanMoves.length; index++) {
    final fields = positions[index].split(' ');
    final white = fields[1] == 'w';
    final number = fields.length == 6 ? fields[5] : '';
    final prefix = white
        ? '$number. '
        : (index == 0 ? '$number... ' : '');
    spans.add(
      TextSpan(
        text: '$prefix${sanMoves[index]} ',
        style: index < highlightFrom
            ? TextStyle(color: muted)
            : const TextStyle(fontWeight: FontWeight.w600),
      ),
    );
  }
  return TextSpan(children: spans);
}

class DrillSessionPage extends StatefulWidget {
  const DrillSessionPage({
    required this.selections,
    required this.catalog,
    this.firstRound,
    this.maiaEvaluator,
    this.random,
    super.key,
  });

  /// The drills to loop through. Each round re-resolves random sides and
  /// samples new endgame positions.
  final List<DrillSelection> selections;
  final DrillCatalog catalog;

  /// The first round, when the caller already expanded it.
  final List<DrillInstance>? firstRound;

  /// Tests inject Maia logits instead of the native engine.
  final Future<List<double>?> Function(List<String> positions, int elo)?
  maiaEvaluator;
  final Random? random;

  @override
  State<DrillSessionPage> createState() => _DrillSessionPageState();
}

class _DrillSessionPageState extends State<DrillSessionPage> {
  final MaiaInferenceScope _scope = MaiaInferenceScope();

  /// Drills saved during this session, in the order they first finished.
  final List<String> _savedIds = [];
  late final cg.ChessboardController _board;
  late List<DrillInstance> _round;
  late DrillGame _game;
  int _roundNumber = 1;
  int _index = 0;
  int _generation = 0;
  bool _thinking = false;
  bool _maiaFailed = false;
  bool _flipped = false;
  late final Future<void> _settingsLoaded;
  double _temperature = defaultMaiaTemperature;
  double _topP = defaultMaiaTopP;
  bool _maxOpeningVariety = defaultMaxOpeningVariety;
  bool _useMoveHistory = false;
  bool _sounds = false;
  bool _haptics = true;

  @override
  void initState() {
    super.initState();
    _round = widget.firstRound ?? _expandRound();
    _game = DrillGame(_round.first);
    _board = cg.ChessboardController(game: _boardData());
    _settingsLoaded = _loadSettings();
    // Maia may open the drill; its first setState must follow initState.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_maiaMove());
    });
  }

  @override
  void dispose() {
    _generation++;
    _scope.invalidate();
    _board.dispose();
    super.dispose();
  }

  List<DrillInstance> _expandRound() => expandDrillSelections(
    widget.selections,
    widget.catalog,
    random: widget.random,
  );
  Future<void> _loadSettings() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      double unit(String key, double fallback) => _readValidatedPreference<double>(
        preferences,
        key,
        fallback: fallback,
        decode: (value) =>
            value is num && value.isFinite && value >= 0 && value <= 1
            ? value.toDouble()
            : null,
      );
      bool flag(String key, bool fallback) => _readValidatedPreference<bool>(
        preferences,
        key,
        fallback: fallback,
        decode: (value) => value is bool ? value : null,
      );
      _temperature = unit('temperatureV2', defaultMaiaTemperature);
      _topP = unit('topPV2', defaultMaiaTopP);
      _maxOpeningVariety = flag(
        'maxOpeningVarietyV1',
        defaultMaxOpeningVariety,
      );
      _useMoveHistory = flag('maiaUseMoveHistoryV1', false);
      _sounds = flag(gameSoundsPreferenceKey, false);
      _haptics = flag(gameHapticsPreferenceKey, true);
    } catch (error, stackTrace) {
      unawaited(AppDiagnostics.record('drill-settings', error, stackTrace));
    }
  }

  cg.GameData _boardData() {
    final fen = _game.fen;
    final position = dc.Chess.fromSetup(dc.Setup.parseFen(fen));
    final interactive = !_game.finished && !_thinking && _game.playerToMove;
    return cg.GameData(
      fen: fen,
      playerSide: !interactive
          ? cg.PlayerSide.none
          : _game.instance.playerIsWhite
          ? cg.PlayerSide.white
          : cg.PlayerSide.black,
      sideToMove: position.turn,
      validMoves: dc.makeLegalMoves(position),
      kingSquareInCheck: position.isCheck
          ? position.board.kingOf(position.turn)
          : null,
      lastMove: _game.uciMoves.isEmpty
          ? null
          : dc.NormalMove.fromUci(_game.uciMoves.last),
    );
  }

  void _syncBoard({bool animate = true}) {
    _board.updatePosition(_boardData(), animate: animate, resetPremove: true);
  }

  void _emit(GameFeedbackEvent event) {
    if (!_sounds && !_haptics) return;
    final generation = _generation;
    unawaited(
      GameFeedbackService.instance.play(
        event,
        soundsEnabled: _sounds,
        hapticsEnabled: _haptics,
        isCurrent: () => mounted && generation == _generation,
      ),
    );
  }

  void _moveFeedback(chess.Move move) => _emit(
    acceptedMoveFeedbackEvent(
      capture: move.captured != null,
      check: _game.inCheck,
    ),
  );

  void _onBoardMove(dc.Move move, {bool? viaDragAndDrop}) {
    if (_game.finished || _thinking || !_game.playerToMove) return;
    final played = _game.play(move.uci);
    if (played == null) {
      _emit(GameFeedbackEvent.invalid);
      _syncBoard(animate: false);
      return;
    }
    _moveFeedback(played);
    setState(() {});
    _syncBoard();
    if (_game.finished) {
      _onFinished();
    } else {
      unawaited(_maiaMove());
    }
  }

  Future<void> _maiaMove() async {
    final game = _game;
    if (game.finished || game.playerToMove || _thinking) return;
    final generation = _generation;
    setState(() {
      _thinking = true;
      _maiaFailed = false;
    });
    _syncBoard(animate: false);
    // Background drill analysis pauses while Maia chooses a reply.
    DrillAnalysisService.instance.gameplayStarted();
    try {
      await _settingsLoaded;
      if (!mounted || generation != _generation) return;
      final stopwatch = Stopwatch()..start();
      final elo = game.instance.selection.elo;
      final positions = List<String>.unmodifiable(game.positions);
      final List<double>? logits = widget.maiaEvaluator != null
          ? await widget.maiaEvaluator!(positions, elo)
          : (await MaiaInferenceQueue.predict({
              'tokens': MaiaEncoding.historicalTokens(
                positions,
                useMoveHistory: _useMoveHistory,
              ),
              'selfElo': elo,
              'opponentElo': elo,
            }, replaceableScope: _scope))?.toList(growable: false);
      if (!mounted || generation != _generation) return;
      if (logits == null ||
          logits.length != 4352 ||
          logits.any((value) => !value.isFinite)) {
        throw StateError('Maia returned an invalid policy vector.');
      }
      final settings = MaiaPlaySettings(
        temperature: _temperature,
        topP: _topP,
        // Opening variety only applies to the opening phase of opening drills.
        maxOpeningVariety:
            _maxOpeningVariety &&
            game.instance.selection.kind == DrillKind.opening,
      );
      final sampling = settings.forFen(game.fen);
      final move = MaiaEncoding.sampleLegalMove(
        game.position,
        game.legalMoves,
        logits,
        temperature: sampling.temperature,
        topP: sampling.topP,
      );
      final remaining = _drillMaiaMinimumReplyDelay - stopwatch.elapsed;
      if (remaining > Duration.zero) await Future<void>.delayed(remaining);
      if (!mounted || generation != _generation) return;
      final played = game.play(MaiaEncoding.uci(move));
      setState(() => _thinking = false);
      if (played != null) _moveFeedback(played);
      _syncBoard();
      if (game.finished) _onFinished();
    } catch (error, stackTrace) {
      if (!mounted || generation != _generation) return;
      unawaited(AppDiagnostics.record('drill-maia-move', error, stackTrace));
      setState(() {
        _thinking = false;
        _maiaFailed = true;
      });
      _syncBoard(animate: false);
    } finally {
      DrillAnalysisService.instance.gameplayFinished();
    }
  }


  void _onFinished() {
    _emit(GameFeedbackEvent.gameEnd);
    _save(_game);
    if (mounted) setState(() {});
    _syncBoard(animate: false);
  }

  /// Saves a finished drill to history straight away, then queues its
  /// analysis. Saving again after Keep playing replaces the same entry.
  void _save(DrillGame game) {
    if (game.playerMoves == 0) return;
    final record = game.toRecord(title: _historyTitle(game.instance));
    if (!_savedIds.contains(record.id)) _savedIds.add(record.id);
    unawaited(
      DrillStore.saveRecord(record).catchError(
        (Object error, StackTrace stackTrace) =>
            AppDiagnostics.record('drill-history-write', error, stackTrace),
      ),
    );
    // Queued after the save so its results always find the stored entry.
    DrillAnalysisService.instance.enqueue(record);
  }

  void _startDrill(int index) {
    _generation++;
    _scope.invalidate();
    setState(() {
      _index = index;
      _game = DrillGame(_round[index]);
      _thinking = false;
      _maiaFailed = false;
    });
    _syncBoard(animate: false);
    unawaited(_maiaMove());
  }

  void _restart() => _startDrill(_index);

  void _endDrill() {
    if (_game.finished) return;
    _generation++;
    _scope.invalidate();
    _game.endManually();
    setState(() => _thinking = false);
    _onFinished();
  }

  void _keepPlaying() {
    final extension =
        _game.instance.selection.targetMoves ?? drillDefaultTargetMoves;
    if (!_game.extend(extension)) return;
    setState(() {});
    _syncBoard(animate: false);
    unawaited(_maiaMove());
  }

  String _historyTitle(DrillInstance instance) {
    final subtitle = drillInstanceSubtitle(context, instance);
    final title = drillTitle(context, instance.selection, widget.catalog);
    return subtitle == null || subtitle.isEmpty ? title : '$title · $subtitle';
  }

  Future<void> _openReport() async {
    final game = _game;
    final record =
        DrillAnalysisService.instance.record(game.id) ??
        game.toRecord(title: _historyTitle(game.instance));
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => DrillReportPage(record: record)),
    );
  }

  /// Next drill in the round; after the last one, a new round starts.
  void _next() {
    if (_index + 1 < _round.length) {
      _startDrill(_index + 1);
      return;
    }
    final next = _expandRound();
    if (next.isEmpty) {
      _finish();
      return;
    }
    _round = next;
    _roundNumber++;
    _startDrill(0);
  }

  void _finish() {
    _generation++;
    _scope.invalidate();
    unawaited(
      Navigator.of(context).pushReplacement(
        MaterialPageRoute<void>(
          builder: (_) => DrillSummaryPage(recordIds: List.of(_savedIds)),
        ),
      ),
    );
  }

  Widget _boardWidget(double size) => SizedBox(
    width: size,
    height: size,
    child: cg.Chessboard(
      key: const ValueKey('drill-board'),
      size: size,
      orientation: (_game.instance.playerIsWhite != _flipped)
          ? dc.Side.white
          : dc.Side.black,
      controller: _board,
      onMove: _onBoardMove,
      settings: boardPreferencesOf(
        context,
      ).interactiveSettings.copyWith(enablePremoves: false),
    ),
  );

  Widget _panel() {
    final instance = _game.instance;
    final subtitle = drillInstanceSubtitle(context, instance);
    final theme = Theme.of(context);
    final target = _game.targetMoves;
    final progress = target == null
        ? l10n(context).drillPlayerMovesUnlimited(
            displayNumber(context, _game.playerMoves),
          )
        : l10n(context).drillPlayerMovesValue(
            displayNumber(context, _game.playerMoves),
            displayNumber(context, target),
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          drillTitle(context, instance.selection, widget.catalog),
          style: theme.textTheme.titleMedium,
        ),
        if (subtitle != null && subtitle.isNotEmpty)
          Text(subtitle, style: theme.textTheme.bodySmall),
        const SizedBox(height: 4),
        Text(
          l10n(context).drillPlayingAs(
            instance.playerIsWhite ? l10n(context).white : l10n(context).black,
            displayNumber(context, instance.selection.elo),
          ),
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: _game.finished
                  ? Text(
                      drillEndReasonLabel(context, _game),
                      key: const ValueKey('drill-status'),
                      style: theme.textTheme.titleSmall,
                    )
                  : _maiaFailed
                  ? Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton(
                        key: const ValueKey('drill-maia-retry'),
                        onPressed: _maiaMove,
                        child: Text(l10n(context).maiaErrorRetry),
                      ),
                    )
                  : Text(
                      _thinking || !_game.playerToMove
                          ? l10n(context).maiaIsThinking
                          : l10n(context).yourMove,
                      key: const ValueKey('drill-status'),
                      style: theme.textTheme.titleSmall,
                    ),
            ),
            Text(progress, style: theme.textTheme.labelMedium),
          ],
        ),
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 120),
          child: SingleChildScrollView(
            reverse: true,
            child: Text.rich(
              drillMoveText(
                context,
                positions: _game.positions,
                sanMoves: _game.sanMoves,
                highlightFrom: _game.startPly,
              ),
              key: const ValueKey('drill-moves'),
            ),
          ),
        ),
        if (_game.finished) ...[
          const SizedBox(height: 12),
          _completionCard(),
        ],
      ],
    );
  }

  Widget _completionCard() => Card(
    key: const ValueKey('drill-complete'),
    child: Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n(context).drillComplete,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (_game.endReason == DrillEndReason.target)
                OutlinedButton.icon(
                  key: const ValueKey('drill-keep-playing'),
                  onPressed: _keepPlaying,
                  icon: const Icon(Icons.add),
                  label: Text(l10n(context).drillKeepPlaying),
                ),
              if (_game.playerMoves > 0)
                OutlinedButton.icon(
                  key: const ValueKey('drill-view-report'),
                  onPressed: _openReport,
                  icon: const Icon(Icons.insights_outlined),
                  label: Text(l10n(context).drillViewReport),
                ),
              FilledButton.icon(
                key: const ValueKey('drill-next'),
                onPressed: _next,
                icon: const Icon(Icons.skip_next),
                label: Text(l10n(context).drillNext),
              ),
              OutlinedButton.icon(
                key: const ValueKey('drill-finish'),
                onPressed: _finish,
                icon: const Icon(Icons.flag_outlined),
                label: Text(l10n(context).drillFinish),
              ),
            ],
          ),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        _roundNumber == 1
            ? l10n(context).drillProgress(
                displayNumber(context, _index + 1),
                displayNumber(context, _round.length),
              )
            : l10n(context).drillRoundProgress(
                displayNumber(context, _roundNumber),
                displayNumber(context, _index + 1),
                displayNumber(context, _round.length),
              ),
      ),
      actions: [
        IconButton(
          key: const ValueKey('drill-flip'),
          tooltip: l10n(context).flipBoard,
          onPressed: () => setState(() => _flipped = !_flipped),
          icon: const Icon(Icons.swap_vert),
        ),
        IconButton(
          key: const ValueKey('drill-restart'),
          tooltip: l10n(context).drillRestart,
          onPressed: _restart,
          icon: const Icon(Icons.replay),
        ),
        if (!_game.finished)
          IconButton(
            key: const ValueKey('drill-end'),
            tooltip: l10n(context).drillEnd,
            onPressed: _endDrill,
            icon: const Icon(Icons.stop_circle_outlined),
          ),
      ],
    ),
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide =
              constraints.maxWidth >= 600 &&
              constraints.maxWidth > constraints.maxHeight;
          if (wide) {
            final size = min(
              constraints.maxHeight - 16,
              constraints.maxWidth * 0.6,
            );
            return Padding(
              padding: const EdgeInsets.all(8),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _boardWidget(size),
                  const SizedBox(width: 16),
                  Expanded(child: SingleChildScrollView(child: _panel())),
                ],
              ),
            );
          }
          final size = min(constraints.maxWidth, constraints.maxHeight * 0.6);
          return SingleChildScrollView(
            child: Column(
              children: [
                Center(child: _boardWidget(size)),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  child: _panel(),
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
}

class DrillReportPage extends StatefulWidget {
  const DrillReportPage({required this.record, super.key});

  /// The drill as saved; newer analysis results come from
  /// [DrillAnalysisService].
  final DrillRecord record;

  @override
  State<DrillReportPage> createState() => _DrillReportPageState();
}

class _DrillReportPageState extends State<DrillReportPage> {
  final DrillAnalysisService _service = DrillAnalysisService.instance;
  int? _selectedPly;

  @override
  void initState() {
    super.initState();
    _service.addListener(_changed);
    // Queued after the first frame: enqueue notifies listeners, which must
    // not rebuild widgets while this route is being built. Analysis keeps
    // running in the background after this page closes.
    if (!widget.record.complete) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _service.enqueue(widget.record, urgent: true);
      });
    }
  }

  @override
  void dispose() {
    _service.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  DrillRecord get _record {
    final latest = _service.record(widget.record.id);
    return latest != null && latest.sameMoves(widget.record)
        ? latest
        : widget.record;
  }

  void _retry() => _service.enqueue(_record, urgent: true);

  Future<void> _openAnalysisBoard() async {
    final record = _record;
    final AnalysisSession session;
    try {
      session = AnalysisSession.fromPgn(
        record.pgn(event: 'Mobile Maia drill'),
      );
      await ActiveSessionStore.startNew();
    } catch (error, stackTrace) {
      unawaited(AppDiagnostics.record('drill-analysis-board', error, stackTrace));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n(context).analysisFailed)),
        );
      }
      return;
    }
    if (!mounted) return;
    final preferences = await SharedPreferences.getInstance();
    if (!mounted) return;
    final quality = preferences.get(gameAnalysisQualityPreferenceKey);
    final history = preferences.get('maiaUseMoveHistoryV1');
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AnalysisBoardPage(
          initialSession: session,
          maiaElo: record.elo,
          useMoveHistory: history is bool && history,
          gameAnalysisQuality: GameAnalysisQuality.fromStoredName(
            quality is String ? quality : null,
          ),
          initialCurrentFen: session.positions.last,
          initialFlipped: !record.playerIsWhite,
        ),
      ),
    );
  }

  String? _bestMoveSan(DrillReport report, int ply) {
    final best = report.scores[ply - 1].bestMove;
    if (best.length < 4 || best == report.uciMoves[ply - 1]) return null;
    try {
      final position = chess.Chess.fromFEN(report.positions[ply - 1]);
      final move = position
          .moves({'asObjects': true})
          .cast<chess.Move>()
          .where((candidate) => MaiaEncoding.uci(candidate) == best)
          .firstOrNull;
      return move == null ? null : position.move_to_san(move);
    } catch (_) {
      return null;
    }
  }

  String _moveLabel(DrillReport report, int ply) {
    final fields = report.positions[ply - 1].split(' ');
    final number = fields.length == 6 ? fields[5] : '';
    final dots = fields[1] == 'w' ? '.' : '...';
    return '$number$dots ${report.sanMoves[ply - 1]}';
  }

  Widget _summaryCard(DrillReport report) {
    final accuracy = report.accuracy;
    final theme = Theme.of(context);
    const shown = [
      MoveClassification.brilliant,
      MoveClassification.good,
      MoveClassification.interesting,
      MoveClassification.dubious,
      MoveClassification.mistake,
      MoveClassification.blunder,
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l10n(context).drillYourAccuracy, style: theme.textTheme.labelLarge),
            Text(
              accuracy == null
                  ? l10n(context).notEnoughMoves
                  : '${displayNumber(context, accuracy.clamp(0, 100), decimalDigits: 1)}%',
              key: const ValueKey('drill-accuracy'),
              style: theme.textTheme.headlineMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final classification in shown)
                  Chip(
                    avatar: Text(
                      classification.symbol,
                      style: TextStyle(
                        color: classification.color,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    label: Text(
                      '${classification.localizedLabel(context)}: ${displayNumber(context, report.count(classification))}',
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _ratingCard(DrillRecord record, DrillAnalysisProgress? progress) {
    final theme = Theme.of(context);
    final rating = record.rating;
    final rated = progress?.phase == DrillAnalysisPhase.rating;
    final ratingCompleted = rated ? progress!.completed : 0;
    final ratingTotal = rated ? progress!.total : 0;
    Widget body;
    if (!record.ratingAttempted &&
        progress?.phase == DrillAnalysisPhase.failed) {
      body = Row(
        children: [
          Expanded(child: Text(l10n(context).drillRatingUnavailable)),
          TextButton(onPressed: _retry, child: Text(l10n(context).retry)),
        ],
      );
    } else if (!record.ratingAttempted) {
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n(context).drillEstimatingRating(
              displayNumber(context, ratingCompleted),
              displayNumber(context, ratingTotal),
            ),
          ),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: ratingTotal == 0 ? null : ratingCompleted / ratingTotal,
          ),
        ],
      );
    } else if (rating == null || rating.meanLogLikelihood.isEmpty) {
      body = rating == null
          ? Text(l10n(context).drillRatingUnavailable)
          : Text(
              l10n(
                context,
              ).drillEstimatedRatingValue(displayNumber(context, rating.rating)),
              key: const ValueKey('drill-estimated-rating'),
              style: theme.textTheme.titleMedium,
            );
    } else {
      final values = rating.meanLogLikelihood;
      final lowest = values.values.reduce(min);
      final highest = values.values.reduce(max);
      final span = highest - lowest;
      final ratings = values.keys.toList()..sort();
      body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n(
              context,
            ).drillEstimatedRatingValue(displayNumber(context, rating.rating)),
            key: const ValueKey('drill-estimated-rating'),
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 12),
          Semantics(
            excludeSemantics: true,
            child: SizedBox(
              height: 56,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (final level in ratings)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 1),
                        child: FractionallySizedBox(
                          heightFactor: span <= 0
                              ? 1.0
                              : 0.15 + 0.85 * (values[level]! - lowest) / span,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: level == rating.rating
                                  ? theme.colorScheme.primary
                                  : theme.colorScheme.primaryContainer,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 4),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                displayNumber(context, ratings.first),
                style: theme.textTheme.labelSmall,
              ),
              Text(
                displayNumber(context, ratings.last),
                style: theme.textTheme.labelSmall,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            l10n(context).drillRatingHelp,
            style: theme.textTheme.bodySmall,
          ),
        ],
      );
    }
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l10n(context).drillEstimatedRating, style: theme.textTheme.labelLarge),
            const SizedBox(height: 8),
            body,
          ],
        ),
      ),
    );
  }

  Widget _positionCard(DrillReport report) {
    final ply = (_selectedPly ?? report.positions.length - 1).clamp(
      0,
      report.positions.length - 1,
    );
    final classification = report.classifications
        .where((move) => move.ply == ply)
        .firstOrNull;
    final best = ply == 0 ? null : _bestMoveSan(report, ply);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AnalysisGraph(
              scores: report.scores,
              positions: report.positions,
              classifications: report.classifications,
              selectedPly: ply,
              onSelected: (value) => setState(() => _selectedPly = value),
            ),
            const SizedBox(height: 12),
            LayoutBuilder(
              builder: (context, constraints) {
                final size = min(constraints.maxWidth, 360.0);
                return Center(
                  child: cg.StaticChessboard(
                    size: size,
                    orientation: report.playerIsWhite
                        ? dc.Side.white
                        : dc.Side.black,
                    fen: report.positions[ply],
                    lastMove: ply == 0
                        ? null
                        : dc.NormalMove.fromUci(report.uciMoves[ply - 1]),
                    settings: boardPreferencesOf(context).editorSettings,
                  ),
                );
              },
            ),
            if (ply > 0) ...[
              const SizedBox(height: 8),
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: _moveLabel(report, ply),
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    if (classification != null)
                      TextSpan(
                        text:
                            '${classification.classification.symbol} ${classification.classification.localizedLabel(context)}',
                        style: TextStyle(
                          color: classification.classification.color,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    if (best != null)
                      TextSpan(text: ' · ${l10n(context).drillBestMove(best)}'),
                  ],
                ),
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _keyMoments(DrillReport report) {
    const notable = {
      MoveClassification.dubious,
      MoveClassification.mistake,
      MoveClassification.blunder,
    };
    final moments = [
      for (final move in report.playerClassifications)
        if (notable.contains(move.classification)) move,
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              title: Text(
                l10n(context).drillKeyMoments,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            if (moments.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(l10n(context).drillNoMistakes),
              ),
            for (final move in moments)
              ListTile(
                leading: Text(
                  move.classification.symbol,
                  style: TextStyle(
                    color: move.classification.color,
                    fontWeight: FontWeight.w700,
                    fontSize: 18,
                  ),
                ),
                title: Text(_moveLabel(report, move.ply)),
                subtitle: Text(
                  [
                    move.classification.localizedLabel(context),
                    if (_bestMoveSan(report, move.ply) case final best?)
                      l10n(context).drillBestMove(best),
                  ].join(' · '),
                ),
                selected: move.ply == _selectedPly,
                onTap: () => setState(() => _selectedPly = move.ply),
              ),
          ],
        ),
      ),
    );
  }


  Widget _progressCard(DrillAnalysisProgress? progress) {
    final failed = progress?.phase == DrillAnalysisPhase.failed;
    final running = progress?.phase == DrillAnalysisPhase.stockfish;
    final total = progress?.total ?? 0;
    final completed = progress?.completed ?? 0;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: failed
            ? Row(
                children: [
                  Expanded(child: Text(l10n(context).analysisFailed)),
                  TextButton(
                    key: const ValueKey('drill-analysis-retry'),
                    onPressed: _retry,
                    child: Text(l10n(context).retry),
                  ),
                ],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    running && total > 0
                        ? l10n(context).analysisProgress(completed, total)
                        : l10n(context).drillAnalysisPending,
                  ),
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: running && total > 0 ? completed / total : null,
                  ),
                ],
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final record = _record;
    final report = record.report;
    final progress = _service.progress(record.id);
    return Scaffold(
      appBar: AppBar(
        title: Text(l10n(context).drillReport),
        actions: [
          if (record.hasMoves)
            IconButton(
              key: const ValueKey('drill-report-analysis-board'),
              tooltip: l10n(context).analysisBoard,
              onPressed: _openAnalysisBoard,
              icon: const Icon(Icons.analytics_outlined),
            ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: ListView(
              padding: const EdgeInsets.all(12),
              children: [
                Text(record.title, style: Theme.of(context).textTheme.titleLarge),
                Text(
                  drillRecordSummary(context, record),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                if (!record.hasMoves)
                  Card(
                    child: ListTile(
                      title: Text(l10n(context).drillNoSavedMoves),
                      subtitle: Text(
                        [
                          if (record.accuracy case final accuracy?)
                            '${l10n(context).accuracy}: ${displayNumber(context, accuracy, decimalDigits: 1)}%',
                          if (record.estimatedRating case final rating?)
                            l10n(context).drillEstimatedRatingShort(
                              displayNumber(context, rating),
                            ),
                        ].join(' · '),
                      ),
                    ),
                  )
                else if (report == null)
                  _progressCard(progress)
                else ...[
                  _summaryCard(report),
                  _ratingCard(record, progress),
                  _positionCard(report),
                  _keyMoments(report),
                ],
                if (record.hasMoves) ...[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: _openAnalysisBoard,
                    icon: const Icon(Icons.analytics_outlined),
                    label: Text(l10n(context).analysisBoard),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One line of drill moves after the preset line, with move numbers.
String drillMoveList(DrillRecord record) {
  final positions = record.positions;
  final buffer = StringBuffer();
  for (var ply = record.startPly; ply < record.sanMoves.length; ply++) {
    final fields = positions[ply].split(' ');
    final white = fields[1] == 'w';
    final number = fields.length == 6 ? fields[5] : '';
    if (white) {
      buffer.write('$number. ');
    } else if (ply == record.startPly) {
      buffer.write('$number... ');
    }
    buffer.write('${record.sanMoves[ply]} ');
  }
  return buffer.toString().trim();
}

String drillRecordSummary(BuildContext context, DrillRecord record) {
  final local = record.completedAt.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  final date =
      '${local.year}/${two(local.month)}/${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  return [
    date,
    'Maia ${displayNumber(context, record.elo)}',
    l10n(context).drillMovesCompact(displayNumber(context, record.playerMoves)),
  ].join(' · ');
}

/// History and session-summary row: moves, accuracy and rating estimate.
class DrillRecordTile extends StatelessWidget {
  const DrillRecordTile({
    required this.record,
    this.progress,
    this.onTap,
    super.key,
  });

  final DrillRecord record;
  final DrillAnalysisProgress? progress;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accuracy = record.accuracy;
    final rating = record.estimatedRating;
    final pending =
        record.hasMoves &&
        !record.complete &&
        progress?.phase != DrillAnalysisPhase.failed;
    final moves = record.hasMoves ? drillMoveList(record) : '';
    return ListTile(
      onTap: onTap,
      isThreeLine: moves.isNotEmpty,
      title: Text(record.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(drillRecordSummary(context, record)),
          if (moves.isNotEmpty)
            Text(
              moves,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall,
            ),
        ],
      ),
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (accuracy != null)
            Text(
              '${displayNumber(context, accuracy.clamp(0, 100), decimalDigits: 1)}%',
              style: theme.textTheme.titleSmall,
            ),
          if (rating != null)
            Text(
              'Maia ${displayNumber(context, rating)}',
              style: theme.textTheme.labelSmall,
            ),
          if (pending && (accuracy == null || rating == null))
            const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      ),
    );
  }
}

/// Opens a drill's report, which also leads to the Analysis Board.
Future<void> openDrillReport(BuildContext context, DrillRecord record) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => DrillReportPage(record: record)),
    );

class DrillSummaryPage extends StatefulWidget {
  const DrillSummaryPage({required this.recordIds, super.key});

  final List<String> recordIds;

  @override
  State<DrillSummaryPage> createState() => _DrillSummaryPageState();
}

class _DrillSummaryPageState extends State<DrillSummaryPage> {
  final DrillAnalysisService _service = DrillAnalysisService.instance;

  @override
  void initState() {
    super.initState();
    _service.addListener(_changed);
  }

  @override
  void dispose() {
    _service.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final records = [
      for (final id in widget.recordIds) ?_service.record(id),
    ];
    final accuracies = [
      for (final record in records) ?record.accuracy,
    ];
    final average = accuracies.isEmpty
        ? null
        : accuracies.reduce((a, b) => a + b) / accuracies.length;
    return Scaffold(
      appBar: AppBar(title: Text(l10n(context).drillSessionComplete)),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            key: const ValueKey('drill-summary-done'),
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(52),
            ),
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n(context).done),
          ),
        ),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(12),
          children: [
            Card(
              child: ListTile(
                leading: const Icon(Icons.emoji_events_outlined),
                title: Text(
                  l10n(
                    context,
                  ).drillCompletedCount(displayNumber(context, records.length)),
                ),
                subtitle: average == null
                    ? null
                    : Text(
                        '${l10n(context).accuracy}: ${displayNumber(context, average, decimalDigits: 1)}%',
                      ),
              ),
            ),
            for (final record in records)
              DrillRecordTile(
                record: record,
                progress: _service.progress(record.id),
                onTap: () => openDrillReport(context, record),
              ),
          ],
        ),
      ),
    );
  }
}
