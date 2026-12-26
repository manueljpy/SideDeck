import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sidedeck/engine/analysis_cache.dart';
import 'package:sidedeck/engine/music_utils.dart';
import 'package:sidedeck/engine/track_analyzer.dart';
import 'package:sidedeck/rekordbox/rekordbox_db.dart';
import 'package:sidedeck/rekordbox/rekordbox_folder.dart';
import 'package:sidedeck/rekordbox/rekordbox_loader.dart';
import 'package:sidedeck/state/dj_controller.dart';

class LibraryTrack {
  LibraryTrack({
    required this.path,
    required this.title,
    this.artist = '',
    this.durationMs = 0,
    this.bpm,
    this.key,
    this.rekordbox,
  });

  final String path;
  final String title;
  final String artist;
  final int durationMs;
  final double? bpm;
  final int? key;

  /// Set if the song comes from a rekordbox library.
  final RekordboxTrack? rekordbox;

  /// Name of the phone's copy of a rekordbox song that cannot be opened directly.
  late final String copyName =
      '${sha1.convert(utf8.encode(path))}${p.extension(path).toLowerCase()}';

  /// Whether a deck that has [deckPath] loaded has this song.
  bool isLoadedFrom(String deckPath) =>
      deckPath == path || rekordbox != null && p.basename(deckPath) == copyName;

  bool get hasAnalysis => bpm != null && bpm! > 0;

  LibraryTrack copyWith({int? durationMs, double? bpm, int? key}) {
    return LibraryTrack(
      path: path,
      title: title,
      artist: artist,
      durationMs: durationMs ?? this.durationMs,
      bpm: bpm ?? this.bpm,
      key: key ?? this.key,
      rekordbox: rekordbox,
    );
  }
}

/// Song paths listed in an M3U file. Relative ones start from [baseDir].
List<String> parseM3u(List<int> bytes, String baseDir) {
  String text;
  try {
    text = utf8.decode(bytes);
  } on FormatException {
    text = latin1.decode(bytes);
  }
  final paths = <String>[];
  for (final raw in const LineSplitter().convert(text)) {
    var line = raw.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    if (line.startsWith('file:')) {
      try {
        line = Uri.parse(line).toFilePath(windows: false);
      } catch (_) {
        continue;
      }
    }
    paths.add(p.posix.normalize(p.posix.join(baseDir, line.replaceAll('\\', '/'))));
  }
  return paths;
}

/// A playlist from an M3U file or a rekordbox library, or a rekordbox folder
/// of playlists.
class LocalPlaylist {
  LocalPlaylist({required this.name, this.songs = const {}, this.children});

  factory LocalPlaylist.fromRekordbox(RekordboxPlaylist playlist, String folder) => LocalPlaylist(
        name: playlist.name,
        songs: {for (final t in playlist.tracks) '$folder/${t.path}'},
        children: playlist.isFolder
            ? [for (final pl in playlist.children) LocalPlaylist.fromRekordbox(pl, folder)]
            : null,
      );

  final String name;

  /// Paths of its songs that are in the library.
  final Set<String> songs;

  /// Null unless it is a folder.
  final List<LocalPlaylist>? children;

  bool get isFolder => children != null;
}

enum LibraryView { songs, folders, playlists }

/// Folders and songs directly inside [folder]. Only folders with songs
/// somewhere below them are listed.
({List<String> folders, List<LibraryTrack> songs}) folderContents(
  String folder,
  List<LibraryTrack> tracks,
) {
  final prefix = folder.endsWith('/') ? folder : '$folder/';
  final folders = <String>{};
  final songs = <LibraryTrack>[];
  for (final t in tracks) {
    if (!t.path.startsWith(prefix)) continue;
    final slash = t.path.indexOf('/', prefix.length);
    if (slash < 0) {
      songs.add(t);
    } else {
      folders.add(t.path.substring(0, slash));
    }
  }
  return (
    folders: folders.toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase())),
    songs: songs,
  );
}

class LibraryController extends ChangeNotifier {
  LibraryController() {
    restore();
  }

  final AnalysisCache _cache = AnalysisCache.instance;
  final List<LibraryTrack> tracks = [];
  final List<LocalPlaylist> playlists = [];

  // Kept here so the library reopens where it was left.
  LibraryView view = LibraryView.songs;

