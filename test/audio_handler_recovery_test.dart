import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tomato_player/tomato_player.dart';
import 'package:youtube_music_player_dart/src/player/audio_handler.dart';
import 'package:youtube_music_player_dart/src/player/sponsorblock.dart';
import 'package:youtube_music_player_dart/src/player/stream_resolver.dart';
import 'package:youtube_music_player_dart/src/state/settings_store.dart';

class FakeResolver extends StreamResolver {
  FakeResolver() : super();

  int resolveCalls = 0;
  bool lastForceRefresh = false;
  int invalidateCalls = 0;
  String? lastInvalidated;
  String? cookiesSet;
  Set<String> unplayable = {};

  @override
  Future<ResolvedStream> resolve(
    String videoId, {
    AudioQuality quality = AudioQuality.high,
    bool forceRefresh = false,
  }) async {
    resolveCalls++;
    lastForceRefresh = forceRefresh;
    if (unplayable.contains(videoId)) {
      throw StateError('unplayable: $videoId');
    }
    return ResolvedStream(
      url: Uri.parse('https://example.com/audio/$videoId.opus'),
      bitrate: 128,
      codec: 'opus',
      headers: const {},
    );
  }

  @override
  void invalidate(String videoId) {
    invalidateCalls++;
    lastInvalidated = videoId;
  }

  @override
  void setCookies(String? value) => cookiesSet = value;
}

class FakeSponsorBlock extends SponsorBlockClient {
  FakeSponsorBlock() : super();

  @override
  Future<List<SkipSegment>> segmentsFor(
    String videoId,
    Set<String> categories,
  ) async =>
      const [];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channelName = 'br.com.tomatos/tomato_player';
  const codec = StandardMethodCodec();

  late TestDefaultBinaryMessenger messenger;
  late List<MethodCall> calls;
  late FakeResolver resolver;
  late MusicAudioHandler handler;
  late TomatoPlayer player;

  setUp(() async {
    messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    calls = [];
    const channel = MethodChannel(channelName);
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'create':
          return {'textureId': 1};
        case 'open':
        case 'play':
        case 'pause':
        case 'seek':
        case 'setProperty':
          return null;
        default:
          return null;
      }
    });

    resolver = FakeResolver();
    player = TomatoPlayer(channel: channel);
    handler = MusicAudioHandler(
      resolver: resolver,
      sponsorBlock: FakeSponsorBlock(),
      player: player,
    );
    await handler.initialize();

    await handler.setQueue(
      const [MediaItem(id: 'vid1', title: 'Song', duration: Duration(minutes: 3))],
      initialIndex: 0,
    );
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(const MethodChannel(channelName), null);
  });

  Future<void> pushNativeState(Map<String, Object?> args) async {
    final completer = Completer<void>();
    await messenger.handlePlatformMessage(
      channelName,
      codec.encodeMethodCall(MethodCall('state', args)),
      (data) {
        if (!completer.isCompleted) completer.complete();
      },
    );
    await completer.future;
  }

  Map<String, Object?> stateMap(String state, {int positionMs = 1000, int durationMs = 180000, String? error, String? errorCode}) {
    return {
      'state': state,
      'positionMs': positionMs,
      'durationMs': durationMs,
      'bufferingPercentage': 100,
      'completed': false,
      'volume': 100,
      'muted': false,
      'hasAudio': true,
      'error': ?error,
      'errorCode': ?errorCode,
    };
  }

  test('native playback error triggers fresh re-resolve + resume, not pause', () async {
    await handler.playIndex(0);
    // Music starts.
    await pushNativeState(stateMap('playing', positionMs: 42000));
    expect(handler.playbackState.value.playing, isTrue);

    final opensBefore = calls.where((c) => c.method == 'open').length;
    final resolveBefore = resolver.resolveCalls;

    // Native engine reports a transient error mid-song.
    await pushNativeState(stateMap('error', positionMs: 42000, error: 'HTTP error 403', errorCode: 'end_file'));
    // Let the async recovery run.
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(resolver.invalidateCalls, greaterThan(0));
    expect(resolver.lastInvalidated, 'vid1');
    expect(resolver.resolveCalls, greaterThan(resolveBefore));
    expect(resolver.lastForceRefresh, isTrue);
    expect(calls.where((c) => c.method == 'open').length, greaterThan(opensBefore));
    expect(calls.where((c) => c.method == 'play').isNotEmpty, isTrue);
    // Recovered: no lingering paused state with an error.
    expect(handler.playbackState.value.playing, isTrue);
    expect(handler.playbackState.value.errorMessage, isNull);
  });

  test('gives up after max retries and surfaces error', () async {
    await handler.playIndex(0);
    await pushNativeState(stateMap('playing', positionMs: 10000));

    // Repeatedly fail; each recovery re-resolves but native keeps erroring.
    for (var i = 0; i < 5; i++) {
      await pushNativeState(stateMap('error', positionMs: 10000, error: 'boom'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // Simulate that the reopened stream immediately errors again.
      await pushNativeState(stateMap('error', positionMs: 10000, error: 'boom'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    expect(handler.playbackState.value.errorMessage, isNotNull);
  });

  test('auto-advance skips tracks that cannot be prepared', () async {
    resolver.unplayable = {'bad'};
    await handler.setQueue(
      const [
        MediaItem(id: 'vid1', title: 'One'),
        MediaItem(id: 'bad', title: 'Bad'),
        MediaItem(id: 'good', title: 'Good'),
      ],
      initialIndex: 0,
    );
    await handler.playIndex(0);

    // Finish the current track -> _onCompleted -> auto-advance.
    await pushNativeState(stateMap('ended', positionMs: 180000, durationMs: 180000)..['completed'] = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // 'bad' cannot be prepared; queue should skip it and land on 'good'.
    expect(handler.currentIndex, 2);
    expect(handler.mediaItem.value?.id, 'good');
    await pushNativeState(stateMap('playing', positionMs: 0, durationMs: 180000));
    expect(handler.playbackState.value.playing, isTrue);
  });

  test('user pause still pauses (explicit), unrequested paused does not', () async {
    await handler.playIndex(0);
    await pushNativeState(stateMap('playing', positionMs: 5000));
    expect(handler.playbackState.value.playing, isTrue);

    // ---- unrequested `paused` from the engine -> NOT paused; re-assert play
    final playsBefore = calls.where((c) => c.method == 'play').length;
    await pushNativeState(stateMap('paused', positionMs: 5000));
    expect(handler.playbackState.value.playing, isTrue);
    expect(calls.where((c) => c.method == 'play').length, greaterThan(playsBefore));

    // ---- user pause -> paused (explicit), no auto-resume
    await handler.pause();
    expect(handler.playbackState.value.playing, isFalse);
    final playsAfterPause = calls.where((c) => c.method == 'play').length;
    await pushNativeState(stateMap('paused', positionMs: 5000));
    expect(handler.playbackState.value.playing, isFalse);
    expect(calls.where((c) => c.method == 'play').length, playsAfterPause);

    // ---- user resumes
    await handler.play();
    expect(handler.playbackState.value.playing, isTrue);
  });

  test('setCookies forwards to resolver', () {
    handler.setCookies('SID=abc; SAPISID=def');
    expect(resolver.cookiesSet, 'SID=abc; SAPISID=def');
    handler.setCookies(null);
    expect(resolver.cookiesSet, isNull);
  });
}
