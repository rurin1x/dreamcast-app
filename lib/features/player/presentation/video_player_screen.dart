import 'dart:async';
import 'dart:io';
import 'dart:ui' show FontFeature, ImageFilter;

import 'package:dio/dio.dart';
import 'package:dream_cast/core/database/database_providers.dart';
import 'package:dream_cast/core/errors/app_exception.dart';
import 'package:dream_cast/core/ui/choice_sheet.dart';
import 'package:dream_cast/core/ui/tv_focus_ring.dart';
import 'package:dream_cast/core/ui/tv_focus_scroll.dart';
import 'package:dream_cast/core/ui/tv_support.dart';
import 'package:dream_cast/features/cast/application/cast_session_controller.dart';
import 'package:dream_cast/features/cast/presentation/cast_sheet.dart';
import 'package:dream_cast/features/player/data/hls_bundle_service.dart';
import 'package:dream_cast/features/player/data/player_providers.dart';
import 'package:dream_cast/features/player/data/player_pip_service.dart';
import 'package:dream_cast/features/player/data/stream_preference_providers.dart';
import 'package:dream_cast/features/player/domain/playback_request.dart';
import 'package:dream_cast/features/releases/data/release_providers.dart';
import 'package:dream_cast/features/releases/domain/release.dart';
import 'package:dream_cast/features/releases/presentation/release_title_formatter.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

class VideoPlayerScreen extends ConsumerStatefulWidget {
  const VideoPlayerScreen({required this.request, super.key});

  final PlaybackRequest request;

  @override
  ConsumerState<VideoPlayerScreen> createState() => _VideoPlayerScreenState();
}

class _VideoPlayerScreenState extends ConsumerState<VideoPlayerScreen> {
  VideoPlayerController? _controller;
  DreamStream? _currentStream;
  late PlaybackRequest _request;
  Timer? _progressTimer;
  Timer? _uiTimer;
  Timer? _controlsHideTimer;
  Timer? _seekFeedbackTimer;
  bool _showControls = true;
  bool _isInitializing = true;
  bool _completionHandled = false;
  bool _isClosing = false;
  bool _playerModeExited = false;
  bool _isInPip = false;
  String? _seekFeedbackText;
  int _seekFeedbackSeconds = 0;
  bool? _seekFeedbackBackward;
  Alignment _seekFeedbackAlignment = Alignment.centerRight;
  Object? _error;

  /// Focus anchor used while the controls are hidden: arrow keys are handled
  /// here. When the controls open, focus moves to the pause button so the
  /// remote can walk through the on-screen buttons.
  final _rootFocusNode = FocusNode(debugLabel: 'player-root');
  final _playFocusNode = FocusNode(debugLabel: 'player-play');

  /// The seek slider is focusable so the remote can scrub with left/right, but
  /// the Slider itself would eat `Up`/`Down` (they change the value in the
  /// traditional navigation mode Chromecast reports), leaving the remote stuck
  /// on the progress bar. Intercepting the vertical keys here sends the focus
  /// back to the transport row instead.
  late final FocusNode _seekFocusNode = FocusNode(
    debugLabel: 'player-seek',
    onKeyEvent: _handleSeekSliderKey,
  );

  final _castController = CastSessionController();
  bool _castWasActive = false;

  late final HlsBundleService _bundleService;

  /// The download of a single-file bundle currently running, if any.
  CancelToken? _bundleCancelToken;

  /// How many player screens exist right now. The bundle cache is wiped only
  /// when the last one goes away, so a screen that is being disposed can never
  /// delete the file the next player is already playing.
  static int _livePlayers = 0;

