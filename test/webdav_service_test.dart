import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/modules/collect/collect_change_module.dart';
import 'package:kazumi/modules/collect/collect_module.dart';
import 'package:kazumi/modules/collect/collect_type.dart';
import 'package:kazumi/modules/tracking/tracking_sync_file.dart';
import 'package:kazumi/modules/danmaku/danmaku_shield_sync.dart';
import 'package:kazumi/repositories/danmaku_shield_repository.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/tracking/models.dart';
import 'package:kazumi/services/tracking/stores.dart';
import 'package:kazumi/services/tracking/tracker.dart';
import 'package:kazumi/services/tracking/tracking_sync.dart';
import 'package:kazumi/services/sync/danmaku_shield_sync_service.dart';
import 'package:kazumi/services/sync/webdav.dart';
import 'package:logger/logger.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:webdav_client/webdav_client.dart' as webdav;

import 'tracking/tracking_sync_test.dart' show FakeTracker;

void main() {
  final webDav = WebDav();
  late Directory directory;
  late PathProviderPlatform originalPaths;

  setUpAll(() async {
    Logger.level = Level.off;
    directory = await Directory.systemTemp.createTemp('kazumi_webdav_test_');
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(directory.path);
    Hive.init(directory.path);
    await GStorage.init();
  });

  setUp(() async {
    await GStorage.resetSettings(SettingsKeys.byGroup(SettingGroup.webdav));
    await GStorage.resetSettings([
      SettingsKeys.danmakuShieldSyncDeviceId,
      SettingsKeys.danmakuShieldSyncState,
      SettingsKeys.danmakuShieldSyncCorruptState,
    ]);
    await GStorage.shieldList.clear();
    webDav.initialized = false;
  });

  tearDownAll(() async {
    await Hive.close();
    PathProviderPlatform.instance = originalPaths;
    expect(
        directory.absolute.path.startsWith(Directory.systemTemp.absolute.path),
        isTrue);
    expect(directory.uri.pathSegments.where((part) => part.isNotEmpty).last,
        startsWith('kazumi_webdav_test_'));
    await directory.delete(recursive: true);
  });

  test('disabling WebDAV clears all dependent flags', () async {
    await GStorage.putSetting(SettingsKeys.webDavEnable, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableHistory, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableCollect, true);
    await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, true);

    await webDav.setEnabled(false);

    expect(GStorage.getSetting(SettingsKeys.webDavEnable), isFalse);
    expect(GStorage.getSetting(SettingsKeys.webDavEnableHistory), isFalse);
    expect(GStorage.getSetting(SettingsKeys.webDavEnableCollect), isFalse);
    expect(
        GStorage.getSetting(SettingsKeys.webDavEnableDanmakuShield), isFalse);
  });

  test('failed WebDAV initialization clears the previous connection', () async {
    webDav.initialized = true;

    await expectLater(webDav.init(), throwsException);

    expect(webDav.initialized, isFalse);
    await expectLater(webDav.setEnabled(true), throwsException);
    expect(GStorage.getSetting(SettingsKeys.webDavEnable), isFalse);
  });

  test(
      'collect sync backfills Bangumi bindings idempotently without outbox writes',
      () async {
    final client = _MemoryWebDavClient();
    webDav.client = client;
    webDav.initialized = true;
    webDav.webDavLocalTempDirectory = Directory('${directory.path}/webdavTemp');
    await webDav.webDavLocalTempDirectory.create(recursive: true);
    final hiveDirectory = Directory('${directory.path}/hive');
    await hiveDirectory.create(recursive: true);
    await GStorage.bangumiAccount.settings.put(
        SettingsKeys.bangumiAccountToken.name, 'fake-token');
    await GStorage.bangumiAccount.settings.put(
        SettingsKeys.bangumiAccountKind.name, 'pasted');
    await GStorage.trackingBindings.clear();
    await GStorage.trackingOutbox.clear();
    await GStorage.collectibles.clear();
    await GStorage.collectibles.putAll({
      for (final id in [41, 42])
        id: CollectedBangumi(
          BangumiItem.fromJson({
            'id': id,
            'name': 'show $id',
            'images': <String, String>{},
            'rating': {'rank': 0, 'score': 0, 'total': 0, 'count': <int>[]},
          }),
          DateTime.utc(2026),
          1,
        ),
    });
    await GStorage.bangumiAccount.settings.put(
        SettingsKeys.bangumiExcludedSubjectIds.name, ['42']);
    await GStorage.collectibles.flush();
    await File('${directory.path}/collectibles.hive')
        .copy('${hiveDirectory.path}/collectibles.hive');

    await webDav.syncCollectibles();
    await webDav.syncCollectibles();

    expect(GStorage.trackingBindings.keys, ['41:bangumi']);
    expect(GStorage.trackingOutbox, isEmpty);
  });

  test('tracking sync transfers AniList bindings without tokens or stale writes', () async {
    final client = _MemoryWebDavClient();
    webDav.client = client;
    webDav.initialized = true;
    webDav.webDavLocalTempDirectory = Directory('${directory.path}/webdavTemp');
    await webDav.webDavLocalTempDirectory.create(recursive: true);
    final hiveDirectory = Directory('${directory.path}/hive');
    await hiveDirectory.create(recursive: true);
    await GStorage.collectibles.clear();
    await GStorage.collectibles.put(42, CollectedBangumi(
      BangumiItem.fromJson({
        'id': 42, 'name': 'Collected', 'images': <String, String>{},
        'rating': {'rank': 0, 'score': 0, 'total': 0, 'count': <int>[]},
      }), DateTime.utc(2026), 1,
    ));
    await GStorage.collectibles.flush();
    await File('${directory.path}/collectibles.hive').copy(
        '${hiveDirectory.path}/collectibles.hive');
    await GStorage.bangumiAccount.settings.put(
        SettingsKeys.bangumiAccountToken.name, 'fake-bangumi-token');
    await GStorage.bangumiAccount.settings.put(
        SettingsKeys.bangumiAccountKind.name, 'pasted');
    await GStorage.anilistAccount.settings.put(
        SettingsKeys.anilistAccountToken.name, 'fake-anilist-token');
    await GStorage.trackingBindings.clear();
    await GStorage.trackingTombstones.clear();
    await GStorage.trackingOutbox.clear();
    final bindingA = TrackingBinding(
      subjectId: 41,
      trackerId: TrackerId.anilist,
      remoteId: '700',
      title: 'Matched show',
      total: 12,
      generation: 'device-a-generation',
      updatedAt: DateTime.utc(2026, 11, 11, 12),
    );
    await GStorage.trackingBindings.put(bindingA.key, bindingA);
    await GStorage.trackingBindings.put('99:bangumi', TrackingBinding(
      subjectId: 99,
      trackerId: TrackerId.bangumi,
      remoteId: 'bgm-only-row',
      title: 'Bangumi only',
    ));
    await GStorage.putSetting(SettingsKeys.bangumiExcludedSubjectIds, ['42']);

    await webDav.syncCollectibles();

    const trackingPath = '/kazumiSync/tracking.json';
    final uploaded = client.files[trackingPath]!;
    expect(uploaded, contains('Matched show'));
    expect(uploaded, isNot(contains('fake-bangumi-token')));
    expect(uploaded, isNot(contains('fake-anilist-token')));
    expect(uploaded, isNot(contains('generation')));
    expect(uploaded, isNot(contains('lastRemoteProgress')));
    expect(uploaded, isNot(contains('bgm-only-row')));
    final generationA = bindingA.generation;

    await GStorage.trackingBindings.clear();
    await GStorage.putSetting(SettingsKeys.bangumiExcludedSubjectIds, <String>[]);
    await GStorage.trackingOutbox.put('41:anilist', const OutboxEntry(
      subjectId: 41,
      trackerId: TrackerId.anilist,
      remoteId: 'stale',
      bindingGeneration: 'pending-old-generation',
      progress: 3,
      revision: 9,
    ));
    await GStorage.anilistAccount.signOut();
    await webDav.syncCollectibles();

    final bindingB = GStorage.trackingBindings.get('41:anilist')!;
    expect(bindingB.remoteId, '700');
    expect(bindingB.generation, isNot(generationA));
    expect(GStorage.anilistAccount.isSignedIn, isFalse);
    expect(GStorage.trackingBindings.get('42:bangumi'), isNull);
    expect(
      GStorage.getStringListSettingByName(
          SettingsKeys.bangumiExcludedSubjectIds.name),
      contains('42'),
    );
    final pending = GStorage.trackingOutbox.get('41:anilist')!;
    expect(pending.bindingGeneration, 'pending-old-generation');
    expect(pending.remoteId, 'stale');
    expect(pending.revision, 9);

    await webDav.syncCollectibles();
    expect(GStorage.trackingBindings.get('41:anilist')!.generation,
        bindingB.generation);
    final fakeTracker = FakeTracker(TrackerId.anilist);
    final staleWriteSync = TrackingSync(
      bindings: HiveBindingStore(GStorage.trackingBindings),
      outbox: HiveOutboxStore(GStorage.trackingOutbox),
      trackers: [fakeTracker],
      tokenProvider: (_) async => 'fake-anilist-token',
      schedule: (_, _) => () {},
    );
    await staleWriteSync.drain();
    expect(GStorage.trackingOutbox.get('41:anilist'), isNull);
    expect(fakeTracker.reads, 0);
    expect(fakeTracker.calls, isEmpty);
    staleWriteSync.dispose();
  });

  test('tracking tombstones prevent resurrection and newer rebinds converge', () async {
    final client = _MemoryWebDavClient();
    webDav.client = client;
    webDav.initialized = true;
    webDav.webDavLocalTempDirectory = Directory('${directory.path}/webdavTemp');
    await webDav.webDavLocalTempDirectory.create(recursive: true);
    await GStorage.trackingBindings.clear();
    await GStorage.trackingTombstones.clear();
    const key = '51:anilist';
    final firstTime = DateTime.utc(2026, 1, 1);
    final deletedAt = DateTime.utc(2026, 2, 1).millisecondsSinceEpoch;
    final reboundAt = DateTime.utc(2026, 3, 1);
    final first = TrackingBinding(
      subjectId: 51,
      trackerId: TrackerId.anilist,
      remoteId: 'first',
      updatedAt: firstTime,
      generation: 'device-a-first',
    );
    await GStorage.trackingBindings.put(key, first);
    await webDav.syncTracking();

    await GStorage.trackingBindings.clear();
    await webDav.syncTracking();
    final bindingB = GStorage.trackingBindings.get(key)!;
    expect(bindingB.generation, isNot(first.generation));

    await GStorage.trackingBindings.delete(key);
    await GStorage.trackingTombstones.put(key, deletedAt);
    await webDav.syncTracking();
    await GStorage.trackingBindings.put(key, bindingB);
    await GStorage.trackingTombstones.clear();
    await webDav.syncTracking();
    expect(GStorage.trackingBindings.get(key), isNull);
    expect(GStorage.trackingTombstones.get(key), deletedAt);

    final rebound = TrackingBinding(
      subjectId: 51,
      trackerId: TrackerId.anilist,
      remoteId: 'rebound',
      updatedAt: reboundAt,
      generation: 'device-b-rebound',
    );
    await GStorage.trackingTombstones.delete(key);
    await GStorage.trackingBindings.put(key, rebound);
    await webDav.syncTracking();
    await GStorage.trackingBindings.delete(key);
    await GStorage.trackingTombstones.put(key, deletedAt);
    await webDav.syncTracking();

    final converged = GStorage.trackingBindings.get(key)!;
    expect(converged.remoteId, 'rebound');
    expect(converged.generation, isNot(first.generation));
    expect(GStorage.trackingTombstones.containsKey(key), isFalse);
  });

  test('tracking sync recovers a local binding and tombstone crash window', () async {
    final client = _MemoryWebDavClient();
    webDav.client = client;
    webDav.initialized = true;
    webDav.webDavLocalTempDirectory = Directory('${directory.path}/webdavTemp');
    await webDav.webDavLocalTempDirectory.create(recursive: true);
    await GStorage.trackingBindings.clear();
    await GStorage.trackingTombstones.clear();
    await GStorage.putSetting(SettingsKeys.bangumiExcludedSubjectIds, <String>[]);
    const key = '61:anilist';
    final bindingTime = DateTime.utc(2026, 4, 2);
    final binding = TrackingBinding(
      subjectId: 61,
      trackerId: TrackerId.anilist,
      remoteId: 'live-match',
      updatedAt: bindingTime,
    );
    await GStorage.trackingBindings.put(key, binding);
    await GStorage.trackingTombstones.put(
      key,
      DateTime.utc(2026, 4, 1).millisecondsSinceEpoch,
    );

    await webDav.syncTracking();

    const path = '/kazumiSync/tracking.json';
    final firstUpload = client.files[path]!;
    final normalized = TrackingSyncFile.decode(firstUpload);
    expect(normalized.bindings.single.remoteId, 'live-match');
    expect(normalized.tombstones, isEmpty);
    expect(GStorage.trackingBindings.get(key)?.remoteId, 'live-match');
    expect(GStorage.trackingTombstones.containsKey(key), isFalse);

    await webDav.syncTracking();

    expect(client.files[path], firstUpload);
    final secondUpload = TrackingSyncFile.decode(client.files[path]!);
    expect(secondUpload.bindings.length, 1);
    expect(secondUpload.tombstones, isEmpty);
  });

  test('malformed and failed tracking downloads are never uploaded', () async {
    final client = _MemoryWebDavClient();
    webDav.client = client;
    webDav.initialized = true;
    webDav.webDavLocalTempDirectory = Directory('${directory.path}/webdavTemp');
    await webDav.webDavLocalTempDirectory.create(recursive: true);
    await GStorage.trackingBindings.clear();
    final local = TrackingBinding(
      subjectId: 8,
      trackerId: TrackerId.anilist,
      remoteId: 'local',
      updatedAt: DateTime.utc(2026),
    );
    await GStorage.trackingBindings.put(local.key, local);
    const path = '/kazumiSync/tracking.json';
    client.files[path] = '{malformed';
    final before = Map<String, String>.of(client.files);

    await expectLater(webDav.syncTracking(), throwsFormatException);
    expect(client.files, before);
    expect(GStorage.trackingBindings.get(local.key)?.remoteId, 'local');

    client.failRead = true;
    await expectLater(webDav.syncTracking(), throwsStateError);
    expect(client.files, before);
    expect(GStorage.trackingBindings.get(local.key)?.remoteId, 'local');
  });

  group('received watch status', () {
    late _MemoryWebDavClient client;
    late FakeTracker tracker;
    late TrackingSync sync;
    late TrackingSync originalSync;

    setUp(() async {
      client = _MemoryWebDavClient();
      webDav.client = client;
      webDav.initialized = true;
      webDav.webDavLocalTempDirectory =
          Directory('${directory.path}/webdavTemp');
      await webDav.webDavLocalTempDirectory.create(recursive: true);
      await GStorage.bangumiAccount.settings.put(
          SettingsKeys.bangumiAccountToken.name, 'fake-bangumi-token');
      await GStorage.bangumiAccount.settings.put(
          SettingsKeys.bangumiAccountKind.name, 'pasted');
      await GStorage.collectibles.clear();
      await GStorage.collectChanges.clear();
      await GStorage.trackingBindings.clear();
      await GStorage.trackingTombstones.clear();
      await GStorage.trackingOutbox.clear();
      await GStorage.putSetting(
          SettingsKeys.bangumiExcludedSubjectIds, <String>[]);
      tracker = FakeTracker(TrackerId.bangumi)
        ..remote = RemoteEntry(
          progress: 1,
          status: TrackStatus.current,
          total: 12,
        );
      originalSync = GStorage.trackingSync;
      sync = TrackingSync(
        bindings: HiveBindingStore(GStorage.trackingBindings),
        outbox: HiveOutboxStore(GStorage.trackingOutbox),
        trackers: [tracker],
        tokenProvider: (_) async => 'fake-bangumi-token',
        cache: GStorage.trackingEntryCache,
        schedule: (_, _) => () {},
      );
      GStorage.trackingSync = sync;
    });

    tearDown(() {
      sync.dispose();
      GStorage.trackingSync = originalSync;
    });

    /// The app keeps its Hive files under `hive/`; this test opens Hive in the
    /// support directory, so publish the boxes where WebDAV uploads from.
    Future<void> publishBoxes() async {
      final hiveDirectory = Directory('${directory.path}/hive');
      await hiveDirectory.create(recursive: true);
      await GStorage.collectibles.flush();
      await GStorage.collectChanges.flush();
      for (final name in ['collectibles', 'collectchanges']) {
        final source = File('${directory.path}/$name.hive');
        if (await source.exists()) {
          await source.copy('${hiveDirectory.path}/$name.hive');
        }
      }
    }

    /// Device A: the owner sets [type] and syncs, so WebDAV holds the category
    /// and a user-origin change for subject 42.
    Future<void> ownerSetsOnOtherDevice(
      CollectType type, {
      int origin = CollectChangeOrigin.user,
    }) async {
      await GStorage.collectibles.put(42, _collected(42, type));
      await GStorage.appendCollectChange(
        bangumiId: 42,
        action: 1,
        type: type.value,
        origin: origin,
      );
      await publishBoxes();
      await webDav.syncCollectibles();
    }

    /// Device B: nothing collected yet, its own Bangumi binding, and the
    /// tracker status this device last recorded.
    Future<void> thisDevice(
      TrackStatus recorded, {
      DateTime? than,
      TrackerId bindingTracker = TrackerId.bangumi,
    }) async {
      await GStorage.collectibles.clear();
      await GStorage.collectChanges.clear();
      await GStorage.trackingOutbox.clear();
      await GStorage.trackingBindings.clear();
      final binding = TrackingBinding(
        subjectId: 42,
        trackerId: bindingTracker,
        remoteId: '42',
        total: 12,
        generation: 'device-b',
      );
      await GStorage.trackingBindings.put(binding.key, binding);
      await GStorage.trackingEntryCache.put(
        binding,
        RemoteEntry(
          progress: 1,
          status: recorded,
          total: 12,
          updatedAt: than ?? DateTime.utc(2020),
        ),
        DateTime.utc(2026),
      );
    }

    test('a newer category received over WebDAV reaches Bangumi once',
        () async {
      await ownerSetsOnOtherDevice(CollectType.watched);
      await thisDevice(TrackStatus.current);

      await webDav.syncCollectibles();
      await GStorage.trackingSync.drain();

      expect(GStorage.collectibles.get(42)!.type, CollectType.watched.value);
      expect(tracker.calls, hasLength(1));
      expect(tracker.calls.single.$1, isNull);
      expect(tracker.calls.single.$2, TrackStatus.completed);
      expect(GStorage.trackingOutbox, isEmpty);

      await webDav.syncCollectibles();
      await GStorage.trackingSync.drain();

      expect(tracker.calls, hasLength(1));
      expect(GStorage.trackingOutbox, isEmpty);
    });

    test('a category older than a newer tracker edit enqueues nothing',
        () async {
      await ownerSetsOnOtherDevice(CollectType.watched);
      await thisDevice(
        TrackStatus.current,
        than: DateTime.utc(2030),
      );

      await webDav.syncCollectibles();
      await GStorage.trackingSync.drain();

      expect(GStorage.collectibles.get(42)!.type, CollectType.watched.value);
      expect(tracker.calls, isEmpty);
      expect(GStorage.trackingOutbox, isEmpty);
    });

    test('a tracker-origin winner enqueues nothing', () async {
      await ownerSetsOnOtherDevice(
        CollectType.watched,
        origin: CollectChangeOrigin.tracker,
      );
      await thisDevice(TrackStatus.current);

      await webDav.syncCollectibles();
      await GStorage.trackingSync.drain();

      expect(tracker.calls, isEmpty);
      expect(GStorage.trackingOutbox, isEmpty);
    });

    test('an AniList binding is never the target', () async {
      await ownerSetsOnOtherDevice(CollectType.watched);
      await thisDevice(
        TrackStatus.current,
        bindingTracker: TrackerId.anilist,
      );

      await webDav.syncCollectibles();
      await GStorage.trackingSync.drain();

      expect(GStorage.trackingOutbox, isEmpty);
      expect(tracker.calls, isEmpty);
    });
  });

  test('normalizes multiple WWW-Authenticate headers to a supported challenge',
      () {
    final bearerAndBasic = Headers.fromMap({
      Headers.wwwAuthenticateHeader: [
        'Bearer realm="cloud"',
        'Basic realm="webdav"',
      ],
    });
    normalizeWebDavAuthenticateHeaders(bearerAndBasic);
    expect(
      bearerAndBasic.value(Headers.wwwAuthenticateHeader),
      'Basic realm="webdav"',
    );

    final digestAndBasic = Headers.fromMap({
      Headers.wwwAuthenticateHeader: [
        'Basic realm="basic-realm"',
        'Digest realm="digest-realm", nonce="123", qop="auth"',
      ],
    });
    normalizeWebDavAuthenticateHeaders(digestAndBasic);
    expect(
      digestAndBasic.value(Headers.wwwAuthenticateHeader),
      'Digest realm="digest-realm", nonce="123", qop="auth"',
    );

    final sha256AndMd5Digest = Headers.fromMap({
      Headers.wwwAuthenticateHeader: [
        'Digest realm="dav", nonce="1", algorithm=SHA-256, qop="auth"',
        'Digest realm="dav", nonce="1", algorithm=MD5, qop="auth"',
      ],
    });
    normalizeWebDavAuthenticateHeaders(sha256AndMd5Digest);
    expect(
      sha256AndMd5Digest.value(Headers.wwwAuthenticateHeader),
      'Digest realm="dav", nonce="1", algorithm=MD5, qop="auth"',
    );

    final singleBasic = Headers.fromMap({
      Headers.wwwAuthenticateHeader: ['Basic realm="webdav"'],
    });
    normalizeWebDavAuthenticateHeaders(singleBasic);
    expect(
      singleBasic.value(Headers.wwwAuthenticateHeader),
      'Basic realm="webdav"',
    );

    final unsupportedOnly = Headers.fromMap({
      Headers.wwwAuthenticateHeader: ['Negotiate', 'NTLM'],
    });
    normalizeWebDavAuthenticateHeaders(unsupportedOnly);
    expect(
      unsupportedOnly.value(Headers.wwwAuthenticateHeader),
      'Negotiate',
    );
  });

  group('danmaku shield sync', () {
    late DanmakuShieldRepository repository;
    late DanmakuShieldSyncService service;
    const deviceA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const deviceB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    const root = '/kazumiSync/danmakuShield';
    late _MemoryWebDavClient client;

    Future<void> switchDevice(String id, {String state = ''}) async {
      await GStorage.shieldList.clear();
      await GStorage.putSetting(SettingsKeys.danmakuShieldSyncDeviceId, id);
      await GStorage.putSetting(SettingsKeys.danmakuShieldSyncState, state);
      await repository.initialize();
    }

    DanmakuShieldSyncState uploaded(String id) =>
        DanmakuShieldSyncState.decode(client.files['$root/$id.json']!);

    setUp(() async {
      repository = DanmakuShieldRepository();
      service = DanmakuShieldSyncService(repository, webDav);
      client = _MemoryWebDavClient();
      webDav.client = client;
      webDav.initialized = true;
      webDav.webDavLocalTempDirectory =
          Directory('${directory.path}/webdavTemp');
      await GStorage.putSetting(SettingsKeys.webDavEnable, true);
      await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, true);
      await GStorage.putSetting(
          SettingsKeys.danmakuShieldSyncDeviceId, deviceA);
    });

    tearDown(() async {
      await service.dispose();
      await repository.dispose();
    });

    test(
        'uploads existing rules on first sync and imports them on a new device',
        () async {
      await GStorage.shieldList.putAll({'剧透': '剧透', '/广告+/': '/广告+/'});

      await service.sync();

      expect(uploaded(deviceA).rules, unorderedEquals(['剧透', '/广告+/']));
      expect(client.files.keys, ['$root/$deviceA.json']);
      await switchDevice(deviceB);
      await repository.setRule('引战', deleted: false);
      await service.sync();

      expect(
          GStorage.shieldList.values, unorderedEquals(['剧透', '/广告+/', '引战']));
      expect(uploaded(deviceB).rules, unorderedEquals(['剧透', '/广告+/', '引战']));
      expect(client.files.keys,
          unorderedEquals(['$root/$deviceA.json', '$root/$deviceB.json']));
      expect(await webDav.webDavLocalTempDirectory.list().toList(), isEmpty);
    });

    test('offline deletions propagate to stale devices and allow re-adding',
        () async {
      await repository.setRule('剧透', deleted: false);
      await service.sync();
      final stateA = GStorage.getSetting(SettingsKeys.danmakuShieldSyncState);
      await switchDevice(deviceB);
      await service.sync();

      await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, false);
      await repository.setRule('剧透', deleted: true);
      await service.syncIfEnabled();
      expect(uploaded(deviceB).rules, ['剧透']);
      await GStorage.putSetting(SettingsKeys.webDavEnableDanmakuShield, true);
      await service.sync();
      final stateB = GStorage.getSetting(SettingsKeys.danmakuShieldSyncState);

      await switchDevice(deviceA, state: stateA);
      await service.sync();
      expect(GStorage.shieldList.values, isEmpty);
      expect(uploaded(deviceA).entries['剧透']!.deleted, isTrue);

      await repository.setRule('剧透', deleted: false);
      await service.sync();
      await switchDevice(deviceB, state: stateB);
      await service.sync();
      expect(GStorage.shieldList.values, ['剧透']);
    });

    test('failed upload preserves local changes for retry', () async {
      await repository.setRule('广告', deleted: false);
      await service.sync();
      await repository.setRule('广告', deleted: true);
      client.failUpload = true;

      await expectLater(service.sync(), throwsStateError);

      expect(GStorage.shieldList.values, isEmpty);
      expect(uploaded(deviceA).rules, ['广告']);
      client.failUpload = false;
      await service.sync();
      expect(uploaded(deviceA).rules, isEmpty);
      expect(uploaded(deviceA).entries['广告']!.deleted, isTrue);
      expect(await webDav.webDavLocalTempDirectory.list().toList(), isEmpty);
    });

    test('invalid remote files never partially apply or overwrite data',
        () async {
      await repository.setRule('本地', deleted: false);
      final before = GStorage.getSetting(SettingsKeys.danmakuShieldSyncState);
      client.files['$root/$deviceA.json'] = DanmakuShieldSyncState([
        const DanmakuShieldSyncEntry(
            rule: '远端', updatedAt: 1, deviceId: deviceA, deleted: false),
      ]).encode();
      client.files['$root/$deviceB.json'] = '{invalid';
      final remoteBefore = Map.of(client.files);

      await expectLater(service.sync(), throwsFormatException);

      expect(GStorage.shieldList.values, ['本地']);
      expect(GStorage.getSetting(SettingsKeys.danmakuShieldSyncState), before);
      expect(client.files, remoteBefore);
      expect(await webDav.webDavLocalTempDirectory.list().toList(), isEmpty);
    });

    test('an edit during upload is included in the queued sync', () async {
      await repository.setRule('原有', deleted: false);
      final uploading = Completer<void>();
      final resume = Completer<void>();
      client.beforeUpload = () async {
        client.beforeUpload = null;
        uploading.complete();
        await resume.future;
      };
      final first = service.sync();
      await uploading.future;
      await repository.setRule('新增', deleted: false);
      await repository.setRule('原有', deleted: true);
      final second = service.sync();
      resume.complete();
      await Future.wait([first, second]);

      expect(uploaded(deviceA).rules, ['新增']);
      expect(uploaded(deviceA).entries['原有']!.deleted, isTrue);
      expect(GStorage.shieldList.values, ['新增']);
    });

    test('corrupt sync metadata does not prevent offline edits or restart',
        () async {
      const corrupt = '{"version":1,"entries":[';
      await GStorage.putSetting(SettingsKeys.webDavEnable, false);
      await GStorage.shieldList.put('旧规则', '旧规则');
      await GStorage.putSetting(SettingsKeys.danmakuShieldSyncState, corrupt);

      await repository.setRule('/广告+/', deleted: false);
      await repository.setRule('旧规则', deleted: true);
      expect(repository.getRules(), ['/广告+/']);
      expect(GStorage.getSetting(SettingsKeys.danmakuShieldSyncCorruptState),
          corrupt);

      final restarted = DanmakuShieldRepository();
      addTearDown(restarted.dispose);
      await restarted.initialize();
      expect(restarted.getRules(), ['/广告+/']);
      final saved = DanmakuShieldSyncState.decode(
          GStorage.getSetting(SettingsKeys.danmakuShieldSyncState));
      expect(saved.entries['旧规则']!.deleted, isTrue);
    });
  });
}

