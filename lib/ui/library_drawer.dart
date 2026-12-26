import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:sidedeck/engine/analysis_cache.dart';
import 'package:sidedeck/engine/music_utils.dart';
import 'package:sidedeck/engine/track_analyzer.dart';
import 'package:sidedeck/state/dj_controller.dart';
import 'package:sidedeck/state/library_controller.dart';
import 'package:sidedeck/subsonic/subsonic_client.dart';
import 'package:sidedeck/theme/sidedeck_theme.dart';

/// Modal library overlay (opened from the Library button).
class LibraryOverlay extends StatefulWidget {
  const LibraryOverlay({
    super.key,
    required this.dj,
    required this.library,
    this.onOpenSettings,
  });

  final DjController dj;
  final LibraryController library;
  final VoidCallback? onOpenSettings;

  @override
  State<LibraryOverlay> createState() => _LibraryOverlayState();
}

class _LibraryOverlayState extends State<LibraryOverlay> {
  SubsonicClient? _client;
  List<SubsonicTrack> _remote = [];
  List<SubsonicPlaylist> _playlists = [];
  SubsonicPlaylist? _openPlaylist;
  bool _searching = false;
  bool _remoteLoading = false;
  String? _remoteError;
  String? _remoteBusyId;
  String? _remoteBusyLabel;
  final Map<String, TrackAnalysis> _remoteMeta = {};
  final _cache = AnalysisCache.instance;
  final _search = TextEditingController();
  int _tab = 0;

  /// Tapped song (local path or remote id). Its buttons say Load A / Load B.
  String? _tappedSong;

  /// Rekordbox song being loaded and its deck.
  (String, int)? _copying;

  @override
  void initState() {
    super.initState();
    _search.text = widget.library.query;
    _loadClient();
    widget.library.addListener(_onLib);
    widget.dj.addListener(_onLib);
  }

  void _onLib() {
    // Opening a folder or playlist clears the filter.
    if (_tab == 0 && _search.text != widget.library.query) {
      _search.text = widget.library.query;
    }
    if (mounted) setState(() {});
  }

  Future<void> _loadClient() async {
    _client = await SubsonicClient.fromPrefs();
    if (!mounted) return;
    setState(() {});
    if (_client != null) await _loadPlaylists();
  }

  @override
  void dispose() {
    widget.library.removeListener(_onLib);
    widget.dj.removeListener(_onLib);
    _search.dispose();
    super.dispose();
  }

  Future<void> _hydrateRemoteMeta(List<SubsonicTrack> tracks) async {
    for (final t in tracks) {
      final path = await _client?.cachedPathIfPresent(t);
      if (path == null) continue;
      try {
        final stat = await File(path).stat();
        final cached = await _cache.get(
          path,
          stat.size,
          stat.modified.millisecondsSinceEpoch,
        );
        if (cached != null) {
          _remoteMeta[t.id] = cached;
        }
      } catch (_) {}
    }
  }

  Future<void> _loadPlaylists() async {
    if (_client == null) return;
    setState(() {
      _remoteLoading = true;
      _remoteError = null;
      _searching = false;
      _openPlaylist = null;
      _remote = [];
    });
    try {
      final lists = await _client!.playlists();
      lists.sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      if (!mounted) return;
      setState(() => _playlists = lists);
    } catch (e) {
      if (!mounted) return;
      setState(() => _remoteError = e.toString());
    } finally {
      if (mounted) setState(() => _remoteLoading = false);
    }
  }

  Future<void> _openRemotePlaylist(SubsonicPlaylist playlist) async {
    if (_client == null) return;
    setState(() {
      _remoteLoading = true;
      _remoteError = null;
      _searching = false;
      _openPlaylist = playlist;
      _remote = [];
    });
    try {
      final tracks = await _client!.playlistTracks(playlist.id);
      await _hydrateRemoteMeta(tracks);
      if (!mounted) return;
      setState(() => _remote = tracks);
    } catch (e) {
      if (!mounted) return;
      setState(() => _remoteError = e.toString());
    } finally {
      if (mounted) setState(() => _remoteLoading = false);
    }
  }

  Future<void> _searchRemote(String q) async {
    if (_client == null) return;
    final query = q.trim();
    if (query.isEmpty) {
      await _loadPlaylists();
      return;
    }
    setState(() {
      _remoteLoading = true;
      _remoteError = null;
      _searching = true;
      _openPlaylist = null;
    });
    try {
      final tracks = await _client!.search(query);
      await _hydrateRemoteMeta(tracks);
      if (!mounted) return;
      setState(() => _remote = tracks);
    } catch (e) {
      if (!mounted) return;
      setState(() => _remoteError = e.toString());
    } finally {
      if (mounted) setState(() => _remoteLoading = false);
    }
  }