  @override
  void initState() {
    super.initState();
    _livePlayers++;
    _bundleService = ref.read(hlsBundleServiceProvider);
    _request = widget.request;
    _currentStream = _request.initialStream;
    _castController.addListener(_onCastChanged);
    PlayerPipService.setModeChangedHandler(_handlePipModeChanged);
    unawaited(_enterPlayerMode());
    if (_request.playAsBundle) {
      // The sheet runs a progress dialog, so it has to wait for the first frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_startBundlePlayback(_request.initialStream));
      });
    } else {
      unawaited(_initialize(stream: _request.initialStream, resume: true));
    }
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    _uiTimer?.cancel();
    _controlsHideTimer?.cancel();
    _seekFeedbackTimer?.cancel();
    _bundleCancelToken?.cancel('player-disposed');
    _castController.removeListener(_onCastChanged);
    _castController.dispose();
    PlayerPipService.setModeChangedHandler(null);
    unawaited(PlayerPipService.setEnabled(enabled: false));
    _controller?.removeListener(_onControllerChanged);
    _controller?.dispose();
    // A full episode is hundreds of megabytes, so the bundle lives only while
    // the viewer stays in the player.
    _livePlayers--;
    if (_livePlayers <= 0) {
      _livePlayers = 0;
      unawaited(_bundleService.clear());
    }
    _rootFocusNode.dispose();
    _playFocusNode.dispose();
    _seekFocusNode.dispose();
    if (!_playerModeExited) unawaited(_exitPlayerMode(saveProgress: false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final tvMode = isTenFootUi(context);

    final playerBody = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggleControlsVisibility,
      onDoubleTapDown: _handleDoubleTapSeek,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(
            child: _error != null
                ? _PlayerError(error: _error!, onRetry: _retry)
                : _isInitializing ||
                      controller == null ||
                      !controller.value.isInitialized
                ? const _PlayerLoading()
                : AspectRatio(
                    aspectRatio: controller.value.aspectRatio,
                    child: VideoPlayer(controller),
                  ),
          ),
          if (_seekFeedbackText != null)
            _SeekFeedback(
              text: _seekFeedbackText!,
              alignment: _seekFeedbackAlignment,
            ),
          if (controller != null)
            _PlayerControls(
              visible: _showControls && !_isInPip,
              controller: controller,
              playFocusNode: _playFocusNode,
              seekFocusNode: _seekFocusNode,
              title: _request.episode.title,
              subtitle: displayReleaseTitle(_request.release),
              streams: _request.streams,
              currentStream: _currentStream,
              onBack: _closePlayer,
              onTogglePlay: () {
                _togglePlay();
                _scheduleControlsAutoHide();
              },
              onSeek: (position) {
                unawaited(_seekTo(position));
                _scheduleControlsAutoHide();
              },
              onSeekRelative: (offset) {
                unawaited(_seekRelative(offset));
                _scheduleControlsAutoHide();
              },
              onStreamSelected: _switchStream,
              onBundleSelected: _selectBundleStream,
              showCast: !tvMode,
              castActive: _castController.isCasting,
              onCast: () => unawaited(_openCastSheet()),
            ),
        ],
      ),
    );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        // On a TV the first remote Back press only dismisses the on-screen
        // controls, so they disappear the moment the user asks for it. The
        // second press (or the on-screen arrow) exits the player.
        if (_showControls && !_isInPip) {
          _hideControlsNow();
          return;
        }
        unawaited(_closePlayer());
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: tvMode
            ? Focus(
                focusNode: _rootFocusNode,
                autofocus: true,
                onKeyEvent: _handleTvKeyEvent,
                child: playerBody,
              )
            : playerBody,
      ),
    );
  }

  /// Remote control support: media keys always work, while D-pad/select fall
  /// through to the focused on-screen button whenever the controls are open.
  KeyEventResult _handleTvKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;

    if (key == LogicalKeyboardKey.mediaPlayPause) {
      _togglePlay();
      _scheduleControlsAutoHide();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPlay) {
      final controller = _controller;
      if (controller != null && !controller.value.isPlaying) _togglePlay();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaPause) {
      final controller = _controller;
      if (controller != null && controller.value.isPlaying) _togglePlay();
      return KeyEventResult.handled;
    }

    // The D-pad only drives the on-screen buttons while one of them owns the
    // focus. Otherwise `OK`/seek keep working on the root node, even if the
    // controls happen to be visible.
    final controlsVisible = _showControls && !_isInPip;
    if (controlsVisible && !_rootFocusNode.hasPrimaryFocus) {
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.space ||
        key == LogicalKeyboardKey.gameButtonA) {
      _togglePlay();
      _scheduleControlsAutoHide();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft) {
      unawaited(_seekRelative(const Duration(seconds: -10)));
      _showSeekFeedback(true);
      _scheduleControlsAutoHide();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      unawaited(_seekRelative(const Duration(seconds: 10)));
      _showSeekFeedback(false);
      _scheduleControlsAutoHide();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown) {
      _toggleControlsVisibility();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Vertical D-pad presses on the progress bar must never change the position:
  /// they return the focus to the play/pause button instead.
  KeyEventResult _handleSeekSliderKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.arrowUp &&
        key != LogicalKeyboardKey.arrowDown) {
      return KeyEventResult.ignored;
    }
    if (_playFocusNode.context != null) {
      _playFocusNode.requestFocus();
    }
    _scheduleControlsAutoHide();
    return KeyEventResult.handled;
  }

  Future<void> _initialize({
    required DreamStream stream,
    required bool resume,
    Duration? preservePosition,
  }) async {
    setState(() {
      _isInitializing = true;
      _error = null;
      _currentStream = stream;
      _showControls = true;
      _completionHandled = false;
    });

    _uiTimer?.cancel();
    _controlsHideTimer?.cancel();
    final old = _controller;
    old?.removeListener(_onControllerChanged);
    await old?.dispose();
    // Start the auto-hide countdown and put the remote on the pause button.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_showControls) return;
      if (!isTenFootUi(context)) return;
      _showControlsNow();
    });
    try {
      final VideoPlayerController controller;
      if (stream.url.isScheme('file')) {
        controller = VideoPlayerController.file(
          File(stream.url.toFilePath()),
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: false),
        );
      } else {
        controller = VideoPlayerController.networkUrl(
          stream.url,
          httpHeaders: stream.headers,
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: false),
        );
      }
      _controller = controller;
      controller.addListener(_onControllerChanged);
      unawaited(
        ref
            .read(playbackRepositoryProvider)
            .saveDreamStreamSession(
              release: _request.release,
              episode: _request.episode,
              stream: stream,
            ),
      );
      await controller.initialize();
      await PlayerPipService.setEnabled(
        enabled: true,
        aspectRatio: controller.value.aspectRatio,
      );

      final resumePosition =
          preservePosition ??
          (resume
              ? (await ref
                        .read(playbackRepositoryProvider)
                        .getPosition(
                          releaseId: '${_request.release.id}',
                          episodeId: _request.episode.id,
                        ))
                    ?.position
              : null);
      if (resumePosition != null &&
          resumePosition > const Duration(seconds: 5)) {
        await controller.seekTo(resumePosition);
      }
      await controller.play();
      _startProgressTimer();
      _startUiTimer();
      _scheduleControlsAutoHide();

      if (mounted) {
        setState(() => _isInitializing = false);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error;
          _isInitializing = false;
        });
      }
    }
  }

  Future<void> _switchStream(DreamStream stream) async {
    final position = _controller?.value.position;
    Navigator.pop(context);
    await _saveProgress();
    await _initialize(
      stream: stream,
      resume: false,
      preservePosition: position,
    );
  }

  /// Chosen in the quality sheet: build the single file first, play it after.
  void _selectBundleStream(DreamStream stream) {
    Navigator.pop(context);
    unawaited(_startBundlePlayback(stream));
  }

  /// Downloads the whole rendition and opens the glued file once it is ready.
  ///
  /// A determinate Material 3 ring covers the player while the segments are
  /// fetched; the episode itself starts only when the file is complete, so it
  /// then plays without a single network stall.
  Future<void> _startBundlePlayback(DreamStream stream) async {
    if (_bundleCancelToken != null) return;
    final controller = _controller;
    final wasPlaying = controller?.value.isPlaying ?? false;
    if (wasPlaying) unawaited(controller!.pause());

    final file = await _buildBundleFile(stream);
    if (file == null) {
      if (!mounted) return;
      if (wasPlaying) {
        unawaited(_controller?.play());
      } else if (_controller == null) {
        // Nothing is playing yet: the viewer came here for this very episode,
        // so fall back to the network stream instead of a blank screen.
        await _initialize(stream: stream, resume: true);
      }
      return;
    }
    if (!mounted) return;

    final position = _controller?.value.position;
    final bundle = DreamStream(
      id: 'bundle_${stream.episodeId}_${stream.quality}',
      releaseId: stream.releaseId,
      episodeId: stream.episodeId,
      url: Uri.file(file.path),
      type: DreamStreamType.mp4,
      quality: stream.quality,
    );
    await _saveProgress();
    await _initialize(
      stream: bundle,
      resume: false,
      preservePosition: position,
    );
  }

  /// Builds the single file behind a progress dialog and returns it.
  ///
  /// Returns `null` when the viewer cancels or the build fails; the failure is
  /// reported with a SnackBar here, so both the player and the cast sheet get
  /// the same behaviour.
  Future<File?> _buildBundleFile(DreamStream stream) async {
    if (_bundleCancelToken != null || !mounted) return null;

    final cancelToken = CancelToken();
    _bundleCancelToken = cancelToken;
    final progress = ValueNotifier<HlsBundleProgress?>(null);

    BuildContext? dialogContext;
    var dialogOpen = true;

    // Closing the dialog must be idempotent: "Отмена" in the dialog and the
    // cancelled build both call it, and a second pop would close the player.
    void closeDialog() {
      if (!dialogOpen) return;
      dialogOpen = false;
      final context = dialogContext;
      if (context != null && context.mounted) Navigator.of(context).pop();
    }

    final dialogClosed = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        dialogContext = context;
        return _BundleDownloadDialog(
          progress: progress,
          onCancel: () {
            if (!cancelToken.isCancelled) cancelToken.cancel('user');
            closeDialog();
          },
        );
      },
    );

    try {
      final file = await _bundleService.build(
        stream: stream,
        cancelToken: cancelToken,
        onProgress: (value) => progress.value = value,
      );
      closeDialog();
      await dialogClosed;
      return file;
    } catch (error) {
      closeDialog();
      await dialogClosed;
      if (!mounted) return null;
      final message = cancelToken.isCancelled
          ? 'Скачивание отменено.'
          : error is HlsBundleException
          ? error.message
          : error is AppException
          ? error.message
          : 'Не удалось собрать файл: $error';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
      return null;
    } finally {
      if (_bundleCancelToken == cancelToken) _bundleCancelToken = null;
      progress.dispose();
    }
  }

  void _handlePipModeChanged(bool active) {
    if (!mounted) return;
    setState(() {
      _isInPip = active;
      if (active) _showControls = false;
    });
  }

  void _onControllerChanged() {
    final controller = _controller;
    if (controller == null || !mounted) return;
    if (controller.value.hasError) {
      setState(
        () => _error =
            controller.value.errorDescription ?? 'Ошибка воспроизведения',
      );
      return;
    }

    final duration = controller.value.duration;
    final position = controller.value.position;
    if (!_completionHandled &&
        duration > Duration.zero &&
        position >= duration - const Duration(milliseconds: 700)) {
      _completionHandled = true;
      unawaited(_handlePlaybackCompleted());
    }
  }

  void _togglePlay() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    controller.value.isPlaying ? controller.pause() : controller.play();
    setState(() {});
  }

  Future<void> _seekTo(Duration position) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    await controller.seekTo(
      _clampDuration(position, controller.value.duration),
    );
    if (mounted) setState(() {});
  }

  Future<void> _seekRelative(Duration offset) async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    final target = controller.value.position + offset;
    await controller.seekTo(_clampDuration(target, controller.value.duration));
    if (mounted) setState(() {});
  }

  void _handleDoubleTapSeek(TapDownDetails details) {
    final width = MediaQuery.sizeOf(context).width;
    final backward = details.localPosition.dx < width / 2;
    final offset = Duration(seconds: backward ? -10 : 10);
    unawaited(_seekRelative(offset));
    _showSeekFeedback(backward);
    _scheduleControlsAutoHide();
  }

  void _showSeekFeedback(bool backward) {
    _seekFeedbackTimer?.cancel();
    setState(() {
      if (_seekFeedbackBackward == backward && _seekFeedbackText != null) {
        _seekFeedbackSeconds += 10;
      } else {
        _seekFeedbackBackward = backward;
        _seekFeedbackSeconds = 10;
      }
      _seekFeedbackText = backward
          ? '-$_seekFeedbackSeconds сек'
          : '+$_seekFeedbackSeconds сек';
      _seekFeedbackAlignment = backward
          ? Alignment.centerLeft
          : Alignment.centerRight;
    });
    _seekFeedbackTimer = Timer(const Duration(milliseconds: 900), () {
      if (!mounted) return;
      setState(() {
        _seekFeedbackText = null;
        _seekFeedbackSeconds = 0;
        _seekFeedbackBackward = null;
      });
    });
  }

  void _onCastChanged() {
    final active = _castController.isCasting;
    if (active && !_castWasActive) {
      final controller = _controller;
      if (controller != null) unawaited(controller.pause());
    }
    _castWasActive = active;
    if (mounted) setState(() {});
  }

  Future<void> _openCastSheet() async {
    final stream = _currentStream;
    if (stream == null) return;
    final bundleStream = stream.url.isScheme('file')
        ? null
        : pickBundleStream(_request.streams);
    await showCastSheet(
      context,
      controller: _castController,
      source: stream.url,
      title: _request.episode.title,
      prepareLocalFile: bundleStream == null
          ? null
          : () => _buildBundleFile(bundleStream),
    );
  }

  Future<void> _closePlayer() async {
    if (_isClosing) return;
    _isClosing = true;
    await _exitPlayerMode();
    if (mounted) Navigator.pop(context);
  }

  Future<void> _retry() async {
    final stream = _currentStream;
    if (stream == null) return;
    await _initialize(stream: stream, resume: true);
  }

  void _startProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      unawaited(_saveProgress());
    });
  }

  void _startUiTimer() {
    _uiTimer?.cancel();
    _uiTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final controller = _controller;
      if (!mounted || controller == null || !controller.value.isInitialized) {
        return;
      }
      setState(() {});
    });
  }

  void _toggleControlsVisibility() {
    if (_showControls) {
      _hideControlsNow();
      return;
    }
    _showControlsNow();
  }

  /// Hides the controls at once and returns the remote to the root node, so the
  /// very next `OK` toggles playback instead of pressing an invisible button.
  void _hideControlsNow() {
    _controlsHideTimer?.cancel();
    if (!_showControls) return;
    setState(() => _showControls = false);
    _restoreRootFocus();
  }

  void _showControlsNow() {
    if (!mounted) return;
    setState(() => _showControls = true);
    _scheduleControlsAutoHide();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_showControls) return;
      if (_playFocusNode.context != null) _playFocusNode.requestFocus();
    });
  }

  /// Puts the focus back on the node that handles remote keys, so the next
  /// `OK` toggles playback instead of activating an invisible button.
  void _restoreRootFocus() {
    if (!mounted || _rootFocusNode.context == null) return;
    // A modal sheet (quality picker, stream picker) may be on top of the
    // player route. Stealing the focus back would leave the sheet without a
    // visible ring, so the remote would silently stop working there.
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    _rootFocusNode.requestFocus();
  }

  void _scheduleControlsAutoHide() {
    _controlsHideTimer?.cancel();
    // A remote is used intermittently and the overlay is bulky on a TV, so it
    // goes away sooner there than it does for touch users.
    final delay = isTenFootUi(context)
        ? const Duration(seconds: 5)
        : const Duration(seconds: 10);
    _controlsHideTimer = Timer(delay, () {
      if (!mounted) return;
      // While a sheet sits on top of the player its own focus must be kept, so
      // the controls stay visible (behind the barrier) instead of vanishing
      // and leaving the remote with nothing to control.
      if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
      setState(() => _showControls = false);
      _restoreRootFocus();
    });
  }

  Future<void> _handlePlaybackCompleted() async {
    await _saveProgress();
    if (!mounted) return;

    final nextEpisode = _nextEpisode();
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Серия закончилась'),
        content: Text(
          nextEpisode == null
              ? 'Это последняя доступная серия.'
              : 'Перейти к следующей серии?',
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(context);
              unawaited(_closePlayer());
            },
            child: const Text('К тайтлу'),
          ),
          if (nextEpisode != null)
            FilledButton(
              onPressed: () {
                Navigator.pop(context);
                unawaited(_playNextEpisode(nextEpisode));
              },
              child: const Text('Следующая серия'),
            ),
        ],
      ),
    );
  }

  DreamEpisode? _nextEpisode() {
    final queue = _request.episodeQueue;
    if (queue.isEmpty) return null;
    final currentIndex = queue.indexWhere(
      (episode) => episode.id == _request.episode.id,
    );
    if (currentIndex < 0 || currentIndex + 1 >= queue.length) return null;
    return queue[currentIndex + 1];
  }

  Future<void> _playNextEpisode(DreamEpisode episode) async {
    setState(() {
      _isInitializing = true;
      _showControls = true;
      _error = null;
    });

    try {
      final db = ref.read(appDatabaseProvider);
      final downloaded = await db.downloadedEpisode(
        _request.release.id,
        episode.id,
      );

      if (downloaded != null && downloaded.status == 'completed') {
        final localStream = DreamStream(
          id: 'local_${episode.id}',
          releaseId: _request.release.id,
          episodeId: episode.id,
          url: Uri.file(downloaded.localFilePath),
          type: downloaded.localFilePath.toLowerCase().endsWith('.mp4')
              ? DreamStreamType.mp4
              : DreamStreamType.hls,
          quality: downloaded.streamQuality,
        );
        _request = PlaybackRequest(
          release: _request.release,
          episode: episode,
          streams: [localStream],
          initialStream: localStream,
          episodeQueue: _request.episodeQueue,
        );
        await _initialize(stream: localStream, resume: true);
        return;
      }

      final data = await ref
          .read(releaseRepositoryProvider)
          .getStreams(episode);
      if (data.value.isEmpty) {
        throw StateError('Для следующей серии не найден поток.');
      }
      final preferred = _pickPreferredStream(data.value);
      _request = PlaybackRequest(
        release: _request.release,
        episode: episode,
        streams: data.value,
        initialStream: preferred,
        episodeQueue: _request.episodeQueue,
      );
      await _initialize(stream: preferred, resume: true);
      // The previous episode's bundle is not needed any more.
      unawaited(_bundleService.clear());
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error;
        _isInitializing = false;
      });
    }
  }

  DreamStream _pickPreferredStream(List<DreamStream> streams) {
    final preference = ref.read(preferredStreamTechnologyProvider);
    final current = _currentStream;
    return pickPreferredStream(streams, preference, fallback: current);
  }

  Future<void> _saveProgress() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    await ref
        .read(playbackRepositoryProvider)
        .saveWatchProgress(
          release: _request.release,
          episode: _request.episode,
          position: controller.value.position,
          duration: controller.value.duration,
        );
  }

  Future<void> _enterPlayerMode() async {
    _playerModeExited = false;
    await WakelockPlus.enable();
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
      DeviceOrientation.portraitUp,
    ]);
  }

  Future<void> _exitPlayerMode({bool saveProgress = true}) async {
    if (_playerModeExited) return;
    _playerModeExited = true;
    if (saveProgress) await _saveProgress();
    await PlayerPipService.setEnabled(enabled: false);
    await WakelockPlus.disable();
    await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    await SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
    await Future<void>.delayed(const Duration(milliseconds: 120));
    await SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
  }

  Duration _clampDuration(Duration value, Duration max) {
    if (value < Duration.zero) return Duration.zero;
    if (max > Duration.zero && value > max) return max;
    return value;
  }
}