CollectedBangumi _collected(int id, CollectType type) {
  return CollectedBangumi(
    BangumiItem.fromJson({
      'id': id,
      'name': 'show $id',
      'images': <String, String>{},
      'rating': {'rank': 0, 'score': 0, 'total': 0, 'count': <int>[]},
    }),
    DateTime.utc(2026),
    type.value,
  );
}

class _MemoryWebDavClient implements webdav.Client {
  final files = <String, String>{};
  final binaryFiles = <String, List<int>>{};
  bool failUpload = false;
  bool failRead = false;
  Future<void> Function()? beforeUpload;

  @override
  Future<void> mkdir(String path, [CancelToken? cancelToken]) async {}

  @override
  Future<List<webdav.File>> readDir(String path,
      [CancelToken? cancelToken]) async {
    return [
      for (final entry in files.entries)
        if (entry.key.startsWith('$path/'))
          webdav.File(
              name: entry.key.substring(path.length + 1),
              isDir: false,
              size: entry.value.length),
      for (final entry in binaryFiles.entries)
        if (entry.key.startsWith('$path/'))
          webdav.File(
              name: entry.key.substring(path.length + 1),
              isDir: false,
              size: entry.value.length),
    ];
  }

  @override
  Future<void> read2File(String path, String savePath,
      {void Function(int, int)? onProgress, CancelToken? cancelToken}) async {
    if (failRead && path.endsWith('/tracking.json')) {
      throw StateError('Download failed');
    }
    final binary = binaryFiles[path];
    if (binary != null) {
      await File(savePath).writeAsBytes(binary);
      return;
    }
    final contents = files[path];
    if (contents == null) throw StateError('File missing: $path');
    await File(savePath).writeAsString(contents);
  }

  @override
  Future<void> writeFromFile(String localFilePath, String path,
      {void Function(int, int)? onProgress, CancelToken? cancelToken}) async {
    await beforeUpload?.call();
    if (failUpload) throw StateError('Upload failed');
    if (path.endsWith('.tmp') || path.endsWith('.tmp.cache')) {
      binaryFiles[path] = await File(localFilePath).readAsBytes();
    } else {
      files[path] = await File(localFilePath).readAsString();
    }
  }

  @override
  Future<void> remove(String path, [CancelToken? cancelToken]) async {
    files.remove(path);
    binaryFiles.remove(path);
  }

  @override
  Future<void> rename(String oldPath, String newPath, bool overwrite,
      [CancelToken? cancelToken]) async {
    final contents = files.remove(oldPath);
    if (contents != null) {
      files[newPath] = contents;
    } else {
      binaryFiles[newPath] = binaryFiles.remove(oldPath)!;
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;
}