  /// Open playlist folders, then the open playlist.
  final List<LocalPlaylist> _openPlaylists = [];
  LocalPlaylist? get openPlaylist => _openPlaylists.lastOrNull;
  String? _openFolder;

  String query = '';
  TrackSort sort = TrackSort.name;
  bool loading = false;
  String? error;
  String? folderPath;

  /// The picked folder could not be opened, like a USB drive not plugged in.
  bool folderMissing = false;

  /// What the Android folder picker returned for [folderPath].
  String? _folderUri;
  RekordboxFolder? _rekordbox;
  final _rekordboxLoader = RekordboxLoader();

  /// The app's own folder in the Files app. iPhone only.
  String? _docsPath;
  bool _disposed = false;
  int _scans = 0;

  bool analyzing = false;
  bool _cancelAnalyze = false;
  int analyzeDone = 0;
  int analyzeTotal = 0;
  String? analyzingPath;

  bool _matches(String text) => text.toLowerCase().contains(query.trim().toLowerCase());

  List<LibraryTrack> _filter(Iterable<LibraryTrack> src) =>
      src.where((t) => _matches(t.title) || _matches(t.artist)).toList();

  /// Songs to show in the current view.
  List<LibraryTrack> get filtered {
    switch (view) {
      case LibraryView.songs:
        return _filter(tracks);
      case LibraryView.folders:
        final folder = currentFolder;
        return folder == null ? [] : _filter(folderContents(folder, tracks).songs);
      case LibraryView.playlists:
        final songs = openPlaylist?.songs;
        return songs == null ? [] : _filter(tracks.where((t) => songs.contains(t.path)));
    }
  }

  /// Playlists to show at the top or in the open folder of playlists.
  List<LocalPlaylist> get filteredPlaylists {
    final open = openPlaylist;
    final all = open == null ? playlists : open.children ?? const <LocalPlaylist>[];
    return all.where((pl) => _matches(pl.name)).toList();
  }

  /// Top folders that have songs: the main one and, on iPhone, the app's own.
  List<String> get _roots => [
        for (final root in [folderPath, _docsPath])
          if (root != null && tracks.any((t) => t.path.startsWith('$root/'))) root,
      ];

  /// Null while choosing between top folders.
  String? get currentFolder {
    if (_openFolder != null) return _openFolder;
    final roots = _roots;
    return roots.length == 1 ? roots.single : null;
  }

  List<String> get filteredFolders {
    final folder = currentFolder;
    final folders = folder == null ? _roots : folderContents(folder, tracks).folders;
    return folders.where((f) => _matches(folderName(f))).toList();
  }

  String folderName(String path) => path == _docsPath ? 'SideDeck' : p.basename(path);

  /// Name of the open folder or playlist, null at the top of a view.
  String? get openName => switch (view) {
        LibraryView.songs => null,
        LibraryView.folders => _openFolder == null ? null : folderName(_openFolder!),
        LibraryView.playlists => openPlaylist?.name,
      };

  void setView(LibraryView value) {
    view = value;
    setQuery('');
  }

  void openFolder(String path) {
    _openFolder = path;
    setQuery('');
  }

  void showPlaylist(LocalPlaylist playlist) {
    _openPlaylists.add(playlist);
    setQuery('');
  }

  /// Leaves the open folder or playlist.
  void goBack() {
    if (view == LibraryView.playlists) {
      _openPlaylists.removeLast();
    } else {
      final roots = _roots;
      final parent = p.dirname(_openFolder!);
      final atTop = roots.contains(_openFolder) ||
          (roots.length == 1 && roots.single == parent);
      _openFolder = atTop ? null : parent;
    }
    setQuery('');
  }

  /// Songs SideDeck analyzes. Rekordbox songs come analyzed.
  Iterable<LibraryTrack> get _analyzable => tracks.where((t) => t.rekordbox == null);

  bool get canAnalyze => _analyzable.isNotEmpty;

  int get unanalyzedCount => _analyzable.where((t) => !t.hasAnalysis).length;

