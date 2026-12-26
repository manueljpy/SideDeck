import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Reads files in a folder rekordbox exported to.
class RekordboxFolder {
  RekordboxFolder(this.root);

  static const _io = MethodChannel('sidedeck/audio');

  /// On Android the address the folder picker returned, because apps can open
  /// only music by path. On iPhone a normal path.
  final String root;

  Future<Uint8List> read(String path) async => Platform.isAndroid
      ? (await _io.invokeMethod<Uint8List>('readFolderFile', {'folder': root, 'path': path}))!
      : await File(p.join(root, path)).readAsBytes();

  Future<void> copy(String path, String to) async {
    if (Platform.isAndroid) {
      await _io.invokeMethod<void>('copyFolderFile', {'folder': root, 'path': path, 'to': to});
    } else {
      await File(p.join(root, path)).copy(to);
    }
  }

  /// The exported library's file, null if there is none here.
  Future<Uint8List?> readLibrary() async {
    // Drives formatted as HFS+ get the second name.
    for (final top in ['PIONEER', '.PIONEER']) {
      try {
        return await read('$top/rekordbox/export.pdb');
      } catch (_) {}
    }
    return null;
  }
}