  Future<void> _loadRemote(SubsonicTrack track, int deck) async {
    if (_client == null) return;
    setState(() {
      _remoteBusyId = track.id;
      _remoteBusyLabel = 'Downloading…';
    });
    try {
      final path = await _client!.cacheTrack(track);
      if (mounted) {
        setState(() => _remoteBusyLabel = 'Loading…');
      }
      final ok = await widget.dj.loadFile(
        deck,
        path,
        title: track.title,
        artist: track.artist,
      );
      if (ok) {
        widget.library.upsertAnalysis(
          path,
          bpm: widget.dj.deck(deck).bpm,
          key: widget.dj.deck(deck).key,
        );
        _remoteMeta[track.id] = TrackAnalysis(
          bpm: widget.dj.deck(deck).bpm,
          key: widget.dj.deck(deck).key,
          beatOffset: widget.dj.deck(deck).beatOffset,
        );
        if (mounted) Navigator.pop(context);
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(widget.dj.engineError ?? 'Load failed')),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Load failed: $e')),
      );
    } finally {
      if (mounted) {
        setState(() {
          _remoteBusyId = null;
          _remoteBusyLabel = null;
        });
      }
    }
  }

  Future<void> _analyzeRemote(SubsonicTrack track) async {
    if (_client == null || _remoteBusyId != null) return;
    setState(() {
      _remoteBusyId = track.id;
      _remoteBusyLabel = 'Downloading…';
    });
    try {
      final path = await _client!.cacheTrack(track);
      if (mounted) setState(() => _remoteBusyLabel = 'Analyzing…');
      final result = await analyzeTrackFileOffUi(path);
      if (result == null) {
        throw Exception('Analyze failed');
      }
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
      if (!mounted) return;
      setState(() => _remoteMeta[track.id] = result);
      await widget.dj.reloadIfLoaded(
        path,
        title: track.title,
        artist: track.artist,
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Analyze failed: $e')),
      );
    } finally {
      if (mounted) {
        setState(() {
          _remoteBusyId = null;
          _remoteBusyLabel = null;
        });
      }
    }
  }

  Future<void> _analyzeLocal(LibraryTrack t) async {
    final analyzed = await widget.library.analyzePath(t.path);
    await _reloadAnalyzedDecks(analyzed);
  }

  Future<void> _reloadAnalyzedDecks(List<String> paths) async {
    for (final path in paths) {
      await widget.dj.reloadIfLoaded(path);
    }
  }

  Future<void> _loadLocal(LibraryTrack t, int deck) async {
    // Rekordbox songs may have to be copied to the phone first.
    if (t.rekordbox != null) setState(() => _copying = (t.path, deck));
    try {
      final ok = await widget.library.load(widget.dj, deck, t);
      if (ok && mounted) Navigator.pop(context);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not read ${t.title}. Is its drive still plugged in?')),
      );
    } finally {
      if (mounted) setState(() => _copying = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final lib = widget.library;
    final tracks = _sorted(
      lib.filtered,
      (t) => (title: t.title, artist: t.artist, bpm: t.bpm, key: t.key),
    );

    final page = Material(
      color: SideDeckTheme.panel,
      child: SafeArea(
        left: false,
        right: false,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 4, 4),
              child: Row(
                children: [
                  _tabBtn('Local', 0),
                  _tabBtn('Remote', 1),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SizedBox(
                      height: 36,
                      child: TextField(
                        controller: _search,
                        style: const TextStyle(fontSize: 13),
                        decoration: InputDecoration(
                          hintText: _tab == 0 ? 'Filter…' : 'Search server, or browse playlists',
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                          prefixIcon: const Icon(Icons.search, size: 18),
                          prefixIconConstraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                        onChanged: (v) {
                          if (_tab == 0) widget.library.setQuery(v);
                          if (_tab == 1 && v.trim().isEmpty && _searching) {
                            _loadPlaylists();
                          }
                        },
                        onSubmitted: (v) {
                          if (_tab == 1) _searchRemote(v);
                        },
                      ),
                    ),
                  ),
                  PopupMenuButton<TrackSort>(
                    tooltip: 'Sort',
                    padding: EdgeInsets.zero,
                    icon: const Icon(Icons.sort, size: 22),
                    onSelected: widget.library.setSort,
                    itemBuilder: (context) => [
                      _sortItem(TrackSort.name, 'Name'),
                      _sortItem(TrackSort.artist, 'Artist'),
                      _sortItem(TrackSort.bpm, 'BPM'),
                      _sortItem(TrackSort.key, 'Key'),
                    ],
                  ),
                  if (_tab == 0) ...[
                    if (lib.analyzing)
                      IconButton(
                        tooltip: 'Stop analysis',
                        visualDensity: VisualDensity.compact,
                        onPressed: lib.cancelAnalyze,
                        icon: const Icon(Icons.stop, size: 22),
                      )
                    else
                      PopupMenuButton<String>(
                        tooltip: 'Analyze BPM / grid',
                        enabled: lib.canAnalyze,
                        padding: EdgeInsets.zero,
                        icon: const Icon(Icons.graphic_eq, size: 22),
                        onSelected: (v) async {
                          if (v == 'missing') {
                            await _reloadAnalyzedDecks(await lib.analyzeMissing());
                          } else if (v == 'all') {
                            await _reloadAnalyzedDecks(await lib.analyzeAll());
                          }
                        },
                        itemBuilder: (context) => [
                          PopupMenuItem(
                            value: 'missing',
                            enabled: lib.unanalyzedCount > 0,
                            child: Text(
                              lib.unanalyzedCount > 0
                                  ? 'Analyze missing (${lib.unanalyzedCount})'
                                  : 'Analyze missing',
                            ),
                          ),
                          const PopupMenuItem(
                            value: 'all',
                            child: Text('Re-analyze all'),
                          ),
                        ],
                      ),
                    IconButton(
                      tooltip: 'Pick folder',
                      visualDensity: VisualDensity.compact,
                      onPressed: lib.loading || lib.analyzing ? null : lib.pickFolder,
                      icon: const Icon(Icons.folder_open, size: 22),
                    ),
                  ],
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close, size: 22),
                  ),
                ],
              ),
            ),
            if (lib.analyzing || widget.dj.loadingDeck != null || lib.error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                child: _statusLine(lib),
              ),
            if (_tab == 0) _localHeader(tracks.length),
            if (_tab == 1 && _openPlaylist != null) _playlistHeader(),
            Expanded(
              child: _tab == 0 ? _localList(tracks) : _remoteList(),
            ),
          ],
        ),
      ),
    );
    return PopScope(
      canPop: _tab != 0 || lib.openName == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) lib.goBack();
      },
      child: page,
    );
  }

  CheckedPopupMenuItem<TrackSort> _sortItem(TrackSort value, String label) {
    return CheckedPopupMenuItem(
      value: value,
      checked: widget.library.sort == value,
      child: Text(label),
    );
  }

  List<T> _sorted<T>(
    List<T> src,
    ({String title, String artist, double? bpm, int? key}) Function(T) meta,
  ) {
    final list = List<T>.from(src);
    list.sort((a, b) {
      final x = meta(a);
      final y = meta(b);
      return compareTrackSort(
        widget.library.sort,
        x.title,
        x.artist,
        x.bpm,
        x.key,
        y.title,
        y.artist,
        y.bpm,
        y.key,
      );
    });
    return list;
  }

  Widget? _trackArtist(String artist, {String? status}) {
    final line = (status == null || status.isEmpty)
        ? artist
        : (artist.isEmpty ? status : '$artist · $status');
    if (line.isEmpty) return null;
    return Text(
      line,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(color: SideDeckTheme.muted, fontSize: 12),
    );
  }

  Color? _compatibleKeyColor(int? key) {
    if (key == null || key < 0) return null;
    Color? color;
    for (var i = 0; i < 2; i++) {
      final d = widget.dj.deck(i);
      if (!d.loaded || d.key < 0 || !keysCompatible(d.key, key)) continue;
      final accent = i == 0 ? SideDeckTheme.accentA : SideDeckTheme.accentB;
      if (color != null && color != accent) return SideDeckTheme.text;
      color = accent;
    }
    return color;
  }

  Widget _trackMeta(double? bpm, int? key, double durationSec) {
    final hasBpm = bpm != null && bpm > 0;
    final hasKey = key != null && key >= 0;
    final keyColor = _compatibleKeyColor(key);
    return Padding(
      padding: const EdgeInsets.only(left: 4, right: 2),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Text(
            hasBpm ? bpm.toStringAsFixed(1) : '—',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: hasBpm ? SideDeckTheme.text : SideDeckTheme.muted,
            ),
          ),
          if (durationSec > 0 || hasKey)
            Text.rich(
              TextSpan(
                style: const TextStyle(color: SideDeckTheme.muted, fontSize: 11),
                children: [
                  if (durationSec > 0) TextSpan(text: formatDuration(durationSec)),
                  if (durationSec > 0 && hasKey) const TextSpan(text: '  '),
                  if (hasKey)
                    TextSpan(
                      text: formatKey(key),
                      style: keyColor == null
                          ? null
                          : TextStyle(color: keyColor, fontWeight: FontWeight.w700),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _tabBtn(String label, int i) {
    return _pillBtn(label, _tab == i, () {
      setState(() => _tab = i);
      if (i == 1 && _client != null && !_searching && _openPlaylist == null && _playlists.isEmpty) {
        _loadPlaylists();
      }
    });
  }

  Widget _pillBtn(String label, bool on, VoidCallback onPressed) {
    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: TextButton(
        style: TextButton.styleFrom(
          minimumSize: const Size(0, 32),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          visualDensity: VisualDensity.compact,
          foregroundColor: on ? Colors.white : SideDeckTheme.muted,
          backgroundColor: on ? SideDeckTheme.panelAlt : Colors.transparent,
        ),
        onPressed: onPressed,
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13,
            fontWeight: on ? FontWeight.w800 : FontWeight.w500,
          ),
        ),
      ),
    );
  }

  Widget _statusLine(LibraryController lib) {
    if (lib.error != null) {
      return Text(
        lib.error!,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(color: Colors.redAccent, fontSize: 12),
      );
    }
    if (lib.analyzing) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LinearProgressIndicator(
            minHeight: 2,
            value: lib.analyzeTotal == 0 ? null : lib.analyzeDone / lib.analyzeTotal,
          ),
          const SizedBox(height: 2),
          Text(
            'Analyzing ${lib.analyzeDone + 1}/${lib.analyzeTotal}'
            '${lib.analyzingPath == null ? '' : ' — ${p.basename(lib.analyzingPath!)}'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11, color: SideDeckTheme.muted),
          ),
        ],
      );
    }
    return Row(
      children: [
        const SizedBox(
          width: 12,
          height: 12,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            'Loading ${widget.dj.loadingTitle ?? 'track'} → '
            '${widget.dj.loadingDeck == 0 ? 'A' : 'B'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 11, color: SideDeckTheme.muted),
          ),
        ),
      ],
    );
  }

  Widget _songRow({
    required String id,
    required bool busyThis,
    String? analyzeTooltip,
    VoidCallback? onAnalyze,
    required String title,
    required String artist,
    String? status,
    required double? bpm,
    required int? key,
    required double durationSec,
    required List<Widget> actions,
  }) {
    return InkWell(
      onTap: () => setState(() => _tappedSong = _tappedSong == id ? null : id),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(2, 4, 8, 4),
        child: Row(
          children: [
            SizedBox(
              width: 32,
              height: 32,
              child: busyThis
                  ? const Padding(
                      padding: EdgeInsets.all(6),
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : analyzeTooltip == null
                  ? null
                  : IconButton(
                      tooltip: analyzeTooltip,
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints.tightFor(width: 32, height: 32),
                      onPressed: onAnalyze,
                      icon: const Icon(Icons.graphic_eq, size: 20),
                    ),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
                  ?_trackArtist(artist, status: status),
                ],
              ),
            ),
            _trackMeta(bpm, key, durationSec),
            const SizedBox(width: 6),
            AnimatedSize(
              duration: const Duration(milliseconds: 150),
              alignment: Alignment.centerRight,
              child: Row(mainAxisSize: MainAxisSize.min, children: actions),
            ),
          ],
        ),
      ),
    );
  }

  Widget _localHeader(int songCount) {
    final lib = widget.library;
    final name = lib.openName;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 0, 12, 4),
      child: Row(
        children: [
          for (final (label, view) in const [
            ('Songs', LibraryView.songs),
            ('Folders', LibraryView.folders),
            ('Playlists', LibraryView.playlists),
          ])
            _pillBtn(label, lib.view == view, () => lib.setView(view)),
          if (name != null) ...[
            IconButton(
              tooltip: 'Back',
              visualDensity: VisualDensity.compact,
              onPressed: lib.goBack,
              icon: const Icon(Icons.arrow_back, size: 20),
            ),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
            if (lib.view != LibraryView.playlists || !lib.openPlaylist!.isFolder)
              Text(
                _countText(songCount),
                style: const TextStyle(color: SideDeckTheme.muted, fontSize: 12),
              ),
          ],
        ],
      ),
    );
  }

  String _countText(int n) => n == 1 ? '1 track' : '$n tracks';

  Widget _localRow(IconData icon, String name, String? count, VoidCallback onTap) {
    return ListTile(
      dense: true,
      leading: Icon(icon, size: 22),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: count == null
          ? null
          : Text(count, style: const TextStyle(color: SideDeckTheme.muted, fontSize: 12)),
      trailing: const Icon(Icons.chevron_right, size: 20, color: SideDeckTheme.muted),
      onTap: onTap,
    );
  }

  String _emptyText(LibraryController lib) {
    if (lib.query.trim().isNotEmpty) return 'No matches.';
    if (lib.folderMissing) {
      return 'Your music folder is not available. If it is on a USB drive, plug it in,\n'
          'wait a moment and open the library again.'
          '${Platform.isAndroid ? '\n\nUSB drives need to be prepared with rekordbox.' : ''}';
    }
    if (lib.view == LibraryView.playlists) {
      if (lib.openPlaylist?.isFolder ?? false) return 'No playlists in this folder.';
      if (lib.openPlaylist != null) {
        return 'None of the songs in this playlist are in your music folder.';
      }
      if (lib.folderPath != null) return 'No playlists (.m3u) in your music folder.';
    }
    if (lib.folderPath != null) return 'No songs in this folder.';
    return 'Tap the folder icon, choose the main folder of your music.\n'
        'Then Analyze (waveform icon) for BPM/key, or tap A / B to load.';
  }

  Widget _localList(List<LibraryTrack> tracks) {
    final lib = widget.library;
    if (lib.loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final rows = <Widget>[
      if (lib.view == LibraryView.folders)
        for (final folder in lib.filteredFolders)
          _localRow(Icons.folder, lib.folderName(folder), null, () => lib.openFolder(folder)),
      if (lib.view == LibraryView.playlists)
        for (final pl in lib.filteredPlaylists)
          _localRow(
            pl.isFolder ? Icons.folder : Icons.queue_music,
            pl.name,
            pl.isFolder ? null : _countText(pl.songs.length),
            () => lib.showPlaylist(pl),
          ),
    ];
    if (rows.isEmpty && tracks.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _emptyText(lib),
            textAlign: TextAlign.center,
            style: const TextStyle(color: SideDeckTheme.muted),
          ),
        ),
      );
    }
    return ListView.builder(
      // A new list for each folder or playlist, so it starts at the top.
      key: ValueKey((lib.view, lib.currentFolder, lib.openPlaylist)),
      itemCount: rows.length + tracks.length,
      itemBuilder: (context, i) {
        if (i < rows.length) return rows[i];
        final t = tracks[i - rows.length];
        final analyzingThis = lib.analyzingPath == t.path;
        final fromRekordbox = t.rekordbox != null;
        final busy = lib.analyzing || widget.dj.loadingDeck != null || _copying != null;
        bool loadingOn(int deck) =>
            _copying == (t.path, deck) ||
            widget.dj.loadingPath == t.path && widget.dj.loadingDeck == deck;
        return _songRow(
          id: t.path,
          busyThis: analyzingThis,
          analyzeTooltip: fromRekordbox
              ? null
              : t.hasAnalysis
              ? 'Re-analyze BPM / grid'
              : 'Analyze BPM / key',
          onAnalyze: busy ? null : () => _analyzeLocal(t),
          title: t.title,
          artist: t.artist,
          bpm: t.bpm,
          key: t.key,
          durationSec: t.durationMs / 1000.0,
          actions: [
            _deckBtn(0, t.path, t.isLoadedFrom, busy ? null : () => _loadLocal(t, 0), loadingOn(0)),
            const SizedBox(width: 8),
            _deckBtn(1, t.path, t.isLoadedFrom, busy ? null : () => _loadLocal(t, 1), loadingOn(1)),
          ],
        );
      },
    );
  }

  /// Shows in the deck's color while the row's song is loaded on it.
  Widget _deckBtn(
    int deck,
    String id,
    bool Function(String path) isSong,
    VoidCallback? onPressed, [
    bool loading = false,
  ]) {
    final d = widget.dj.deck(deck);
    final loaded = d.loaded && isSong(d.path ?? '');
    final color = !loaded
        ? SideDeckTheme.panelAlt
        : deck == 0
            ? SideDeckTheme.accentA
            : SideDeckTheme.accentB;
    return FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: color,
        foregroundColor: loaded ? SideDeckTheme.bg : SideDeckTheme.text,
        disabledBackgroundColor: loaded ? color.withValues(alpha: 0.5) : null,
        minimumSize: const Size(36, 32),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.compact,
      ),
      onPressed: onPressed,
      child: loading
          ? const SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text('${_tappedSong == id ? 'Load ' : ''}${deck == 0 ? 'A' : 'B'}'),
    );
  }

  Widget _playlistHeader() {
    final pl = _openPlaylist!;
    final count = pl.songCount > 0 ? '${pl.songCount}' : '${_remote.length}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 12, 4),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Playlists',
            visualDensity: VisualDensity.compact,
            onPressed: _loadPlaylists,
            icon: const Icon(Icons.arrow_back, size: 20),
          ),
          Expanded(
            child: Text(
              pl.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
          Text(
            '$count tracks',
            style: const TextStyle(color: SideDeckTheme.muted, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _playlistList() {
    if (_playlists.isEmpty) {
      return const Center(
        child: Text(
          'No playlists on this server yet.\n'
          'Search and press enter to find tracks.',
          textAlign: TextAlign.center,
          style: TextStyle(color: SideDeckTheme.muted),
        ),
      );
    }
    return ListView.builder(
      itemCount: _playlists.length,
      itemBuilder: (context, i) {
        final pl = _playlists[i];
        final subtitle = [
          if (pl.owner.isNotEmpty) pl.owner,
          if (pl.songCount > 0) '${pl.songCount} tracks',
          if (pl.duration > 0) formatDuration(pl.duration.toDouble()),
        ].join(' · ');
        return ListTile(
          dense: true,
          leading: const Icon(Icons.queue_music, size: 22),
          title: Text(pl.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: subtitle.isEmpty
              ? null
              : Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: SideDeckTheme.muted, fontSize: 12),
                ),
          trailing: const Icon(Icons.chevron_right, size: 20, color: SideDeckTheme.muted),
          onTap: () => _openRemotePlaylist(pl),
        );
      },
    );
  }

  Widget _remoteList() {
    if (_client == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Set up a Subsonic server in Settings first.',
              style: TextStyle(color: SideDeckTheme.muted),
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: widget.onOpenSettings,
              child: const Text('Open settings'),
            ),
          ],
        ),
      );
    }
    if (_remoteLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_remoteError != null) {
      return Center(
        child: Text(_remoteError!, style: const TextStyle(color: Colors.redAccent)),
      );
    }
    if (!_searching && _openPlaylist == null) {
      return _playlistList();
    }
    if (_remote.isEmpty) {
      return Center(
        child: Text(
          _searching
              ? 'No matching tracks.\nClear the box to go back to playlists.'
              : 'This playlist is empty.',
          textAlign: TextAlign.center,
          style: const TextStyle(color: SideDeckTheme.muted),
        ),
      );
    }
    final remote = _sorted(
      _remote,
      (t) {
        final m = _remoteMeta[t.id];
        return (title: t.title, artist: t.artist, bpm: m?.bpm, key: m?.key);
      },
    );
    return ListView.builder(
      itemCount: remote.length,
      itemBuilder: (context, i) {
        final t = remote[i];
        final meta = _remoteMeta[t.id];
        final busyThis = _remoteBusyId == t.id;
        final busy = _remoteBusyId != null || widget.dj.loadingDeck != null;
        bool isSong(String path) =>
            p.basename(p.dirname(path)) == 'sidedeck_cache' &&
            p.basename(path) == SubsonicClient.cacheFileName(t);
        return _songRow(
          id: t.id,
          busyThis: busyThis,
          analyzeTooltip: meta == null
              ? 'Download & analyze'
              : 'Re-analyze BPM / grid',
          onAnalyze: busy ? null : () => _analyzeRemote(t),
          title: t.title,
          artist: t.artist,
          status: busyThis ? _remoteBusyLabel : null,
          bpm: meta?.bpm,
          key: meta?.key,
          durationSec: t.duration.toDouble(),
          actions: [
            _deckBtn(0, t.id, isSong, busy ? null : () => _loadRemote(t, 0)),
            const SizedBox(width: 8),
            _deckBtn(1, t.id, isSong, busy ? null : () => _loadRemote(t, 1)),
          ],
        );
      },
    );
  }
}
