import 'dart:convert';
import 'dart:typed_data';

import 'package:sidedeck/engine/track_analyzer.dart';

/// Reads what rekordbox writes when it exports to a device. The format is not
/// published; the layout follows Deep Symmetry's description, which Mixxx uses
/// too: https://djl-analysis.deepsymmetry.org/rekordbox-export-analysis/

class RekordboxTrack {
  RekordboxTrack({
    required this.title,
    required this.artist,
    required this.bpm,
    required this.key,
    required this.durationSec,
    required this.size,
    required this.path,
    required this.analysisPath,
  });

  final String title;
  final String artist;
  final double bpm;

  /// Same numbers as the engine: 0..11 major, 12..23 minor, -1 unknown.
  final int key;
  final int durationSec;
  final int size;

  /// Both start from the exported folder, without a slash in front.
  final String path;
  final String analysisPath;
}

/// A playlist, or a folder of playlists.
class RekordboxPlaylist {
  RekordboxPlaylist({
    required this.name,
    required this.isFolder,
    this.children = const [],
    this.tracks = const [],
  });

  final String name;
  final bool isFolder;
  final List<RekordboxPlaylist> children;
  final List<RekordboxTrack> tracks;
}

class RekordboxLibrary {
  RekordboxLibrary({required this.tracks, required this.playlists});

  final List<RekordboxTrack> tracks;
  final List<RekordboxPlaylist> playlists;
}

/// Parses `export.pdb`. Throws a [FormatException] if it is not one.
RekordboxLibrary parseRekordboxLibrary(Uint8List bytes) {
  try {
    return _PdbReader(bytes).read();
  } on RangeError {
    throw const FormatException('Damaged rekordbox library.');
  }
}

class _PdbReader {
  _PdbReader(this._bytes) : _data = ByteData.sublistView(_bytes);

  static const _tracks = 0;
  static const _artists = 2;
  static const _keys = 5;
  static const _playlistTree = 7;
  static const _playlistEntries = 8;

  static const _pageHeader = 40;
  static const _rowGroupSize = 0x24;

  final Uint8List _bytes;
  final ByteData _data;

  int _u8(int at) => _bytes[at];
  int _u16(int at) => _data.getUint16(at, Endian.little);
  int _u32(int at) => _data.getUint32(at, Endian.little);

  String _string(int at) {
    final kind = _u8(at);
    final String text;
    if (kind & 1 == 1) {
      text = latin1.decode(_bytes.sublist(at + 1, at + (kind >> 1)));
    } else {
      final end = at + _u16(at + 1);
      text = kind == 0x90
          ? String.fromCharCodes([for (var i = at + 4; i + 1 < end; i += 2) _u16(i)])
          : latin1.decode(_bytes.sublist(at + 4, end));
    }
    // Some strings hold stray null characters.
    return text.replaceAll('\x00', '');
  }

  /// Where each row of [table] starts.
  Iterable<int> _rows(int table) sync* {
    final pageSize = _u32(4);
    final tableCount = _u32(8);
    for (var t = 0; t < tableCount; t++) {
      final entry = 28 + 16 * t;
      if (_u32(entry) != table) continue;
      var page = _u32(entry + 8);
      final last = _u32(entry + 12);
      final seen = <int>{};
      while (seen.add(page)) {
        final start = page * pageSize;
        if (start + pageSize > _bytes.length || _u32(start + 8) != table) break;
        final hasRows = _u8(start + 27) & 0x40 == 0;
        final count = hasRows ? _u16(start + 24) & 0x1fff : 0;
        for (var i = 0; i < count; i++) {
          // Row positions are listed backwards from the end of the page, in
          // groups of 16 with a bit for each row that was not deleted.
          final group = start + pageSize - (i ~/ 16) * _rowGroupSize;
          if (_u16(group - 4) >> (i % 16) & 1 == 0) continue;
          yield start + _pageHeader + _u16(group - 6 - 2 * (i % 16));
        }
        if (page == last) break;
        page = _u32(start + 12);
      }
    }
  }