class _PlayerControls extends StatelessWidget {
  const _PlayerControls({
    required this.visible,
    required this.controller,
    required this.playFocusNode,
    required this.seekFocusNode,
    required this.title,
    required this.subtitle,
    required this.streams,
    required this.currentStream,
    required this.onBack,
    required this.onTogglePlay,
    required this.onSeek,
    required this.onSeekRelative,
    required this.onStreamSelected,
    required this.onBundleSelected,
    required this.showCast,
    required this.castActive,
    required this.onCast,
  });

  final bool visible;
  final VideoPlayerController controller;
  final FocusNode playFocusNode;
  final FocusNode seekFocusNode;
  final String title;
  final String subtitle;
  final List<DreamStream> streams;
  final DreamStream? currentStream;
  final VoidCallback onBack;
  final VoidCallback onTogglePlay;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<Duration> onSeekRelative;
  final ValueChanged<DreamStream> onStreamSelected;
  final ValueChanged<DreamStream> onBundleSelected;
  final bool showCast;
  final bool castActive;
  final VoidCallback onCast;

  @override
  Widget build(BuildContext context) {
    final value = controller.value;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final size = MediaQuery.sizeOf(context);
    final compact = size.width < 640 || size.height < 420;
    final horizontalPadding = compact ? 12.0 : 28.0;

    return IgnorePointer(
      ignoring: !visible,
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: 0.58),
                Colors.black.withValues(alpha: 0.08),
                Colors.black.withValues(alpha: 0.64),
              ],
              stops: const [0, 0.48, 1],
            ),
          ),
          child: SafeArea(
            minimum: EdgeInsets.fromLTRB(
              horizontalPadding,
              compact ? 8 : 12,
              horizontalPadding,
              compact ? 8 : 14,
            ),
            child: Column(
              children: [
                _TopBar(
                  title: title,
                  subtitle: subtitle,
                  compact: compact,
                  currentStream: currentStream,
                  decodedHeight: value.isInitialized
                      ? value.size.height.round()
                      : 0,
                  onBack: onBack,
                  onQualityTap: () => _showQualitySheet(context),
                  showCast: showCast,
                  castActive: castActive,
                  onCastTap: onCast,
                ),
                const Spacer(),
                AnimatedScale(
                  scale: visible ? 1 : 0.96,
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  child: _CenterTransportControls(
                    isPlaying: value.isPlaying,
                    compact: compact,
                    playFocusNode: playFocusNode,
                    onTogglePlay: onTogglePlay,
                    onSeekRelative: onSeekRelative,
                  ),
                ),
                const Spacer(),
                _BottomControls(
                  position: value.position,
                  duration: value.duration,
                  compact: compact,
                  accentColor: colors.primary,
                  focusNode: seekFocusNode,
                  onSeek: onSeek,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showQualitySheet(BuildContext context) {
    showChoiceSheet<void>(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      builder: (context) => _QualitySheet(
        streams: streams,
        currentStream: currentStream,
        onStreamSelected: onStreamSelected,
        onBundleSelected: onBundleSelected,
      ),
    );
  }
}

/// Stream picker for the player.
///
/// On a TV the rows are chained manually: a [ListView] owns an internal focus
/// node whose rectangle covers every row, so the D-pad stops on it and no ring
/// is drawn anywhere.
class _QualitySheet extends StatefulWidget {
  const _QualitySheet({
    required this.streams,
    required this.currentStream,
    required this.onStreamSelected,
    required this.onBundleSelected,
  });

  final List<DreamStream> streams;
  final DreamStream? currentStream;
  final ValueChanged<DreamStream> onStreamSelected;
  final ValueChanged<DreamStream> onBundleSelected;

  @override
  State<_QualitySheet> createState() => _QualitySheetState();
}

class _QualitySheetState extends State<_QualitySheet> {
  final _nodes = <int, FocusNode>{};

  FocusNode _nodeOf(int index) =>
      _nodes.putIfAbsent(index, () => FocusNode(debugLabel: 'quality-$index'));

  /// The stream the single-file option builds: the HLS rendition closest to
  /// 1080p. Everything else in the list is played straight from the network.
  DreamStream? _bundleCandidate() => pickBundleStream(widget.streams);

  @override
  void dispose() {
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  KeyEventResult _handleKey(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final down = key == LogicalKeyboardKey.arrowDown;
    final up = key == LogicalKeyboardKey.arrowUp;
    if (!down && !up) return KeyEventResult.ignored;

    final primary = FocusManager.instance.primaryFocus;
    int? current;
    for (final entry in _nodes.entries) {
      if (entry.value == primary) {
        current = entry.key;
        break;
      }
    }
    if (current == null) return KeyEventResult.ignored;

    final next = current + (down ? 1 : -1);
    if (next < 0 || next > _rowCount() - 1) {
      return KeyEventResult.handled;
    }
    final node = _nodeOf(next);
    node.requestFocus();
    revealFocusedRow(node, movingForward: down);
    return KeyEventResult.handled;
  }

  int _rowCount() =>
      widget.streams.length + (_bundleCandidate() != null ? 1 : 0);

  /// The single-file row comes first, so on a TV it is on screen without
  /// scrolling; the rest of the rows are shifted by one.
  int get _bundleOffset => _bundleCandidate() != null ? 1 : 0;

  int _autofocusIndex() {
    final current = widget.currentStream;
    if (current == null) return 0;
    final index = widget.streams.indexOf(current);
    return index < 0 ? 0 : index + _bundleOffset;
  }

  @override
  Widget build(BuildContext context) {
    final isTv = isTenFootUi(context);
    final bundle = _bundleCandidate();
    final autofocusIndex = _autofocusIndex();
    final rows = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
        child: Text(
          'Качество потока',
          style: Theme.of(
            context,
          ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800),
        ),
      ),
      if (bundle != null)
        TvFocusOutline(
          borderRadius: BorderRadius.circular(18),
          child: ListTile(
            focusNode: isTv ? _nodeOf(0) : null,
            // The `OK` on the remote should hit the single-file option right
            // away when it is the one playing.
            autofocus: isTv && autofocusIndex == 0,
            onFocusChange: isTv
                ? (focused) {
                    if (focused) revealFocusedRow(_nodeOf(0));
                  }
                : null,
            onTap: () => widget.onBundleSelected(bundle),
            leading: const Icon(Icons.download_for_offline_outlined),
            title: Text('${bundle.quality}p • одним файлом'),
            subtitle: const Text(
              'Скачать серию целиком и смотреть без буферизации',
            ),
          ),
        ),
      for (var index = 0; index < widget.streams.length; index++)
        TvFocusOutline(
          borderRadius: BorderRadius.circular(18),
          child: ListTile(
            focusNode: isTv ? _nodeOf(index + _bundleOffset) : null,
            selected: widget.streams[index] == widget.currentStream,
            // The remote lands on the active stream, so `OK` is predictable
            // right after the sheet opens.
            autofocus: isTv && index + _bundleOffset == autofocusIndex,
            onFocusChange: isTv
                ? (focused) {
                    if (focused) {
                      revealFocusedRow(_nodeOf(index + _bundleOffset));
                    }
                  }
                : null,
            onTap: () => widget.onStreamSelected(widget.streams[index]),
            leading: Icon(
              widget.streams[index] == widget.currentStream
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
            ),
            title: Text(
              '${_streamLabel(widget.streams[index].type)} • '
              '${widget.streams[index].quality}p',
            ),
            subtitle: Text(widget.streams[index].url.host),
          ),
        ),
    ];

    final content = isTv
        ? SingleChildScrollView(
            padding: const EdgeInsets.only(bottom: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: rows,
            ),
          )
        : ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.only(bottom: 16),
            children: rows,
          );

    return SafeArea(
      child: isTv
          ? Focus(
              canRequestFocus: false,
              onKeyEvent: (node, event) => _handleKey(event),
              child: content,
            )
          : content,
    );
  }
}

/// Determinate Material 3 progress for the "single file" download.
///
/// The dialog cannot be dismissed while the file is being built: the viewer
/// either waits for the ready file or cancels the download explicitly.
class _BundleDownloadDialog extends StatelessWidget {
  const _BundleDownloadDialog({required this.progress, required this.onCancel});

  final ValueListenable<HlsBundleProgress?> progress;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final isTv = isTenFootUi(context);
    return PopScope(
      canPop: false,
      child: AlertDialog(
        icon: const Icon(Icons.download_for_offline_outlined),
        title: const Text('Скачивание серии'),
        content: ValueListenableBuilder<HlsBundleProgress?>(
          valueListenable: progress,
          builder: (context, value, _) {
            final fraction = value?.fraction;
            final percent = fraction == null ? null : (fraction * 100).round();
            final size = value == null ? null : _formatBytes(value.bytes);
            // All segments are on disk: the service now writes the index and
            // glues the parts, which takes a few more seconds.
            final gluing = fraction != null && fraction >= 1;
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 72,
                  height: 72,
                  child: CircularProgressIndicator(
                    value: gluing ? null : fraction,
                    strokeWidth: 6,
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                  gluing
                      ? 'Склеиваем серию в один файл…'
                      : percent == null
                      ? 'Готовим плейлист…'
                      : size == null
                      ? 'Скачано $percent%'
                      : 'Скачано $percent% • $size',
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Text(
                  gluing
                      ? 'Загрузка закончена, осталось немного подождать: '
                            'серия склеивается в один MP4.'
                      : 'После загрузки нужно ещё немного подождать — '
                            'серия склеивается в один MP4, и только потом '
                            'начнётся просмотр.',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            );
          },
        ),
        actions: [
          TextButton(
            autofocus: isTv,
            onPressed: onCancel,
            child: const Text('Отмена'),
          ),
        ],
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.title,
    required this.subtitle,
    required this.compact,
    required this.currentStream,
    required this.decodedHeight,
    required this.onBack,
    required this.onQualityTap,
    required this.showCast,
    required this.castActive,
    required this.onCastTap,
  });

  final String title;
  final String subtitle;
  final bool compact;
  final DreamStream? currentStream;

  /// Height of the frame the decoder is really producing, in pixels. It is 0
  /// until the first frame arrives.
  final int decodedHeight;

  final VoidCallback onBack;
  final VoidCallback onQualityTap;
  final bool showCast;
  final bool castActive;
  final VoidCallback onCastTap;

  @override
  Widget build(BuildContext context) {
    final stream = currentStream;

    return Row(
      children: [
        _FloatingIconButton(
          tooltip: 'Назад',
          icon: Icons.arrow_back,
          onPressed: onBack,
          size: compact ? 48 : 56,
        ),
        SizedBox(width: compact ? 8 : 12),
        Expanded(
          child: _FloatingPill(
            minHeight: compact ? 48 : 56,
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 14 : 18,
              vertical: compact ? 7 : 9,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: compact ? 15 : 17,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                if (!compact) ...[
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                ],
              ],
            ),
          ),
        ),
        SizedBox(width: compact ? 8 : 12),
        if (showCast) ...[
          _FloatingIconButton(
            tooltip: castActive
                ? 'Трансляция включена'
                : 'Транслировать на телевизор',
            icon: castActive ? Icons.cast_connected : Icons.cast,
            onPressed: onCastTap,
            size: compact ? 48 : 56,
            iconSize: compact ? 24 : 26,
            accent: castActive,
          ),
          SizedBox(width: compact ? 8 : 12),
        ],
        _FloatingTextButton(
          tooltip: 'Качество',
          label: stream == null
              ? 'Поток'
              : '${_streamLabel(stream.type)} '
                    '${_effectiveQuality(stream.quality, decodedHeight)}p',
          icon: Icons.high_quality_outlined,
          compact: compact,
          onPressed: onQualityTap,
        ),
      ],
    );
  }
}

