import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:b_encode_decode/b_encode_decode.dart';
import 'package:crypto/crypto.dart' show sha1;
import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';

/// Why a torrent task failed.
enum TorrentFailure {
  invalidMetadata,
  metadataTimeout,
  engineError,
}

/// Typed failure for torrent operations.
class TorrentException implements Exception {
  final TorrentFailure kind;
  final String message;

  const TorrentException(this.kind, this.message);

  @override
  String toString() => 'TorrentException($kind): $message';
}

/// Live snapshot polled from the engine.
class TorrentSnapshot {
  /// 0.0 – 1.0
  final double progress;
  final int connectedPeers;
  final int totalPeersSeen;
  final double uploadSpeedBps;
  final double avgDownloadSpeedBps;
  final String name;

  const TorrentSnapshot({
    required this.progress,
    required this.connectedPeers,
    required this.totalPeersSeen,
    required this.uploadSpeedBps,
    required this.avgDownloadSpeedBps,
    required this.name,
  });
}

/// A single torrent managed by NetTorrent, wrapping a `TorrentTask` from
/// `dtorrent_task_v2` (pure-Dart engine: tracker + DHT + uTP/TCP).
class ManagedTorrent {
  final String id;
  final String? infoHash;
  final TorrentTask _task;
  final void Function()? onCompleted;
  final void Function(String message)? onError;

  Timer? _sampler;
  final _snapshotController = StreamController<TorrentSnapshot>.broadcast();
  DateTime _lastSampleAt = DateTime.now();
  int _lastDownloadedBytes = 0;
  double _currentDownSpeed = 0;

  /// True once the engine task has actually been started.
  ///
  /// This matters: `TorrentTask.resume()` is a no-op unless the task is
  /// paused, so calling resume() on a freshly created (stopped) task left
  /// the torrent sitting at 0 peers / 0 speed forever. [resume] therefore
  /// falls through to [start] when the task was never started.
  bool _started = false;
  bool _listenerAttached = false;

  ManagedTorrent({
    required this.id,
    required TorrentTask task,
    this.infoHash,
    this.onCompleted,
    this.onError,
  }) : _task = task;

  Stream<TorrentSnapshot> get snapshots => _snapshotController.stream;
  bool get isStarted => _started;

  String get name {
    try {
      return _task.metaInfo.name;
    } catch (_) {
      return infoHash ?? id;
    }
  }

  /// Total size in bytes (all files), -1 when unknown.
  int get totalBytes {
    try {
      final total = _task.metaInfo.totalSize;
      if (total > 0) return total;
    } catch (_) {}
    return -1;
  }

  double get currentDownloadSpeed => _currentDownSpeed;

  Future<void> start() async {
    if (!_listenerAttached) {
      _attachListener();
      _listenerAttached = true;
    }
    if (_started) {
      // Already running (or paused): resume() is the correct call here.
      _task.resume();
    } else {
      _started = true;
      // Do not await the engine start: it bootstraps DHT and UPnP, which
      // can hang for a long time on networks that block UDP. The sampler
      // below must run regardless so the UI shows peers/speed as soon as
      // they appear. The zone guard also keeps UPnP socket errors (the
      // engine fire-and-forgets port forwarding) from surfacing as
      // unhandled async errors — downloading works without forwarding.
      unawaited(
        runZonedGuarded<Future<void>>(
          () async {
            try {
              await _task.start();
            } catch (e) {
              onError?.call(e.toString());
            }
          },
          (error, stack) {},
        ),
      );
    }
    _startSampler();
  }

  void pause() {
    if (_started) _task.pause();
    _sampler?.cancel();
  }

  Future<void> resume() => start();

  Future<void> stop() async {
    _sampler?.cancel();
    if (_started) await _task.stop();
    _started = false;
    if (!_snapshotController.isClosed) await _snapshotController.close();
  }

  void _attachListener() {
    final listener = _task.createListener();
    listener
      ..on<TaskCompleted>((_) => onCompleted?.call())
      ..on<AllComplete>((_) => onCompleted?.call())
      ..on<TaskStopped>((_) {});
  }