  Future<bool> ensurePermission() async {
    if (!Platform.isAndroid) return true;
    final audio = await Permission.audio.request();
    if (audio.isGranted) return true;
    final storage = await Permission.storage.request();
    return storage.isGranted;
  }

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelAnalyze = true;
    super.dispose();
  }

  static const _io = MethodChannel('sidedeck/audio');

  Future<void> restore() => _open(() async {
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString('library_folder');
        // iPhone needs its saved permission to open the folder again.
        folderPath = Platform.isIOS ? await _io.invokeMethod<String>('restoreFolder') : saved;
        _folderUri = prefs.getString('library_folder_uri');
        await _scan();
        if (folderPath == null && saved != null) folderMissing = true;
      });

  /// Looks for the folder again if it was not there, so a USB drive plugged in
  /// later just appears.
  Future<void> retryMissing() async {
    if (folderMissing && !loading && !analyzing) await restore();
  }

  Future<void> pickFolder() => _open(() async {
        await ensurePermission();
        final String? path;
        String? uri;
        if (Platform.isIOS) {
          path = await _io.invokeMethod<String>('pickFolder');
        } else {
          final picked = await _io.invokeMapMethod<String, String>('pickFolder');
          path = picked?['path'];
          uri = picked?['uri'];
        }
        if (path == null) return;
        folderPath = path;
        _folderUri = uri;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('library_folder', path);
        if (uri != null) await prefs.setString('library_folder_uri', uri);
        _openFolder = null;
        _openPlaylists.clear();
        await _scan();
      });

  Future<void> _open(Future<void> Function() work) async {
    loading = true;
    error = null;
    _emit();
    try {
      await work();
    } on PlatformException catch (e) {
      error = e.message ?? e.code;
    } catch (e) {
      error = e.toString();
    }
    loading = false;
    _emit();
  }

  /// Fills the library with the songs and playlists of the main folder.
  Future<void> _scan() async {
    _scans++;
    tracks.clear();
    playlists.clear();
    final folder = folderPath;
    _docsPath = null;
    if (Platform.isIOS) {
      final docs = (await getApplicationDocumentsDirectory()).path;
      // The same folder can come with or without /private in front.
      String plain(String path) => path.replaceFirst(RegExp('^/private/'), '/');
      final picked = folder == null ? null : plain(folder);
      if (picked == null || (picked != plain(docs) && !p.isWithin(plain(docs), picked))) {
        _docsPath = docs;
      }
    }

    final isRekordbox = folder != null && await _readRekordbox(folder);
    folderMissing = folder != null && !isRekordbox && !await Directory(folder).exists();

    final m3uFiles = <File>[];
    for (final root in [if (!isRekordbox) folder, _docsPath]) {
      if (root == null || !await Directory(root).exists()) continue;
      await for (final entity in Directory(root).list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final ext = p.extension(entity.path).toLowerCase();
        if (isNativeAudioExtension(ext)) {
          await _addPath(entity.path);
        } else if (ext == '.m3u' || ext == '.m3u8') {
          m3uFiles.add(entity);
        }
      }
    }

    // Playlists made on a computer may not match upper and lower case.
    final byPath = {for (final t in tracks) t.path.toLowerCase(): t.path};
    final m3u = <LocalPlaylist>[];
    for (final file in m3uFiles) {
      final listed = parseM3u(await file.readAsBytes(), p.dirname(file.path));
      m3u.add(LocalPlaylist(
        name: p.basenameWithoutExtension(file.path),
        songs: {for (final path in listed) ?byPath[path.toLowerCase()]},
      ));
    }
    m3u.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    playlists.addAll(m3u);
    unawaited(_readDurations());
  }

  /// Fills the library from the rekordbox export in [folder]. False if there is
  /// none that can be read.
  Future<bool> _readRekordbox(String folder) async {
    final root = Platform.isAndroid ? _folderUri : folder;
    if (root == null) return false;
    final source = RekordboxFolder(root);
    final bytes = await source.readLibrary();
    if (bytes == null) return false;
    final RekordboxLibrary library;
    try {
      library = await _parseRekordbox(bytes);
    } on FormatException catch (e) {
      error = e.message;
      return false;
    }
    _rekordbox = source;
    for (final t in library.tracks) {
      tracks.add(LibraryTrack(
        path: '$folder/${t.path}',
        title: t.title,
        artist: t.artist,
        durationMs: t.durationSec * 1000,
        bpm: t.bpm,
        key: t.key,
        rekordbox: t,
      ));
    }
    playlists.addAll([
      for (final pl in library.playlists) LocalPlaylist.fromRekordbox(pl, folder),
    ]);
    return true;
  }

  // Static so the isolate gets only the bytes, not this controller.
  static Future<RekordboxLibrary> _parseRekordbox(Uint8List bytes) =>
      Isolate.run(() => parseRekordboxLibrary(bytes));

  /// Loads [track] on a deck. False if the deck could not load it, an exception
  /// if a rekordbox song could not be copied.
  Future<bool> load(DjController dj, int deck, LibraryTrack track) async {
    final source = track.rekordbox;
    final ok = source == null
        ? await dj.loadFile(deck, track.path, title: track.title, artist: track.artist)
        : await _rekordboxLoader.load(dj, deck, _rekordbox!, source,
            path: track.path, copyName: track.copyName);
    if (ok) upsertAnalysis(track.path, bpm: dj.deck(deck).bpm, key: dj.deck(deck).key);
    return ok;
  }

  /// Opening every song to get its length is slow in a big library, so the
  /// list shows first and lengths fill in.
  Future<void> _readDurations() async {
    const batch = 50;
    final scan = _scans;
    // Rekordbox songs are first and have their length.
    final start = tracks.where((t) => t.rekordbox != null).length;
    for (var i = start; i < tracks.length; i += batch) {
      final seconds = await fileDurationsOffUi(
        [for (final t in tracks.skip(i).take(batch)) t.path],
      );
      if (_disposed || scan != _scans) return;
      for (var j = 0; j < seconds.length; j++) {
        tracks[i + j] = tracks[i + j].copyWith(durationMs: (seconds[j] * 1000).round());
      }
      _emit();
    }
  }

  Future<void> _addPath(String path) async {
    final name = p.basenameWithoutExtension(path);
    final parsed = splitTitleArtist(name);
    double? bpm;
    int? key;
    try {
      final stat = await File(path).stat();
      final cached = await _cache.get(
        path,
        stat.size,
        stat.modified.millisecondsSinceEpoch,
      );
      if (cached != null && cached.bpm > 0) {
        bpm = cached.bpm;
        key = cached.key;
      }
    } catch (_) {}
    tracks.add(LibraryTrack(
      path: path,
      title: parsed.title,
      artist: parsed.artist,
      bpm: bpm,
      key: key,
    ));
  }

  void setQuery(String q) {
    query = q;
    _emit();
  }

  void setSort(TrackSort value) {
    if (sort == value) return;
    sort = value;
    _emit();
  }

  void upsertAnalysis(String path, {double? bpm, int? key}) {
    final i = tracks.indexWhere((t) => t.path == path);
    if (i < 0) return;
    tracks[i] = tracks[i].copyWith(bpm: bpm, key: key);
    _emit();
  }

  void cancelAnalyze() {
    _cancelAnalyze = true;
  }

  /// Returns the paths that were successfully analyzed, so callers can refresh
  /// anything holding the old values (e.g. a deck with the track loaded).
  Future<List<String>> analyzePath(String path) async {
    if (analyzing) return const [];
    return _analyzeList([path]);
  }

  Future<List<String>> analyzeMissing() async {
    final pending = _analyzable.where((t) => !t.hasAnalysis).map((t) => t.path).toList();
    return _analyzeList(pending);
  }

  Future<List<String>> analyzeAll() async {
    return _analyzeList(_analyzable.map((t) => t.path).toList());
  }

  Future<List<String>> _analyzeList(List<String> paths) async {
    final analyzed = <String>[];
    if (paths.isEmpty || analyzing) return analyzed;
    analyzing = true;
    _cancelAnalyze = false;
    analyzeDone = 0;
    analyzeTotal = paths.length;
    error = null;
    _emit();
    try {
      for (final path in paths) {
        if (_cancelAnalyze) break;
        analyzingPath = path;
        _emit();
        final result = await analyzeTrackFileOffUi(path);
        analyzeDone++;
        if (result == null) continue;
        try {
          final stat = await File(path).stat();
          await _cache.put(
            path: path,
            size: stat.size,
            mtime: stat.modified.millisecondsSinceEpoch,
            bpm: result.bpm,
            key: result.key,
            beatOffset: result.beatOffset,
          );
        } catch (_) {}
        upsertAnalysis(path, bpm: result.bpm, key: result.key);
        analyzed.add(path);
      }
    } catch (e) {
      error = e.toString();
    }
    analyzing = false;
    analyzingPath = null;
    analyzeTotal = 0;
    analyzeDone = 0;
    _emit();
    return analyzed;
  }
}

