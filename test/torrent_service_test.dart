// Regression tests for the magnet-metadata fix (2026-12-23):
// magnets sat on "Fetching metadata…" forever because WebTorrent
// ws/wss trackers were announced to from a native client, only the
// first tracker survived metadata fetch, and the engine task was
// resume()d instead of start()ed.
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha1;
import 'package:flutter_test/flutter_test.dart';
import 'package:nettorrent/services/torrent_service.dart';

void main() {
  group('TorrentService.usableTrackers', () {
    test('keeps udp/http/https trackers, drops ws/wss', () {
      final result = TorrentService.usableTrackers([
        Uri.parse('udp://tracker.opentrackr.org:1337/announce'),
        Uri.parse('wss://tracker.openwebtorrent.com'),
        Uri.parse('ws://tracker.btorrent.xyz'),
        Uri.parse('https://tracker.example.com/announce'),
      ]);
      expect(result.map((u) => u.scheme), ['udp', 'https']);
    });

    test('de-duplicates trackers', () {
      final tracker = Uri.parse('udp://tracker.opentrackr.org:1337/announce');
      expect(TorrentService.usableTrackers([tracker, tracker]), [tracker]);
    });
  });

  group('TorrentService.mergeTrackers', () {
    test('own trackers first, fallbacks appended without duplicates', () {
      final own = Uri.parse('udp://tracker.opentrackr.org:1337/announce');
      final merged = TorrentService.mergeTrackers(
        [own],
        TorrentService.fallbackTrackers.map(Uri.parse),
      );
      expect(merged.first, own);
      expect(merged.toSet().length, merged.length);
      expect(merged.length, TorrentService.fallbackTrackers.length);
    });
  });

  group('TorrentService.infoDictBytes', () {
    test('extracts exact info span despite d/e bytes inside strings', () {
      final info = <int>[
        ...utf8.encode('d6:lengthi129e4:name6:deedee12:piece lengthi16384e'
            '6:pieces20:'),
        ...List<int>.filled(20, 0x65),
        ...utf8.encode('e'),
      ];
      final torrent = Uint8List.fromList([
        ...utf8.encode('d8:announce13:http://x.test4:info'),
        ...info,
        ...utf8.encode('e'),
      ]);
      final extracted = TorrentService.infoDictBytes(torrent);
      expect(extracted, info);
      expect(
        sha1.convert(extracted!).toString(),
        sha1.convert(info).toString(),
      );
    });
  });
}
