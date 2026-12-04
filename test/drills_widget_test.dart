import 'package:chess/chess.dart' as chess;
import 'package:chessground/chessground.dart' as cg;
import 'package:dartchess/dartchess.dart' as dc;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:maia_chess/l10n/app_localizations.dart';
import 'package:maia_chess/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _app(Widget home) => MaterialApp(
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  home: home,
);

DrillSelection _custom({int? target = 3}) => DrillSelection(
  kind: DrillKind.custom,
  elo: 1500,
  side: PlayerSide.black,
  targetMoves: target,
  pgn: AnalysisSession.start().pgn,
);

/// A finished drill with stored analysis, as background analysis leaves it.
DrillRecord _analyzedRecord() {
  final record = DrillRecord(
    id: 'saved-drill',
    title: 'Italian Game · Giuoco Piano',
    completedAt: DateTime.utc(2026, 12, 3, 18, 30),
    elo: 1500,
    playerIsWhite: true,
    startFen: chess.Chess.DEFAULT_POSITION,
    uciMoves: const ['e2e4', 'e7e5', 'g1f3', 'b8c6'],
    sanMoves: const ['e4', 'e5', 'Nf3', 'Nc6'],
    startPly: 2,
    playerMoves: 1,
    endReason: DrillEndReason.target,
  );
  return record
      .withAnalysis(
        DrillReport(
          positions: record.positions.sublist(2),
          uciMoves: record.uciMoves.sublist(2),
          sanMoves: record.sanMoves.sublist(2),
          playerIsWhite: true,
          scores: const [
            StockfishReview(30, 'g1f3'),
            StockfishReview(25, 'b8c6'),
            StockfishReview(30, 'f1b5'),
          ],
          classifications: const [],
        ),
      )
      .withRating(
        const DrillRatingEstimate(
          rating: 1400,
          meanLogLikelihood: {1300: -1.2, 1400: -0.9, 1500: -1.0},
          sampleSize: 1,
        ),
      );
}

void main() {
  final strings = lookupAppLocalizations(const Locale('en'));

  // Large assets decode on a background isolate; load them outside the
  // fake-async test zone, as other tests do for opening names.
  setUpAll(DrillCatalog.load);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    DrillAnalysisService.instance
      ..resetForTest()
      ..autoRun = false;
  });
  tearDown(DrillAnalysisService.instance.resetForTest);

  testWidgets('setup adds an opening line and stores the selection', (
    tester,
  ) async {
    await tester.pumpWidget(_app(const DrillsPage()));
    await tester.pumpAndSettle();
    expect(find.text(strings.drillQueueEmpty), findsOneWidget);

    // Searching expands the matching opening, so its lines are built.
    final search = find.byKey(const ValueKey('drill-opening-search'));
    await tester.ensureVisible(search);
    await tester.enterText(search, 'Italian');
    // Drop focus so the blinking cursor cannot keep scheduling frames.
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    final line = find.byKey(const ValueKey('drill-line-italian-game'));
    await tester.ensureVisible(line);
    await tester.pumpAndSettle();
    await tester.tap(line);
    await tester.pumpAndSettle();

    expect(find.text(strings.drillStart('1')), findsOneWidget);
    final stored = await DrillStore.readQueue();
    expect(stored.single.lineId, 'italian-game');
    expect(stored.single.openingName, 'Italian Game');
  });

  testWidgets('Maia opens the drill when the player has Black', (
    tester,
  ) async {
    final requests = <int>[];
    await tester.pumpWidget(
      _app(
        DrillSessionPage(
          selections: [_custom()],
          catalog: DrillCatalog.parse('[]', '{}'),
          maiaEvaluator: (positions, elo) async {
            requests.add(elo);
            return List<double>.filled(4352, 0);
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();

    expect(requests, [1500]);
    expect(find.text(strings.drillProgress('1', '1')), findsOneWidget);
    expect(find.text(strings.yourMove), findsOneWidget);
    expect(find.text(strings.drillPlayerMovesValue('0', '3')), findsOneWidget);
  });

  testWidgets(
    'a finished drill is saved at once and Next drill starts another round',
    (tester) async {
      var requests = 0;
      await tester.pumpWidget(
        _app(
          DrillSessionPage(
            selections: [_custom(target: 1)],
            catalog: DrillCatalog.parse('[]', '{}'),
            maiaEvaluator: (positions, elo) async {
              requests++;
              return List<double>.filled(4352, 0);
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(requests, 1);

      // Play Black's reply through the board's move callback.
      final board = tester.widget<cg.Chessboard>(
        find.byKey(const ValueKey('drill-board')),
      );
      final legal = dc.makeLegalMoves(
        dc.Chess.fromSetup(
          dc.Setup.parseFen(board.controller.fen),
        ),
      );
      final from = legal.keys.first;
      board.onMove!(dc.NormalMove(from: from, to: legal[from]!.first));
      await tester.pumpAndSettle();

      expect(find.text(strings.drillEndTarget), findsOneWidget);
      expect(find.byKey(const ValueKey('drill-next')), findsOneWidget);
      expect(find.byKey(const ValueKey('drill-finish')), findsOneWidget);
      final history = await DrillStore.readHistory();
      expect(history, hasLength(1));
      expect(history.single.playerMoves, 1);
      expect(history.single.sanMoves, hasLength(2));
      expect(history.single.hasMoves, isTrue);
      expect(
        DrillAnalysisService.instance.record(history.single.id),
        isNotNull,
        reason: 'queued for background analysis',
      );

      await tester.ensureVisible(find.byKey(const ValueKey('drill-next')));
      await tester.tap(find.byKey(const ValueKey('drill-next')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(requests, 2, reason: 'the single drill loops');
      expect(find.text(strings.drillRoundProgress('2', '1', '1')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('drill-end')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const ValueKey('drill-finish')));
      await tester.tap(find.byKey(const ValueKey('drill-finish')));
      // Pending analysis shows a spinner, so pump rather than settle.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(strings.drillSessionComplete), findsOneWidget);
      expect(find.text(strings.drillCompletedCount('1')), findsOneWidget);
      expect(find.byType(DrillRecordTile), findsOneWidget);
    },
  );

  testWidgets('history shows saved results and reopens the report', (
    tester,
  ) async {
    await DrillStore.saveRecord(_analyzedRecord());
    await tester.pumpWidget(_app(const DrillHistoryPage()));
    await tester.pumpAndSettle();

    expect(find.text('Italian Game · Giuoco Piano'), findsOneWidget);
    expect(find.text('2. Nf3 Nc6'), findsOneWidget);
    expect(find.text('Maia 1400'), findsOneWidget);

    await tester.tap(find.byType(DrillRecordTile));
    await tester.pumpAndSettle();
    expect(find.text(strings.drillReport), findsOneWidget);
    expect(find.byKey(const ValueKey('drill-accuracy')), findsOneWidget);
    expect(
      find.text(strings.drillEstimatedRatingValue('1,400')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('drill-report-analysis-board')),
      findsOneWidget,
    );
  });
}
