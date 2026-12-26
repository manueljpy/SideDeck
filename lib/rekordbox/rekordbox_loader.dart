import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sidedeck/engine/analysis_cache.dart';
import 'package:sidedeck/rekordbox/rekordbox_db.dart';
import 'package:sidedeck/rekordbox/rekordbox_folder.dart';
import 'package:sidedeck/state/dj_controller.dart';

/// Loads rekordbox songs on a deck, with rekordbox's BPM, key and grid.
class RekordboxLoader {
  /// Copies being made or loaded right now.
  final Set<String> _busyCopies = {};

  /// Loads [track], whose file is at [path]. Where the file cannot be opened,
  /// like on a USB drive on Android, it is copied to the phone as [copyName]
  /// first. False if the deck could not load it.
  Future<bool> load(
    DjController dj,
    int deck,
    RekordboxFolder folder,
    RekordboxTrack track, {
    required String path,
    required String copyName,
  }) async {
    final dir = Directory(p.join((await getTemporaryDirectory()).path, 'rekordbox'));
    var file = File(path);
    final busy = <String>[];
    try {
      if (!await _canOpen(file)) {
        file = File(p.join(dir.path, copyName));
        final partial = File('${file.path}.part');
        busy.addAll([file.path, partial.path]);
        _busyCopies.addAll(busy);
        if (!await file.exists() || await file.length() != track.size) {
          await dir.create(recursive: true);
          await folder.copy(track.path, partial.path);
          // Always the same date, so a new copy finds its saved grid.
          await partial.setLastModified(DateTime.fromMillisecondsSinceEpoch(1000000000000));
          await partial.rename(file.path);
        }
      }
      await _saveGrid(folder, track, file, 'rekordbox_grid_$copyName');
      return await dj.loadFile(deck, file.path, title: track.title, artist: track.artist);
    } finally {
      _busyCopies.removeAll(busy);
      await _deleteUnused(dir, {dj.deckA.path, dj.deckB.path});
    }
  }

  static Future<bool> _canOpen(File file) async {
    try {
      await (await file.open()).close();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Hands rekordbox's BPM, key and grid to the deck through the analysis
  /// cache. Tracks without a steady grid are left for the deck to analyze.
  Future<void> _saveGrid(
    RekordboxFolder folder,
    RekordboxTrack track,
    File file,
    String savedAs,
  ) async {
    final List<RekordboxBeat> beats;
    try {
      beats = parseRekordboxGrid(await folder.read(track.analysisPath));
    } catch (_) {
      // No grid, or the drive is gone. One saved before is kept.
      return;
    }
    final isMp3 = p.extension(file.path).toLowerCase() == '.mp3';
    final grid = steadyRekordboxGrid(
      beats,
      key: track.key,
      shiftSec: isMp3 ? rekordboxMp3Shift(await _firstFrame(file)) : 0,
    );
    if (grid == null) return;
    // Grid edits made here are kept until the grid changes in rekordbox.
    final mark = '${sha1.convert(utf8.encode('${track.key} $beats'))}';
    final prefs = await SharedPreferences.getInstance();
    final cache = AnalysisCache.instance;
    final stat = await file.stat();
    final mtime = stat.modified.millisecondsSinceEpoch;
    if (prefs.getString(savedAs) == mark &&
        await cache.get(file.path, stat.size, mtime) != null) {
      return;
    }
    await cache.put(
      path: file.path,
      size: stat.size,
      mtime: mtime,
      bpm: grid.bpm,
      key: grid.key,
      beatOffset: grid.beatOffset,
    );
    await prefs.setString(savedAs, mark);
  }

  /// Start of the MP3 data, after the ID3 tag (which can hold a big picture).
  static Future<Uint8List> _firstFrame(File file) async {
    final f = await file.open();
    try {
      final head = await f.read(10);
      var start = 0;
      if (head.length == 10 && ascii.decode(head.sublist(0, 3), allowInvalid: true) == 'ID3') {
        start = 10 + (head[6] << 21 | head[7] << 14 | head[8] << 7 | head[9]);
      }
      await f.setPosition(start);
      return await f.read(8192);
    } finally {
      await f.close();
    }
  }

  Future<void> _deleteUnused(Directory dir, Set<String?> onDecks) async {
    try {
      await for (final file in dir.list()) {
        if (onDecks.contains(file.path) || _busyCopies.contains(file.path)) continue;
        await file.delete();
      }
    } catch (_) {}
  }
}