class _CenterTransportControls extends StatelessWidget {
  const _CenterTransportControls({
    required this.isPlaying,
    required this.compact,
    required this.playFocusNode,
    required this.onTogglePlay,
    required this.onSeekRelative,
  });

  final bool isPlaying;
  final bool compact;
  final FocusNode playFocusNode;
  final VoidCallback onTogglePlay;
  final ValueChanged<Duration> onSeekRelative;

  @override
  Widget build(BuildContext context) {
    final sideSize = compact ? 58.0 : 72.0;
    final playSize = compact ? 72.0 : 88.0;

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _FloatingIconButton(
          tooltip: 'Назад на 10 секунд',
          icon: Icons.replay_10,
          onPressed: () => onSeekRelative(const Duration(seconds: -10)),
          size: sideSize,
          iconSize: compact ? 30 : 34,
        ),
        SizedBox(width: compact ? 18 : 30),
        _FloatingIconButton(
          tooltip: isPlaying ? 'Пауза' : 'Воспроизвести',
          icon: isPlaying ? Icons.pause : Icons.play_arrow,
          onPressed: onTogglePlay,
          focusNode: playFocusNode,
          size: playSize,
          iconSize: compact ? 42 : 50,
          accent: true,
        ),
        SizedBox(width: compact ? 18 : 30),
        _FloatingIconButton(
          tooltip: 'Вперёд на 10 секунд',
          icon: Icons.forward_10,
          onPressed: () => onSeekRelative(const Duration(seconds: 10)),
          size: sideSize,
          iconSize: compact ? 30 : 34,
        ),
      ],
    );
  }
}

