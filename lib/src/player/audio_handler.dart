import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:tomato_player/tomato_player.dart';

import '../state/settings_store.dart';
import 'sponsorblock.dart';
import 'stream_resolver.dart';

/// Native playback handler.
///
/// Audio is decoded by [TomatoPlayer] (libmpv on Linux, Media3/ExoPlayer on
/// Android). [audio_service] adds the OS integration on top: foreground
/// service + media session notification on Android, and MPRIS on Linux, which
/// is what makes the hardware media keys (Play/Pause, Next, Previous) work
/// while the app is in background.
class MusicAudioHandler extends BaseAudioHandler with QueueHandler, SeekHandler {
  MusicAudioHandler({
    StreamResolver? resolver,
    SponsorBlockClient? sponsorBlock,
    String? cookies,
    TomatoPlayer? player,
  })  : _resolver = resolver ?? StreamResolver(cookies: cookies),
        _sponsorBlock = sponsorBlock ?? SponsorBlockClient(),
        _player = player ?? TomatoPlayer();

  StreamResolver _resolver;
  final SponsorBlockClient _sponsorBlock;
  final TomatoPlayer _player;

  /// Called when the queue is exhausted, to append more tracks (YouTube Music
  /// radio). Returning with a longer queue makes playback continue.
  Future<void> Function()? requestMoreItems;

  List<MediaItem> _items = [];
  int _index = -1;
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  Duration _buffered = Duration.zero;
  bool _playing = false;
  // Whether the user (or OS, via pause/stop) explicitly asked to pause. A
  // `paused` snapshot we did NOT request must never surface as a paused
  // player: we re-assert playback. Core guarantee: no self-pausing.
  bool _pauseRequested = false;
  bool _ended = false;
  bool _ready = false;
  bool _advancing = false;
  bool _loading = false;
  String? _error;

  AudioQuality _quality = AudioQuality.high;
  bool _skipIntros = true;
  bool _skipSponsor = true;
  int _fixedIntroSeconds = 0;
  Set<String> _sponsorCategories = {'intro', 'sponsor', 'selfpromo'};

  List<SkipSegment> _segments = [];
  final Set<String> _appliedSegments = {};
  bool _introApplied = false;

  bool _repeatAll = false;
  bool _repeatOne = false;

  // Recover from transient playback errors (network hiccup, expired stream
  // URL, flaky segment) instead of silently pausing. See [_recoverPlayback].
  bool _recovering = false;
  int _playbackRetries = 0;
  static const int _maxPlaybackRetries = 2;

  /// Replaces the underlying stream resolver (tests / session changes).
  set resolver(StreamResolver value) => _resolver = value;

  /// Applies (or clears) the signed-in session cookies used to fetch streams.
  ///
  /// Age-restricted / login-required tracks need an authenticated session;
  /// without this the resolver always ran anonymously. Re-applying also drops
  /// cached stream URLs issued for the previous session.
  void setCookies(String? cookies) => _resolver.setCookies(cookies);

  /// Applies the full signed-in session for stream resolution (cookies,
  /// `visitorData`, brand account, multi-login index).
  void setSession({
    String? cookies,
    String? visitorData,
    String? brandAccountId,
    int? authUser,
  }) =>
      _resolver.setSession(
        cookies: cookies,
        visitorData: visitorData,
        brandAccountId: brandAccountId,
        authUser: authUser,
      );

  int get currentIndex => _index;
  Stream<dynamic> get events => customEvent.stream;

  Future<void> initialize() async {
    _player.addListener(_onPlayerState);
    try {
      await _player.create();
      _ready = true;
    } catch (error) {
      _error = 'Falha ao iniciar o motor de áudio: $error';
      _broadcastState();
    }
  }

  void updateSkipSettings({
    required bool skipAds,
    required bool skipIntros,
    required bool skipSponsor,
    required Set<String> categories,
    required int fixedIntroSeconds,
    required AudioQuality quality,
  }) {
    _skipIntros = skipIntros;
    _skipSponsor = skipSponsor;
    _fixedIntroSeconds = fixedIntroSeconds;
    _quality = quality;
    _sponsorCategories = categories;
    final item = _currentItem;
    if (item != null) _loadSkipSegments(item.id);
    if (_fixedIntroSeconds > 0 && !_introApplied && _position.inSeconds > 0) {
      _introApplied = true;
      if (_position.inSeconds < _fixedIntroSeconds) {
        unawaited(seek(Duration(seconds: _fixedIntroSeconds)));
      }
    }
  }