  void _startSampler() {
    _sampler?.cancel();
    _lastSampleAt = DateTime.now();
    _sampler = Timer.periodic(const Duration(seconds: 1), (_) {
      try {
        final progress = _task.progress.clamp(0.0, 1.0);
        final total = totalBytes;
        final downloaded =
            total > 0 ? (progress * total).round() : _lastDownloadedBytes;
        final now = DateTime.now();
        final dt = now.difference(_lastSampleAt).inMilliseconds / 1000.0;
        if (dt > 0 && total > 0) {
          _currentDownSpeed = (downloaded - _lastDownloadedBytes) / dt;
          if (_currentDownSpeed < 0) _currentDownSpeed = 0;
        }
        _lastDownloadedBytes = downloaded;
        _lastSampleAt = now;
        if (!_snapshotController.isClosed) {
          _snapshotController.add(
            TorrentSnapshot(
              progress: progress,
              connectedPeers: _task.connectedPeersNumber,
              totalPeersSeen: _task.allPeersNumber,
              uploadSpeedBps: _task.uploadSpeed,
              avgDownloadSpeedBps: _task.averageDownloadSpeed,
              name: name,
            ),
          );
        }
      } catch (_) {
        // Engine shutting down; sampler stops with the task.
      }
    });
  }
}

/// Creates and validates torrent tasks.
class TorrentService {
  /// Well-known public trackers used only as a *second* metadata attempt,
  /// when the trackers inside the magnet link itself found no peers
  /// (dead trackers are the usual reason a magnet sits on
  /// "Fetching metadata…" forever).
  static const List<String> fallbackTrackers = [
    'udp://tracker.opentrackr.org:1337/announce',
    'udp://open.demonii.com:1337/announce',
    'udp://tracker.openbittorrent.com:6969/announce',
    'udp://tracker.torrent.eu.org:451/announce',
    'udp://tracker.leechers-paradise.org:6969/announce',
    'udp://coppersurfer.tk:6969/announce',
    'udp://tracker.zer0day.to:1337/announce',
    'udp://tracker.internetwarriors.net:1337/announce',
  ];

  /// Trackers a native (non-browser) client can actually announce to.
  /// WebTorrent `ws://` / `wss://` trackers only speak WebRTC signalling;
  /// announcing to them from here just burns retry time.
  static List<Uri> usableTrackers(Iterable<Uri> trackers) {
    final seen = <String>{};
    final result = <Uri>[];
    for (final tracker in trackers) {
      final scheme = tracker.scheme.toLowerCase();
      if (scheme != 'udp' && scheme != 'http' && scheme != 'https') continue;
      if (seen.add(tracker.toString())) result.add(tracker);
    }
    return result;
  }

  /// [primary] trackers first, then any [extra] ones not already present.
  static List<Uri> mergeTrackers(Iterable<Uri> primary, Iterable<Uri> extra) {
    return usableTrackers([...primary, ...extra]);
  }

  /// Adds a torrent from a `.torrent` file. The task is created paused —
  /// call [ManagedTorrent.start] to begin.
  Future<ManagedTorrent> addTorrentFile({
    required String id,
    required String torrentFilePath,
    required String saveDir,
    void Function()? onCompleted,
    void Function(String message)? onError,
  }) async {
    late final TorrentModel model;
    try {
      model = await TorrentModel.parse(torrentFilePath);
    } catch (e) {
      throw TorrentException(
        TorrentFailure.invalidMetadata,
        'Could not parse .torrent file: $e',
      );
    }
    final corrected = await _correctFileInfoHash(model, torrentFilePath);
    final task = TorrentTask.newTask(corrected, saveDir);
    return ManagedTorrent(
      id: id,
      task: task,
      infoHash: corrected.infoHash,
      onCompleted: onCompleted,
      onError: onError,
    );
  }