  RekordboxLibrary read() {
    if (_bytes.length < 28 || _u32(0) != 0 || _u32(4) < 0x200) {
      throw const FormatException('Not a rekordbox library.');
    }
    final keys = {for (final r in _rows(_keys)) _u32(r): _string(r + 8)};
    final artists = {
      for (final r in _rows(_artists))
        _u32(r + 4): _string(r + (_u16(r) & 4 != 0 ? _u16(r + 10) : _u8(r + 9))),
    };
    final tracks = {for (final r in _rows(_tracks)) _u32(r + 72): _track(r, keys, artists)};

    final entries = <int, List<(int, int)>>{};
    for (final r in _rows(_playlistEntries)) {
      entries.putIfAbsent(_u32(r + 8), () => []).add((_u32(r), _u32(r + 4)));
    }
    final children = <int, List<int>>{};
    for (final r in _rows(_playlistTree)) {
      children.putIfAbsent(_u32(r), () => []).add(r);
    }

    List<RekordboxPlaylist> playlistsIn(int parent) {
      // Taken out of the map, so a damaged file cannot loop forever.
      final rows = (children.remove(parent) ?? [])
        ..sort((a, b) => _u32(a + 8).compareTo(_u32(b + 8)));
      return [
        for (final r in rows)
          if (_u32(r + 16) != 0)
            RekordboxPlaylist(
              name: _string(r + 20),
              isFolder: true,
              children: playlistsIn(_u32(r + 12)),
            )
          else
            RekordboxPlaylist(
              name: _string(r + 20),
              isFolder: false,
              tracks: [
                for (final (_, id) in (entries[_u32(r + 12)] ?? <(int, int)>[])
                  ..sort((a, b) => a.$1.compareTo(b.$1)))
                  ?tracks[id],
              ],
            ),
      ];
    }

    return RekordboxLibrary(tracks: tracks.values.toList(), playlists: playlistsIn(0));
  }

  RekordboxTrack _track(int row, Map<int, String> keys, Map<int, String> artists) {
    String text(int i) => _string(row + _u16(row + 0x5e + 2 * i));
    String relative(String path) => path.replaceFirst(RegExp('^/+'), '');
    final path = relative(text(20));
    final title = text(17);
    return RekordboxTrack(
      title: title.isEmpty ? path.split('/').last : title,
      artist: artists[_u32(row + 68)] ?? '',
      bpm: _u32(row + 56) / 100,
      key: parseRekordboxKey(keys[_u32(row + 32)] ?? ''),
      durationSec: _u16(row + 84),
      size: _u32(row + 16),
      path: path,
      analysisPath: relative(text(14)),
    );
  }
}

/// rekordbox shows keys as `8A` or as `Am`, depending on its settings. Keys
/// written by other programs can also be in Open Key, like `1m`.
int parseRekordboxKey(String name) {
  final wheel = RegExp(r'^(\d{1,2})([ABDMabdm])$').firstMatch(name.trim());
  if (wheel != null) {
    final number = int.parse(wheel[1]!);
    if (number < 1 || number > 12) return -1;
    final letter = wheel[2]!.toUpperCase();
    // C major is 8B in Camelot and 1d in Open Key, and each step up the wheel
    // is a fifth.
    final cMajor = 'AB'.contains(letter) ? 8 : 1;
    final major = (number - cMajor) * 7 % 12;
    return 'BD'.contains(letter) ? major : 12 + (major + 9) % 12;
  }
  final classic = RegExp(r'^([A-G])([#♯b♭]?)\s*(m(?!aj))?').firstMatch(name.trim());
  if (classic == null) return -1;
  var root = const {'C': 0, 'D': 2, 'E': 4, 'F': 5, 'G': 7, 'A': 9, 'B': 11}[classic[1]]!;
  if ('#♯'.contains(classic[2]!) && classic[2]!.isNotEmpty) root++;
  if ('b♭'.contains(classic[2]!) && classic[2]!.isNotEmpty) root--;
  return root % 12 + (classic[3] == 'm' ? 12 : 0);
}

/// One beat: its place in the bar (1 is the downbeat), BPM × 100, and time.
typedef RekordboxBeat = ({int inBar, int tempo, int ms});

/// The beat grid in an analysis file (`ANLZ0000.DAT`). Empty if it has none.
List<RekordboxBeat> parseRekordboxGrid(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  if (bytes.length < 12 || latin1.decode(bytes.sublist(0, 4)) != 'PMAI') return const [];
  var at = data.getUint32(4);
  while (at + 24 <= bytes.length) {
    final length = data.getUint32(at + 8);
    if (length < 12) break;
    if (latin1.decode(bytes.sublist(at, at + 4)) == 'PQTZ') {
      final count = data.getUint32(at + 20);
      if (at + 24 + count * 8 > bytes.length) return const [];
      return [
        for (var p = at + 24; p < at + 24 + count * 8; p += 8)
          (inBar: data.getUint16(p), tempo: data.getUint16(p + 2), ms: data.getUint32(p + 4)),
      ];
    }
    at += length;
  }
  return const [];
}