  MediaItem? get _currentItem {
    if (_index < 0 || _index >= _items.length) return null;
    return _items[_index];
  }

  Future<void> setQueue(
    List<MediaItem> items, {
    int initialIndex = 0,
    String? queueTitle,
  }) async {
    _items = List.of(items);
    queue.add(_items);
    if (queueTitle != null) this.queueTitle.add(queueTitle);
    if (_items.isEmpty) {
      _index = -1;
      mediaItem.add(null);
      return;
    }
    final index = initialIndex.clamp(0, _items.length - 1);
    await _loadIndex(index, autoPlay: false);
  }

  @override
  Future<void> addQueueItems(List<MediaItem> mediaItems) async {
    if (mediaItems.isEmpty) return;
    final known = _items.map((item) => item.id).toSet();
    final fresh = mediaItems.where((item) => !known.contains(item.id)).toList();
    if (fresh.isEmpty) return;
    _items = [..._items, ...fresh];
    queue.add(_items);
  }

  Future<void> playIndex(int index, {bool autoPlay = true}) =>
      _loadIndex(index, autoPlay: autoPlay);

  /// Loads track [index]. Returns whether the track could be prepared and
  /// started; on failure an `error` event is emitted and `false` returned so
  /// callers (e.g. queue auto-advance) can skip ahead instead of just pausing.
  Future<bool> _loadIndex(int index, {bool autoPlay = true}) async {
    if (index < 0 || index >= _items.length) return false;
    _index = index;
    _loading = true;
    _error = null;
    _ended = false;
    _advancing = false;
    _recovering = false;
    _playbackRetries = 0;
    _duration = _items[index].duration ?? Duration.zero;
    _position = Duration.zero;
    _buffered = Duration.zero;
    _segments = [];
    _appliedSegments.clear();
    _introApplied = false;
    _pauseRequested = !autoPlay;

    final item = _items[index];
    mediaItem.add(item);
    _broadcastState();

    try {
      final stream = await _resolver.resolve(item.id, quality: _quality);
      _broadcastState();
      await _player.open(TomatoMedia(stream.url.toString(),
          httpHeaders: stream.headers));
      _loading = false;
      _ended = false;
      _ready = true;
      if (autoPlay) {
        await _player.play();
      }
      _loadSkipSegments(item.id);
      // A native `error` can arrive while `_loading` is still true; the
      // `_onPlayerState` handler skips recovery then, so re-check now.
      if (_player.state.state == TomatoPlaybackState.error && !_recovering) {
        unawaited(_recoverPlayback(_player.state));
      }
      return true;
    } catch (error) {
      _loading = false;
      _error = 'Não foi possível tocar "${item.title}".';
      _broadcastState();
      customEvent.add({
        'type': 'error',
        'message': _error,
        'videoId': item.id,
      });
      return false;
    }
  }

