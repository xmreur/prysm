import 'dart:convert';

import 'package:prysm/crypto/ratchet/ratchet_session.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Persists Double Ratchet session state per peer.
class RatchetSessionStore {
  RatchetSessionStore(this._db);

  final Database _db;

  static Future<void> ensureTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS session_state (
        peerId TEXT PRIMARY KEY,
        ratchetJson TEXT NOT NULL,
        legacyRatchetJson TEXT
      )
    ''');
  }

  Future<RatchetSession?> load(String peerId) async {
    final rows = await _db.query(
      'session_state',
      where: 'peerId = ?',
      whereArgs: [peerId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final raw = rows.first['ratchetJson'] as String?;
    if (raw == null || raw.isEmpty) return null;
    return RatchetSession.fromJson(
      jsonDecode(raw) as Map<String, dynamic>,
    );
  }

  Future<RatchetSession?> loadLegacy(String peerId) async {
    final rows = await _db.query(
      'session_state',
      where: 'peerId = ?',
      whereArgs: [peerId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final raw = rows.first['legacyRatchetJson'] as String?;
    if (raw == null || raw.isEmpty) return null;
    return RatchetSession.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<void> save(String peerId, RatchetSession session) async {
    final existing = await _db.query(
      'session_state',
      columns: ['legacyRatchetJson'],
      where: 'peerId = ?',
      whereArgs: [peerId],
      limit: 1,
    );
    final legacy = existing.isEmpty
        ? null
        : existing.first['legacyRatchetJson'] as String?;
    await _db.insert(
      'session_state',
      {
        'peerId': peerId,
        'ratchetJson': jsonEncode(session.toJson()),
        'legacyRatchetJson': legacy,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> saveLegacy(String peerId, RatchetSession session) async {
    final raw = jsonEncode(session.toJson());
    final existing = await _db.query(
      'session_state',
      columns: ['ratchetJson'],
      where: 'peerId = ?',
      whereArgs: [peerId],
      limit: 1,
    );
    if (existing.isEmpty) {
      await _db.insert('session_state', {
        'peerId': peerId,
        'ratchetJson': raw,
        'legacyRatchetJson': raw,
      });
      return;
    }
    await _db.update(
      'session_state',
      {'legacyRatchetJson': raw},
      where: 'peerId = ?',
      whereArgs: [peerId],
    );
  }

  Future<void> delete(String peerId) async {
    await _db.delete(
      'session_state',
      where: 'peerId = ?',
      whereArgs: [peerId],
    );
  }

  Future<void> deleteAll() async {
    await _db.delete('session_state');
  }
}
