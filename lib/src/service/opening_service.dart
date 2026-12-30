import 'package:fast_immutable_collections/fast_immutable_collections.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lichess_mobile/src/db/openings_database.dart';
import 'package:lichess_mobile/src/model/common/chess.dart';
import 'package:sqflite/sqflite.dart';

const kOpeningAllowedVariants = ISetConst({
  Variant.standard,
  Variant.kingOfTheHill,
  Variant.threeCheck,
  Variant.crazyhouse,
});

/// A provider for [OpeningService].
final openingServiceProvider = Provider<OpeningService>((Ref ref) {
  return OpeningService(ref);
}, name: 'OpeningServiceProvider');

class OpeningService(final Ref _ref) {
  Future<Database> get _db => _ref.read(openingsDatabaseProvider.future);
  Future<Set<String>>? _uciPrefixesCache;

  /// Loads every move-order prefix from `chess_openings.db`'s `uci` column (cached in memory).
  ///
  /// Matches Chess-Review's approach of indexing all intermediate positions leading into a named
  /// opening, not just the final ECO line position.
  Future<Set<String>> loadUciPrefixes() => _uciPrefixesCache ??= _buildUciPrefixes();

  Future<Set<String>> _buildUciPrefixes() async {
    final db = await _db;
    final rows = await db.query('openings', columns: ['uci']);
    final prefixes = <String>{};
    for (final row in rows) {
      final uci = row['uci'] as String?;
      if (uci == null || uci.isEmpty) continue;
      final tokens = uci.split(' ');
      final buffer = StringBuffer();
      for (int i = 0; i < tokens.length; i++) {
        if (i > 0) buffer.write(' ');
        buffer.write(tokens[i]);
        prefixes.add(buffer.toString());
      }
    }
    return prefixes;
  }

  Future<FullOpening?> fetchFromFen(String fen) async {
    final db = await _db;
    final epd = '${fen.split(' - ')[0]} -';
    final list = await db.query('openings', where: 'epd = ?', whereArgs: [epd], limit: 1);
    final first = list.firstOrNull;

    if (first != null) {
      return FullOpening(
        eco: first['eco']! as String,
        name: first['name']! as String,
        fen: first['epd']! as String,
        pgnMoves: first['pgn']! as String,
        uciMoves: first['uci']! as String,
      );
    } else {
      return null;
    }
  }
}