  void _onPlayerState() {
    final state = _player.state;
    _position = state.position;
    if (state.duration > Duration.zero) _duration = state.duration;
    _buffered = state.bufferingPercentage > 0
        ? Duration(
            milliseconds:
                (_duration.inMilliseconds * state.bufferingPercentage / 100)
                    .round(),
          )
        : _buffered;

    // Never surface a self-pause: only an explicit `_pauseRequested` pauses.
    // Native `buffering` still counts as playing; `error` doesn't pause (the
    // recovery re-asserts `_playing`); a `paused` we didn't ask for triggers
    // `_player.play()` again below.
    final native = state.state;
    if (native == TomatoPlaybackState.playing) {
      _playing = true;
    } else if (native == TomatoPlaybackState.buffering) {
      // Buffering counts as playing, but never overrides an explicit pause.
      _playing = !_pauseRequested;
    } else if (native == TomatoPlaybackState.paused && _pauseRequested) {
      _playing = false;
    }

    // mpv reports EOF as `completed` and may immediately publish `paused`
    // instead of `ended`; accept both so the queue advances.
    final reachedEnd = state.state == TomatoPlaybackState.ended ||
        (state.completed &&
            _duration > Duration.zero &&
            state.position >= _duration - const Duration(seconds: 2));

    if (state.state == TomatoPlaybackState.error) {
      _error = state.error == null
          ? 'Erro de reprodução.'
          : 'Erro de reprodução (${state.errorCode ?? state.error}).';
      _advancing = false;
      // A transient network/decoder hiccup shouldn't silently pause the song:
      // re-resolve a fresh URL and resume. Only surface the error after
      // [_maxPlaybackRetries] recoveries have failed. Errors during a load are
      // handled when `_loadIndex` finishes (`_loading` guard below).
      if (!_loading) unawaited(_recoverPlayback(state));
    } else if (reachedEnd) {
      // A stale "ended" snapshot from the previous track can still arrive
      // while the next one is being resolved; ignore it during a load.
      if (!_loading) _ended = true;
    }

    final item = _currentItem;
    if (item != null &&
        _duration > Duration.zero &&
        (item.duration == null || (item.duration! - _duration).abs() > const Duration(seconds: 1))) {
      final updated = item.copyWith(duration: _duration);
      _items[_index] = updated;
      mediaItem.add(updated);
      queue.add(_items);
    }

    // A `paused` we didn't request while we should be playing: re-assert.
    // Never let the engine pause itself.
    if (native == TomatoPlaybackState.paused &&
        !_pauseRequested &&
        !_ended &&
        !_loading &&
        !_recovering &&
        _currentItem != null) {
      _playing = true;
      unawaited(_player.play());
    }

    if (_ended && !_advancing && !_loading) {
      _advancing = true;
      unawaited(_onCompleted());
    }

    _broadcastState();
    _maybeSkip();
  }

  /// Recover from a native playback error without leaving the song paused.
  ///
  /// YouTube stream URLs expire and occasionally hiccup; a single 403 or
  /// network stall shouldn't end playback. We drop any cached URL for the
  /// current track, ask the resolver for a *fresh* one, reopen the engine and
  /// resume from the current position, up to [_maxPlaybackRetries] times per
  /// track. While [_recovering] is set, further `error` snapshots are ignored;
  /// when retries are exhausted the error stays surfaced and an `error` event
  /// is emitted for the UI.
  Future<void> _recoverPlayback(TomatoPlayerState state) async {
    if (_recovering || _loading || _ended) return;
    final item = _currentItem;
    if (item == null) return;
    if (_playbackRetries >= _maxPlaybackRetries) {
      _emitError(_error ?? 'Erro de reprodução.', item.id);
      return;
    }

    _recovering = true;
    _pauseRequested = false;
    _playbackRetries++;
    try {
      // Capture where we were; a 403 mid-stream shouldn't restart the song.
      var resumeAt = _position;
      if (_duration > Duration.zero && resumeAt >= _duration - const Duration(seconds: 1)) {
        resumeAt = Duration.zero;
      }

      // The cached URL is exactly what just failed; force a fresh resolution.
      _resolver.invalidate(item.id);
      final stream = await _resolver.resolve(
        item.id,
        quality: _quality,
        forceRefresh: true,
      );
      // The user may have switched tracks while we were re-resolving.
      if (_currentItem?.id != item.id) return;

      await _player.open(
        TomatoMedia(stream.url.toString(), httpHeaders: stream.headers),
      );
      _error = null;
      _ended = false;
      _advancing = false;
      _loading = false;
      if (resumeAt > Duration.zero) {
        await _player.seek(resumeAt);
      }
      await _player.play();
      _playing = true;
      _pauseRequested = false;
      _position = resumeAt;
      _broadcastState();
      _loadSkipSegments(item.id);
    } catch (_) {
      // Keep the error surfaced; a following `error` snapshot or another
      // `_recoverPlayback` call can retry while retries remain.
      if (_currentItem?.id == item.id && _playbackRetries >= _maxPlaybackRetries) {
        _emitError(_error ?? 'Erro de reprodução.', item.id);
      }
    } finally {
      _recovering = false;
    }
  }