  /// Adds a torrent from a pasted `.torrent` file link
  /// (`https://…/file.torrent`): downloads the small metadata file,
  /// parses it, and queues the torrent — no need to save the file in a
  /// browser first and pick it from disk.
  Future<ManagedTorrent> addTorrentUrl({
    required String id,
    required String torrentUrl,
    required String saveDir,
    void Function()? onCompleted,
    void Function(String message)? onError,
  }) async {
    final uri = Uri.tryParse(torrentUrl.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw const TorrentException(
        TorrentFailure.invalidMetadata,
        'Not a valid .torrent link.',
      );
    }
    final bytes = await _downloadBytes(uri);
    if (bytes == null || bytes.isEmpty) {
      throw const TorrentException(
        TorrentFailure.metadataTimeout,
        'Could not download the .torrent file from that link. '
        'Check the link and your connection, then retry.',
      );
    }
    late final TorrentModel model;
    var webSeeds = const <Uri>[];
    try {
      model = _correctInfoHash(TorrentParser.parseBytes(bytes), bytes);
      // Web seeds (BEP 19 `url-list`) are not surfaced by the parser,
      // so read them from the raw dictionary ourselves.
      final dynamic decoded = decode(bytes);
      if (decoded is Map) {
        webSeeds = _parseUrlList(decoded['url-list']);
      }
    } catch (e) {
      throw TorrentException(
        TorrentFailure.invalidMetadata,
        'That link did not contain a valid .torrent file: $e',
      );
    }
    // A .torrent with no tracker at all can still find peers via DHT,
    // but public trackers make metadata/peers far more reliable —
    // unless it is a private torrent, which must stay on its own tracker.
    final isPrivate = _isPrivateTorrent(bytes);
    final withTrackers = isPrivate
        ? model
        : _withTrackers(
            model,
            fallbackTrackers.map(Uri.parse).toList(),
          );
    final task = TorrentTask.newTask(withTrackers, saveDir, false, webSeeds);
    return ManagedTorrent(
      id: id,
      task: task,
      infoHash: model.infoHash,
      onCompleted: onCompleted,
      onError: onError,
    );
  }

  bool _isPrivateTorrent(Uint8List torrentBytes) {
    try {
      final dynamic decoded = decode(torrentBytes);
      if (decoded is Map && decoded['info'] is Map) {
        return (decoded['info'] as Map)['private'] == 1;
      }
    } catch (_) {}
    return false;
  }

  List<Uri> _parseUrlList(dynamic raw) {
    final urls = <Uri>[];
    void add(dynamic value) {
      final text = switch (value) {
        String s => s,
        Uint8List b => String.fromCharCodes(b),
        List<int> b => String.fromCharCodes(b),
        _ => null,
      };
      if (text == null) return;
      final uri = Uri.tryParse(text);
      if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
        urls.add(uri);
      }
    }