class _BottomControls extends StatelessWidget {
  const _BottomControls({
    required this.position,
    required this.duration,
    required this.compact,
    required this.accentColor,
    required this.onSeek,
    this.focusNode,
  });

  final Duration position;
  final Duration duration;
  final bool compact;
  final Color accentColor;
  final ValueChanged<Duration> onSeek;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final effectiveDuration = duration <= Duration.zero
        ? const Duration(seconds: 1)
        : duration;
    final max = effectiveDuration.inMilliseconds.toDouble();
    final value = position.inMilliseconds.clamp(0, max.toInt()).toDouble();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TvFocusOutline(
          borderRadius: BorderRadius.circular(12),
          child: Row(
            children: [
              _TimeLabel(_formatDuration(position)),
              Expanded(
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: compact ? 5 : 7,
                    thumbShape: RoundSliderThumbShape(
                      enabledThumbRadius: compact ? 6 : 7,
                    ),
                    overlayShape: RoundSliderOverlayShape(
                      overlayRadius: compact ? 18 : 22,
                    ),
                    activeTrackColor: accentColor,
                    inactiveTrackColor: Colors.white.withValues(alpha: 0.26),
                    thumbColor: accentColor,
                    overlayColor: accentColor.withValues(alpha: 0.18),
                  ),
                  child: Slider(
                    focusNode: focusNode,
                    min: 0,
                    max: max,
                    value: value,
                    onChanged: (next) {
                      onSeek(Duration(milliseconds: next.round()));
                    },
                  ),
                ),
              ),
              _TimeLabel(_formatDuration(duration)),
            ],
          ),
        ),
      ],
    );
  }
}