/// The grid as one BPM and a first downbeat, which is all a deck can hold.
/// Null if there is no grid or its tempo changes. [shiftSec] is how much later
/// rekordbox hears the file than the engine (see [rekordboxMp3Shift]).
TrackAnalysis? steadyRekordboxGrid(
  List<RekordboxBeat> beats, {
  required int key,
  double shiftSec = 0,
}) {
  if (beats.length < 2 || beats.first.tempo == 0) return null;
  final first = beats.first.ms;
  var bpm = beats.first.tempo / 100;
  final span = beats.last.ms - first;
  if (span <= 0) return null;
  // The BPM is rounded to two decimals; over a long track that can drift, so
  // measure it when the last beat is not where the BPM puts it.
  final steps = beats.length - 1;
  if ((steps * 60000 / bpm - span).abs() > 2) bpm = steps * 60000 / span;
  final beatMs = 60000 / bpm;
  for (var i = 0; i < beats.length; i++) {
    if ((beats[i].ms - first - i * beatMs).abs() > 5) return null;
  }
  final downbeat = beats.indexWhere((b) => b.inBar == 1);
  return TrackAnalysis(
    bpm: bpm,
    key: key,
    beatOffset: (first + (downbeat < 0 ? 0 : downbeat) * beatMs) / 1000 - shiftSec,
  );
}

/// Seconds by which rekordbox's times are late for an MP3 played by the engine.
///
/// Encoders put silence in front of the music and note its length in the first
/// frame. The engine skips it and rekordbox does not. When LAME wrote that
/// frame and its checksum is right, rekordbox also plays the frame itself as
/// silence. Mixxx sorts files the same way, and it matches what was measured
/// against the beats of real exports: 0, 25 and 51 ms.
///
/// [frame] is the start of the file after any ID3 tag.
double rekordboxMp3Shift(Uint8List frame) {
  var at = 0;
  while (at + 4 <= frame.length && !_isMp3Header(frame, at)) {
    at++;
  }
  if (at + 4 > frame.length) return 0;
  final version = frame[at + 1] >> 3 & 3; // 3 is MPEG 1, 2 is MPEG 2, 0 is 2.5
  final mono = frame[at + 3] >> 6 == 3;
  final mpeg1 = version == 3;
  final rate = const [44100, 48000, 32000][frame[at + 2] >> 2 & 3] ~/
      (mpeg1 ? 1 : (version == 2 ? 2 : 4));
  final tag = at + 4 + (mpeg1 ? (mono ? 17 : 32) : (mono ? 9 : 17));
  if (tag + 8 > frame.length) return 0;
  final name = latin1.decode(frame.sublist(tag, tag + 4));
  if (name != 'Xing' && name != 'Info') return 0;
  final flags = frame[tag + 7];
  final encoder = tag +
      8 +
      (flags & 1 != 0 ? 4 : 0) +
      (flags & 2 != 0 ? 4 : 0) +
      (flags & 4 != 0 ? 100 : 0) +
      (flags & 8 != 0 ? 4 : 0);
  if (encoder + 36 > frame.length || frame[encoder] == 0) return 0;

  // The decoder itself adds 529 samples to the encoder's silence.
  var samples = (frame[encoder + 21] << 4 | frame[encoder + 22] >> 4) + 529;
  final isLame = latin1.decode(frame.sublist(encoder, encoder + 4)) == 'LAME';
  final checksum = frame[encoder + 34] << 8 | frame[encoder + 35];
  if (isLame && _crc16(frame, at, encoder + 34) == checksum) {
    samples += mpeg1 ? 1152 : 576;
  }
  return samples / rate;
}

bool _isMp3Header(Uint8List b, int at) =>
    b[at] == 0xff &&
    b[at + 1] & 0xe0 == 0xe0 &&
    b[at + 1] >> 3 & 3 != 1 && // version
    b[at + 1] >> 1 & 3 == 1 && // layer 3
    b[at + 2] >> 4 != 0 && // bitrate
    b[at + 2] >> 4 != 15 &&
    b[at + 2] >> 2 & 3 != 3; // sample rate

int _crc16(Uint8List bytes, int from, int to) {
  var crc = 0;
  for (var i = from; i < to; i++) {
    crc ^= bytes[i];
    for (var bit = 0; bit < 8; bit++) {
      crc = crc & 1 != 0 ? crc >> 1 ^ 0xa001 : crc >> 1;
    }
  }
  return crc;
}
