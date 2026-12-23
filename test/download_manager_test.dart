// Regression tests for DownloadManager task-list management.
//
// Covers the critical bug where _emit() only replaced existing tasks and
// silently dropped new ones, so nothing the user added ever appeared in
// the download list (HTTP, .torrent and magnet flows all affected).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nettorrent/models/download_task.dart';
import 'package:nettorrent/services/download_manager.dart';
import 'package:nettorrent/services/settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<ProviderContainer> _makeContainer() async {
  SharedPreferences.setMockInitialValues({});
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, (MethodCall call) async {
    switch (call.method) {
      case 'getApplicationSupportDirectory':
      case 'getApplicationDocumentsDirectory':
      case 'getDownloadsDirectory':
      case 'getTemporaryDirectory':
        return '/tmp/nt_test_dirs';
      default:
        return null;
    }
  });

  final settings = await SettingsService.create();
  final container = ProviderContainer(overrides: [
    settingsServiceProvider.overrideWithValue(settings),
  ],);
  addTearDown(container.dispose);
  return container;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    // Isolate persistence between tests.
    final dir = Directory('/tmp/nt_test_dirs');
    if (await dir.exists()) await dir.delete(recursive: true);
    await dir.create(recursive: true);
  });

  test('adding an HTTP download makes it appear in state', () async {
    final container = await _makeContainer();
    final manager = container.read(downloadManagerProvider.notifier);

    expect(container.read(downloadManagerProvider), isEmpty);

    final task = await manager.addHttpDownload(
      'https://example.com/file.zip',
      saveDir: '/tmp/nt_test_dl',
    );

    final state = container.read(downloadManagerProvider);
    expect(state, hasLength(1));
    expect(state.single.id, task.id);
    expect(state.single.name, 'file.zip');
    expect(state.single.type, TaskType.http);
  });

  test('adding a second download appends instead of replacing', () async {
    final container = await _makeContainer();
    final manager = container.read(downloadManagerProvider.notifier);

    final first = await manager.addHttpDownload(
      'https://example.com/first.zip',
      saveDir: '/tmp/nt_test_dl',
    );
    final second = await manager.addHttpDownload(
      'https://example.com/second.zip',
      saveDir: '/tmp/nt_test_dl',
    );

    final state = container.read(downloadManagerProvider);
    expect(state, hasLength(2));
    expect(state.map((t) => t.id), containsAll([first.id, second.id]));
  });

  test('updating an existing task still replaces in place', () async {
    final container = await _makeContainer();
    final manager = container.read(downloadManagerProvider.notifier);

    await manager.addHttpDownload(
      'https://example.com/first.zip',
      saveDir: '/tmp/nt_test_dl',
    );
    await manager.addHttpDownload(
      'https://example.com/second.zip',
      saveDir: '/tmp/nt_test_dl',
    );

    // Pausing the first task must not drop the second one.
    final firstId = container.read(downloadManagerProvider).first.id;
    manager.pauseTask(firstId);

    final state = container.read(downloadManagerProvider);
    expect(state, hasLength(2));
    expect(
      state.firstWhere((t) => t.id == firstId).status,
      TaskStatus.paused,
    );
  });

  test('tasks survive a persist/restore round-trip', () async {
    final container = await _makeContainer();
    final manager = container.read(downloadManagerProvider.notifier);

    await manager.addHttpDownload(
      'https://example.com/file.zip',
      saveDir: '/tmp/nt_test_dl',
    );
    expect(container.read(downloadManagerProvider), hasLength(1));

    // Simulate an app restart: a fresh manager restores persisted tasks.
    final container2 = await _makeContainer();
    final manager2 = container2.read(downloadManagerProvider.notifier);
    await manager2.init();
    expect(container2.read(downloadManagerProvider), hasLength(1));
  });
}