  void _emitError(String message, String? videoId) {
    _broadcastState();
    customEvent.add({'type': 'error', 'message': message, 'videoId': videoId});
  }

  void _maybeSkip() {
    if (_segments.isEmpty || _ended) return;
    for (final segment in _segments) {
      if (_position < segment.start || _position >= segment.end) continue;
      final key = segment.uuid.isNotEmpty
          ? segment.uuid
          : '${segment.category}:${segment.start.inMilliseconds}';
      if (!_appliedSegments.add(key)) continue;
      if (_duration > Duration.zero &&
          segment.end >= _duration - const Duration(seconds: 1)) {
        customEvent.add({
          'type': 'skip',
          'label': segment.label,
          'next': true,
        });
        unawaited(skipToNext());
      } else {
        customEvent.add({
          'type': 'skip',
          'label': segment.label,
          'next': false,
        });
        unawaited(seek(segment.end));
      }
      break;
    }
    if (_fixedIntroSeconds > 0 && !_introApplied && _position.inSeconds > 0) {
      _introApplied = true;
      if (_position.inSeconds < _fixedIntroSeconds) {
        unawaited(seek(Duration(seconds: _fixedIntroSeconds)));
      }
    }
  }

  Future<void> _loadSkipSegments(String videoId) async {
    if (!_skipIntros && !_skipSponsor) return;
    final categories = _sponsorCategories.where((category) {
      if (category == 'intro') return _skipIntros;
      if (category == 'sponsor' || category == 'selfpromo') {
        return _skipSponsor;
      }
      return true;
    }).toSet();
    if (categories.isEmpty) return;
    final segments = await _sponsorBlock.segmentsFor(videoId, categories);
    if (_currentItem?.id != videoId) return;
    _segments = segments;
  }

