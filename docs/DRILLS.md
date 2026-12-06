# Opening and endgame drills

Status: feature branch in the `jsalles/maia-chess-android` fork. Not part of a
Stable or Preview release.

Drills port the [Maia Chess website's drills](https://www.maiachess.com/drills)
to the offline app. The player picks openings, endgames or their own position,
then plays each one against Maia at a chosen rating for a set number of moves.
A report grades the moves with Stockfish and estimates which Maia rating best
matches the player.

## Behavior

- **Home → Maia drills** (under Recent games, above Endgame drills) opens
  setup. Side, Maia rating and moves per drill are
  defaults for drills added next. Tap a selected drill to change its settings.
- **Openings**: 35 openings and their named variations from the Maia Platform
  dataset. The line is replayed, then the player and Maia continue from it.
  Maia replies first when the line ends with Maia to move.
- **Endgames**: queen, rook, bishop, knight and king-and-pawn categories, each
  with material motifs and pawn-structure types. Philidor and Lucena rook
  positions, present in the dataset but unused on the website, are offered.
  Each endgame drill samples the chosen number of random positions. The player
  takes the side to move.
- **Custom**: a pasted PGN or FEN, or a position from the board editor.
- A drill ends when the player reaches the move target, the game ends, or the
  player taps **End drill**. **Keep playing** extends a drill that reached its
  target by the same number of moves.
- The selected drills loop. **Next drill** after the last one starts another
  round, which re-resolves random sides and samples new endgame positions.
  **Finish** ends the session and lists the drills played.
- A drill with at least one player move is saved to history as soon as it
  ends, with all its moves. Stockfish analysis and the rating estimate then run
  in the background, one drill at a time, and are stored with the entry. Maia's
  replies in the next drill take priority over background analysis. Keep
  playing and ending again replaces the entry and restarts its analysis.
- **View report** shows the player's accuracy, move classifications, the
  evaluation graph with a board for any position, key inaccuracies with the
  engine's best move, and the estimated rating. **Analysis Board** opens the
  whole drill, including the preset line, in the existing Analysis Board.
- Selections can be saved as **presets**. **Drill history** keeps up to 50
  drills with their moves, accuracy and estimated rating; tapping one reopens
  its report, from which **Analysis Board** opens the drill. Entries saved by
  the first version have no moves and show only their summary.

## Differences from the website

| Website | App | Reason |
| --- | --- | --- |
| Maia's first six plies come from a server opening book | Maia samples from its own policy throughout | Offline; the website falls back to the same policy sampling |
| Endgames graded with the Lichess tablebase when available | Stockfish only | Offline |
| Drill completion logged to the Maia server | Local history only | No network or account |
| Stockfish depth 18 | The app's Game analysis quality setting | Phone performance; same pipeline as Game Review |
| Classification: excellent/good/inaccuracy/mistake/blunder from Maia+Stockfish | The app's existing Game Review classifier | One classification system across the app |

Maia uses the app's Temperature, Top-P and move-history settings. Max variety
in opening applies only to opening drills.

## Rating estimate

For every player move after the preset line, Maia is evaluated at each rating
from 600 to 2600 in steps of 100 (`selfElo` and `opponentElo` equal), the
probability of the played move is taken over legal moves, and the mean
log-probability is computed with each probability floored at 0.001. The
highest mean wins; ties go to the lower rating. This matches the website.

The cost is 21 Maia evaluations per player move. It runs after the Stockfish
report is shown, with progress, and is cancelled when the report is closed.
If it is too slow on phones, `drillRatingEstimateRatings` can be thinned.

## Storage

Shared preferences only, separate from saved games:

| Key | Content |
| --- | --- |
| `drillQueueV1` | Selected drills |
| `drillDefaultsV1` | Side, rating, moves and endgame position count for new drills |
| `drillPresetsV1` | Up to 24 named presets |
| `drillHistoryV2` | Up to 50 finished drills: moves, Stockfish scores and classifications, rating estimate. Replaces `drillHistoryV1` summaries, which are read once and migrated |

Corrupt values are ignored and fall back to defaults. Opening and custom
selections store their PGN so presets survive dataset changes.

## Source

- `lib/src/drill_catalog.dart`: dataset parsing and labels.
- `lib/src/drill_session.dart`: selections, rules state, rating estimate and storage.
- `lib/src/drill_analysis.dart`: Stockfish report, Maia rating scoring and the
  background analysis service.
- `lib/src/drill_setup.dart`: setup, presets and history screens.
- `lib/src/drill_play.dart`: drill play, report and session summary screens.

Data provenance is recorded in [third-party notices](../THIRD_PARTY_NOTICES.md).

## Fork test builds

`.github/workflows/test-apk.yml` (fork-only, not for upstream) builds a signed
APK on every push to `main`, a `feature/…` or a `sync/…` branch, or on demand. With
`MOBILE_MAIA_TEST_APP_SUFFIX=.drills` the app installs as
`com.dash1971.maia_chess.drills` beside the official
app and with separate storage. The workflow labels it "Maia Drills" in its
build checkout only, so the committed manifest keeps the Stable label that
upstream's build contract test requires. Unset, the build is unchanged. It needs the
`MAIA_TEST_KEYSTORE_BASE64` and `MAIA_TEST_KEYSTORE_PASSWORD` repository
secrets; the keystore alias must be `mobile-maia`.

## Not yet verified

- Device testing, including rating-estimate duration on a phone.
- Native-speaker review of the new strings (marked in `docs/l10n_review.csv`).
- Electronic boards are not supported in drills.