class _FloatingPill extends StatelessWidget {
  const _FloatingPill({
    required this.child,
    required this.minHeight,
    required this.padding,
  });

  final Widget child;
  final double minHeight;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: _BackdropFilterLayer(
        child: Container(
          constraints: BoxConstraints(minHeight: minHeight),
          padding: padding,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.42),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: Colors.white.withValues(alpha: 0.13)),
          ),
          child: child,
        ),
      ),
    );
  }
}

class _FloatingIconButton extends StatelessWidget {
  const _FloatingIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    required this.size,
    this.iconSize = 28,
    this.accent = false,
    this.focusNode,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;
  final double size;
  final double iconSize;
  final bool accent;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return TvFocusOutline(
      borderRadius: BorderRadius.circular(size / 2 + 2.5),
      child: Tooltip(
        message: tooltip,
        child: SizedBox.square(
          dimension: size,
          child: Material(
            color: accent
                ? colors.primary.withValues(alpha: 0.86)
                : Colors.black.withValues(alpha: 0.42),
            shape: CircleBorder(
              side: BorderSide(
                color: accent
                    ? colors.primaryContainer.withValues(alpha: 0.38)
                    : Colors.white.withValues(alpha: 0.13),
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              focusNode: focusNode,
              onTap: onPressed,
              child: Icon(
                icon,
                color: accent ? colors.onPrimary : Colors.white,
                size: iconSize,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FloatingTextButton extends StatelessWidget {
  const _FloatingTextButton({
    required this.tooltip,
    required this.label,
    required this.icon,
    required this.compact,
    required this.onPressed,
  });

  final String tooltip;
  final String label;
  final IconData icon;
  final bool compact;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return TvFocusOutline(
      borderRadius: BorderRadius.circular(999),
      child: Tooltip(
        message: tooltip,
        child: Material(
          color: Colors.black.withValues(alpha: 0.42),
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(999),
            side: BorderSide(color: Colors.white.withValues(alpha: 0.13)),
          ),
          child: InkWell(
            onTap: onPressed,
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: compact ? 12 : 16,
                vertical: compact ? 12 : 16,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, color: Colors.white, size: compact ? 20 : 22),
                  if (!compact) ...[
                    const SizedBox(width: 8),
                    Text(
                      label,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BackdropFilterLayer extends StatelessWidget {
  const _BackdropFilterLayer({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // A tiny blur gives dark controls a soft Material surface feeling without
    // turning the whole player into a glassmorphism layout.
    return BackdropFilter(
      filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
      child: child,
    );
  }
}

class _SeekFeedback extends StatelessWidget {
  const _SeekFeedback({required this.text, required this.alignment});

  final String text;
  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return Align(
      alignment: alignment,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 42),
        child: AnimatedScale(
          scale: 1,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: colors.primary.withValues(alpha: 0.88),
              borderRadius: BorderRadius.circular(999),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.28),
                  blurRadius: 18,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
              child: Text(
                text,
                style: TextStyle(
                  color: colors.onPrimary,
                  fontWeight: FontWeight.w900,
                  fontSize: 16,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TimeLabel extends StatelessWidget {
  const _TimeLabel(this.value);

  final String value;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 54,
      child: Text(
        value,
        textAlign: TextAlign.center,
        style: const TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.w800,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _PlayerLoading extends StatelessWidget {
  const _PlayerLoading();

  @override
  Widget build(BuildContext context) {
    return CircularProgressIndicator(
      color: Theme.of(context).colorScheme.primary,
    );
  }
}

class _PlayerError extends StatelessWidget {
  const _PlayerError({required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline, color: colors.primary, size: 44),
          const SizedBox(height: 16),
          const Text(
            'Не удалось воспроизвести серию',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 8),
          const Text(
            'Возможно у вас нет доступа к интернету или поток временно недоступен.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white70),
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: const Text('Повторить'),
          ),
        ],
      ),
    );
  }
}

String _streamLabel(DreamStreamType type) {
  return switch (type) {
    DreamStreamType.hls => 'HLS',
    DreamStreamType.dash => 'DASH',
    DreamStreamType.mp4 => 'MP4',
    DreamStreamType.webm => 'WebM',
    DreamStreamType.audio => 'Аудио',
    DreamStreamType.unknown => 'Поток',
  };
}

/// The nominal stream quality can promise more than the device is able to
/// decode: an adaptive AV1 playlist on a TV without an AV1 decoder drops to its
/// 480p rendition while the URL still says 1080p. Showing the decoded height
/// keeps the badge honest instead of blaming the stream for a wrong number.
int _effectiveQuality(int nominal, int decodedHeight) {
  if (decodedHeight <= 0) return nominal;
  return decodedHeight < nominal ? decodedHeight : nominal;
}

String _formatDuration(Duration duration) {
  final normalized = duration < Duration.zero ? Duration.zero : duration;
  final hours = normalized.inHours;
  final minutes = normalized.inMinutes.remainder(60).toString().padLeft(2, '0');
  final seconds = normalized.inSeconds.remainder(60).toString().padLeft(2, '0');
  return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes Б';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(1)} КБ';
  final mb = kb / 1024;
  if (mb < 1024) return '${mb.toStringAsFixed(1)} МБ';
  return '${(mb / 1024).toStringAsFixed(1)} ГБ';
}