  /// Auto-advance past tracks that can't be prepared (e.g. age-restricted /
  /// unavailable songs) so one bad song doesn't leave the queue paused.
  Future<void> _advancePastUnplayable(int start) async {
    for (var i = start; i < _items.length; i++) {
      if (await _loadIndex(i)) return;
    }
    // Nothing playable left; report a normal end-of-queue.
    _advancing = false;
    _playing = false;
    _pauseRequested = true;
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.completed,
      playing: false,
      updatePosition: _duration,
    ));
    customEvent.add({'type': 'queueEnded'});
  }

  Future<void> _onCompleted() async {
    if (_repeatOne) {
      _ended = false;
      unawaited(_player.seek(Duration.zero));
      unawaited(_player.play());
      _advancing = false;
      return;
    }
    if (_index + 1 < _items.length) {
      await _advancePastUnplayable(_index + 1);
      return;
    }
    if (_repeatAll && _items.isNotEmpty) {
      await _loadIndex(0);
      return;
    }

    // Queue exhausted: ask for more (radio) and keep playing if it grew.
    // Without this the player stopped at the end of an album/playlist.
    final before = _items.length;
    final request = requestMoreItems;
    if (request != null) {
      try {
        await request();
      } catch (_) {
        // Autoplay is best effort.
      }
    }
    if (_items.length > before) {
      await _advancePastUnplayable(_index + 1);
      return;
    }

    _playing = false;
    _pauseRequested = true;
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.completed,
      playing: false,
      updatePosition: _duration,
    ));
    customEvent.add({'type': 'queueEnded'});
  }

  void _broadcastState() {
    final processing = switch (_player.state.state) {
      TomatoPlaybackState.idle => AudioProcessingState.idle,
      TomatoPlaybackState.loading => AudioProcessingState.loading,
      TomatoPlaybackState.buffering => AudioProcessingState.buffering,
      TomatoPlaybackState.playing => AudioProcessingState.ready,
      TomatoPlaybackState.paused => AudioProcessingState.ready,
      TomatoPlaybackState.ended => AudioProcessingState.completed,
      TomatoPlaybackState.error => AudioProcessingState.error,
    };
    playbackState.add(PlaybackState(
      controls: [
        MediaControl.skipToPrevious,
        if (_playing) MediaControl.pause else MediaControl.play,
        MediaControl.skipToNext,
      ],
      systemActions: const {
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
      },
      androidCompactActionIndices: const [0, 1, 2],
      processingState: processing,
      playing: _playing,
      updatePosition: _position,
      bufferedPosition: _buffered,
      speed: 1.0,
      queueIndex: _index < 0 ? null : _index,
      errorMessage: _error,
    ));
  }

  @override
  Future<void> play() async {
    if (_items.isEmpty) return;
    _pauseRequested = false;
    if (_index < 0) {
      await _loadIndex(0);
      return;
    }
    if (!_ready) await initialize();
    if (_ended) {
      _ended = false;
      _advancing = false;
      await _player.seek(Duration.zero);
    }
    await _player.play();
    _playing = true;
    _broadcastState();
  }

  @override
  Future<void> pause() async {
    // Only a user/OS-requested pause pauses. Set before awaiting so an
    // unrequested `paused` snapshot can't sneak in.
    _pauseRequested = true;
    await _player.pause();
    _playing = false;
    _broadcastState();
  }

  @override
  Future<void> stop() async {
    _pauseRequested = true;
    await _player.pause();
    await _player.seek(Duration.zero);
    _playing = false;
    await super.stop();
  }

  @override
  Future<void> seek(Duration position) async {
    await _player.seek(position);
    _position = position;
    _ended = false;
    _advancing = false;
    _broadcastState();
  }

  @override
  Future<void> skipToNext() async {
    if (_items.isEmpty) return;
    _advancing = false;
    if (_index + 1 >= _items.length) {
      if (_repeatAll) {
        await _loadIndex(0);
        return;
      }
      // Pressing "next" on the last track also tops up the radio.
      final before = _items.length;
      final request = requestMoreItems;
      if (request != null) {
        try {
          await request();
        } catch (_) {}
      }
      if (_items.length > before) {
        await _loadIndex(_index + 1);
      }
      return;
    }
    await _loadIndex(_index + 1);
  }

  @override
  Future<void> skipToPrevious() async {
    if (_items.isEmpty) return;
    if (_position > const Duration(seconds: 4)) {
      await seek(Duration.zero);
      return;
    }
    if (_index > 0) {
      await _loadIndex(_index - 1);
    } else {
      await seek(Duration.zero);
    }
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    await _loadIndex(index);
  }

  @override
  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    _repeatAll = repeatMode == AudioServiceRepeatMode.all;
    _repeatOne = repeatMode == AudioServiceRepeatMode.one;
  }

  Future<void> setVolume(double value) => _player.setVolume(value);

  Future<void> setMuted(bool muted) => _player.setMuted(muted);

  Future<List<AudioDevice>> audioDevices() => _player.listAudioDevices();

  Future<void> setAudioDevice(String name) => _player.setAudioDevice(name);

  double get volume => _player.state.volume;

  bool get muted => _player.state.muted;

  String get currentAudioOutput => _player.state.currentAo;

  @override
  Future<void> onTaskRemoved() async {
    _pauseRequested = true;
    _playing = false;
    await _player.pause();
    _resolver.dispose();
  }
}

/// Boots audio_service and returns the initialized handler.
///
/// [handler] can be supplied when it was created early (before the first
/// Flutter frame) so the UI does not have to wait for the audio service.
Future<MusicAudioHandler> initAudioService({
  String? cookies,
  String? visitorData,
  String? brandAccountId,
  int? authUser,
  MusicAudioHandler? handler,
}) async {
  final audioHandler = handler ?? MusicAudioHandler(cookies: cookies);
  // Apply session even when an existing handler is passed: it was typically
  // constructed before the saved session was loaded from disk.
  audioHandler.setSession(
    cookies: cookies,
    visitorData: visitorData,
    brandAccountId: brandAccountId,
    authUser: authUser,
  );
  final initialized = await AudioService.init(
    builder: () => audioHandler,
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'app.ytmusic.player.audio',
      androidNotificationChannelName: 'Reprodução',
      androidNotificationChannelDescription:
          'Controles de reprodução do YouTube Music',
      androidNotificationOngoing: true,
      androidStopForegroundOnPause: true,
      androidResumeOnClick: true,
      preloadArtwork: true,
    ),
  );
  await initialized.initialize();
  return initialized;
}