    if (raw is List) {
      for (final entry in raw) {
        add(entry);
      }
    } else {
      add(raw);
    }
    return urls;
  }

  /// Adds a torrent from a magnet link.
  ///
  /// Metadata resolution order:
  /// 1. `xs=` exact-source URL, when the magnet carries one — that is a
  ///    direct .torrent file over HTTP, so it resolves in seconds instead
  ///    of waiting on the swarm.
  /// 2. A public .torrent cache lookup by info hash (verified against
  ///    the magnet before use).
  /// 3. BEP 9 metadata exchange using the magnet's own trackers + DHT.
  /// 4. Same again with well-known public trackers added, in case every
  ///    tracker in the link is dead.
  ///
  /// Throws [TorrentException] when no attempt produces metadata.
  Future<ManagedTorrent> addMagnet({
    required String id,
    required String magnetUri,
    required String saveDir,
    Duration metadataTimeout = const Duration(minutes: 2),
    void Function(double progress)? onMetadataProgress,
    void Function()? onCompleted,
    void Function(String message)? onError,
  }) async {
    final magnet = MagnetParser.parse(magnetUri);
    if (magnet == null) {
      throw const TorrentException(
        TorrentFailure.invalidMetadata,
        'Invalid magnet link: missing or malformed info hash.',
      );
    }

    final ownTrackers = usableTrackers(magnet.trackers);

    // 1) Exact source (.torrent over HTTP) — fastest, most reliable.
    final exactModel = await _modelFromExactSources(magnet);
    if (exactModel != null) {
      final model = _withDownloadTrackers(exactModel, ownTrackers);
      return _managed(id, model, magnet, saveDir, onCompleted, onError);
    }

    // 2) Public metadata cache: for a well-known public torrent this
    //    returns the .torrent file in seconds, instead of waiting on a
    //    possibly-dead swarm. The info hash is verified before use, so
    //    the cache can only ever return the exact torrent requested.
    final cachedModel = await _modelFromCache(magnet);
    if (cachedModel != null) {
      final model = _withDownloadTrackers(cachedModel, ownTrackers);
      return _managed(id, model, magnet, saveDir, onCompleted, onError);
    }

    // 3) + 4) Metadata from peers, own trackers first, public fallback next.
    final firstBudget = metadataTimeout * 0.4;
    Uint8List metadataBytes;
    try {
      metadataBytes = await _fetchMetadata(
        magnet,
        ownTrackers,
        firstBudget,
        onMetadataProgress,
      );
    } on TorrentException {
      final withFallback = mergeTrackers(
        ownTrackers,
        fallbackTrackers.map(Uri.parse),
      );
      metadataBytes = await _fetchMetadata(
        magnet,
        withFallback,
        metadataTimeout - firstBudget,
        onMetadataProgress,
      );
    }

    // The fetched bytes are the bencoded *info* dictionary. Re-wrap them
    // into a torrent map, keeping *all* trackers (the old code kept only
    // the first one, so a single dead tracker killed the download) plus
    // the magnet's web seeds.
    late final TorrentModel model;
    try {
      final dynamic infoDict = decode(metadataBytes);
      // Private torrents (BEP 27) must only ever announce to their own
      // tracker — never to public fallback trackers.
      final isPrivate = infoDict is Map && infoDict['private'] == 1;
      final allTrackers = isPrivate
          ? ownTrackers
          : mergeTrackers(ownTrackers, fallbackTrackers.map(Uri.parse));
      final map = <String, dynamic>{
        'info': infoDict,
        if (allTrackers.isNotEmpty) 'announce': allTrackers.first.toString(),
        if (allTrackers.isNotEmpty)
          'announce-list': [
            for (final tracker in allTrackers) [tracker.toString()],
          ],
        if (magnet.webSeeds.isNotEmpty)
          'url-list': [for (final seed in magnet.webSeeds) seed.toString()],
      };
      model = TorrentParser.parseFromMap(map);
    } catch (e) {
      throw TorrentException(
        TorrentFailure.invalidMetadata,
        'Downloaded metadata was corrupt: $e',
      );
    }

    return _managed(id, model, magnet, saveDir, onCompleted, onError);
  }

  ManagedTorrent _managed(
    String id,
    TorrentModel model,
    MagnetLink magnet,
    String saveDir,
    void Function()? onCompleted,
    void Function(String message)? onError,
  ) {
    // The magnet's info hash is authoritative; the engine's parsed hash
    // is unreliable (see _correctInfoHash).
    final corrected = _copyModel(model, infoHashBuffer: magnet.infoHash);
    final task = TorrentTask.newTask(
      corrected,
      saveDir,
      false,
      magnet.webSeeds,
      magnet.acceptableSources,
    );
    return ManagedTorrent(
      id: id,
      task: task,
      infoHash: magnet.infoHashString,
      onCompleted: onCompleted,
      onError: onError,
    );
  }

  /// Looks the info hash up in a public .torrent cache. Returns null on
  /// a miss; peer metadata fetching then takes over.
  Future<TorrentModel?> _modelFromCache(MagnetLink magnet) async {
    final hash = magnet.infoHashString.toUpperCase();
    try {
      final bytes = await _downloadBytes(
        Uri.parse('https://itorrents.org/torrent/$hash.torrent'),
      );
      if (bytes == null || bytes.isEmpty) return null;
      final model = _correctInfoHash(TorrentParser.parseBytes(bytes), bytes);
      if (model.infoHash.toLowerCase() != magnet.infoHashString.toLowerCase()) {
        return null;
      }
      return model;
    } catch (_) {
      return null;
    }
  }

  /// Downloads a .torrent file from the magnet's `xs=` exact-source URLs.
  /// Returns null when there is no usable exact source; the caller then
  /// falls back to fetching metadata from peers.
  Future<TorrentModel?> _modelFromExactSources(MagnetLink magnet) async {
    for (final source in magnet.exactSources) {
      if (source.scheme != 'http' && source.scheme != 'https') continue;
      try {
        final bytes = await _downloadBytes(source);
        if (bytes == null || bytes.isEmpty) continue;
        final model = _correctInfoHash(TorrentParser.parseBytes(bytes), bytes);
        // Never trust the server: the file must be the torrent the
        // magnet actually asked for.
        if (model.infoHash.toLowerCase() !=
            magnet.infoHashString.toLowerCase()) {
          continue;
        }
        return model;
      } catch (_) {
        // Try the next exact source / peer metadata.
      }
    }
    return null;
  }

  Future<Uint8List?> _downloadBytes(Uri url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15)
      ..userAgent = 'NetTorrent/0.1.1'
      // Respect http_proxy/https_proxy when present (university and
      // office networks often require a proxy for plain HTTP too).
      ..findProxy = HttpClient.findProxyFromEnvironment;
    try {
      final request =
          await client.getUrl(url).timeout(const Duration(seconds: 20));
      final response =
          await request.close().timeout(const Duration(seconds: 20));
      if (response.statusCode != HttpStatus.ok) return null;
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(
        const Duration(seconds: 20),
      )) {
        builder.add(chunk);
        // A .torrent metadata file is small; refuse anything huge.
        if (builder.length > 5 * 1024 * 1024) return null;
      }
      return builder.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  /// One BEP 9 metadata attempt against [trackers] (+ DHT).
  Future<Uint8List> _fetchMetadata(
    MagnetLink magnet,
    List<Uri> trackers,
    Duration timeout,
    void Function(double progress)? onMetadataProgress,
  ) async {
    final downloader = MetadataDownloader(
      magnet.infoHashString,
      trackers: trackers,
    );
    final completer = Completer<Uint8List>();
    final listener = downloader.createListener();
    listener
      ..on<MetaDataDownloadComplete>((event) {
        if (!completer.isCompleted) {
          completer.complete(Uint8List.fromList(event.data));
        }
      })
      ..on<MetaDataDownloadFailed>((event) {
        if (!completer.isCompleted) {
          completer.completeError(
            TorrentException(
              TorrentFailure.metadataTimeout,
              'Failed to fetch torrent metadata: ${event.error}',
            ),
          );
        }
      })
      ..on<MetaDataDownloadProgress>((event) {
        onMetadataProgress?.call((event.progress).toDouble() / 100.0);
      });

    try {
      await downloader.startDownload();
      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          throw const TorrentException(
            TorrentFailure.metadataTimeout,
            'Timed out fetching metadata. No peers responded — the swarm '
            'may be dead, or this network/VPN is blocking tracker and DHT '
            'traffic.',
          );
        },
      );
    } finally {
      try {
        await downloader.stop();
      } catch (_) {}
    }
  }

  /// Fixes the engine's info-hash.
  ///
  /// `dtorrent_task_v2` 0.5.4 extracts the info dictionary by counting
  /// raw 'd'/'e' bytes, which also matches bytes inside strings and
  /// piece hashes — so for most real torrents it computes a *wrong*
  /// info hash. Trackers and peers then never match the swarm, and the
  /// torrent sits at 0 peers forever. We recompute the SHA-1 over the
  /// exact bencoded info-dict span ourselves and patch the model.
  TorrentModel _correctInfoHash(TorrentModel model, Uint8List torrentBytes) {
    final infoBytes = infoDictBytes(torrentBytes);
    if (infoBytes == null) return model;
    final digest = sha1.convert(infoBytes);
    return _copyModel(
      model,
      infoHashBuffer: Uint8List.fromList(digest.bytes),
    );
  }

  Future<TorrentModel> _correctFileInfoHash(
    TorrentModel model,
    String path,
  ) async {
    try {
      final bytes = await File(path).readAsBytes();
      return _correctInfoHash(model, bytes);
    } catch (_) {
      return model;
    }
  }

  /// Exact byte span of the top-level `info` dictionary in a .torrent
  /// file, found with a proper bencode walk (string contents skipped).
  static Uint8List? infoDictBytes(Uint8List bytes) {
    try {
      var i = 0;
      if (bytes.isEmpty || bytes[i] != 0x64) return null; // 'd'
      i++;
      while (i < bytes.length && bytes[i] != 0x65) {
        // key: <len>:<bytes>
        final colon = bytes.indexOf(0x3a, i); // ':'
        if (colon == -1) return null;
        final keyLen = int.parse(String.fromCharCodes(bytes.sublist(i, colon)));
        final keyStart = colon + 1;
        final key = String.fromCharCodes(
          bytes.sublist(keyStart, keyStart + keyLen),
        );
        final valueStart = keyStart + keyLen;
        final valueEnd = _bencodeEnd(bytes, valueStart);
        if (valueEnd == -1) return null;
        if (key == 'info') return bytes.sublist(valueStart, valueEnd);
        i = valueEnd;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  /// Offset just past the bencoded value starting at [start], or -1.
  static int _bencodeEnd(Uint8List bytes, int start) {
    if (start >= bytes.length) return -1;
    final marker = bytes[start];
    if (marker == 0x69) {
      // 'i' integer
      final end = bytes.indexOf(0x65, start); // 'e'
      return end == -1 ? -1 : end + 1;
    }
    if (marker == 0x6c || marker == 0x64) {
      // 'l' list / 'd' dict
      var i = start + 1;
      while (i < bytes.length && bytes[i] != 0x65) {
        i = _bencodeEnd(bytes, i);
        if (i == -1) return -1;
      }
      return i < bytes.length ? i + 1 : -1;
    }
    // string: <len>:<bytes>
    final colon = bytes.indexOf(0x3a, start);
    if (colon == -1) return -1;
    final len = int.tryParse(String.fromCharCodes(bytes.sublist(start, colon)));
    if (len == null) return -1;
    final end = colon + 1 + len;
    return end <= bytes.length ? end : -1;
  }

  TorrentModel _copyModel(
    TorrentModel model, {
    List<Uri>? announces,
    Uint8List? infoHashBuffer,
  }) {
    return TorrentModel(
      name: model.name,
      files: model.files,
      infoHashBuffer: infoHashBuffer ?? model.infoHashBuffer,
      pieceLength: model.pieceLength,
      pieces: model.pieces,
      announces: announces ?? model.announces,
      nodes: model.nodes,
      length: model.length,
      version: model.version,
      metaVersion: model.metaVersion,
      fileTree: model.fileTree,
      pieceLayers: model.pieceLayers,
      rootHash: model.rootHash,
      infoDictBytes: model.infoDictBytes,
      rawData: model.rawData,
    );
  }

  /// Merges the magnet's trackers plus public fallbacks into [model],
  /// so the download itself can find peers even when every tracker in
  /// the original link is dead. Private torrents are left untouched.
  TorrentModel _withDownloadTrackers(TorrentModel model, List<Uri> own) {
    if (_modelIsPrivate(model)) return _withTrackers(model, own);
    return _withTrackers(
      model,
      mergeTrackers(own, fallbackTrackers.map(Uri.parse)),
    );
  }

  bool _modelIsPrivate(TorrentModel model) {
    final raw = model.rawData;
    if (raw != null && raw['info'] is Map) {
      return (raw['info'] as Map)['private'] == 1;
    }
    return false;
  }

  /// Returns [model] with [extra] trackers merged into its announce list.
  TorrentModel _withTrackers(TorrentModel model, List<Uri> extra) {
    final merged = mergeTrackers(model.announces, extra);
    if (merged.length == model.announces.length) return model;
    return _copyModel(model, announces: merged);
  }
}
