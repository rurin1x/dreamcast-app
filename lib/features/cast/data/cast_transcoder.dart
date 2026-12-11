import 'dart:async';
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_full/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_full/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new_full/log.dart';
import 'package:ffmpeg_kit_flutter_new_full/return_code.dart';

/// What the phone sends to the TV.
enum CastVideoMode {
  /// The source stream is handed over untouched. Only TVs with an AV1 decoder
  /// can play it, but it costs no CPU on the phone.
  passthroughAv1,

  /// The phone decodes AV1 and encodes HEVC in real time, then serves HLS from
  /// its own HTTP server. Works on TVs without AV1 (Chromecast, most Android
  /// TV boxes).
  hevc,

  /// Same as [hevc] but H.264. Slower to look good, but every receiver decodes
  /// it, including old TVs.
  h264,
}

/// Runs one `ffmpeg` transcode from the remote stream into a local HLS folder.
///
/// The folder is watched by [LocalMediaServer]; ffmpeg writes the playlist and
/// two-second segments into it while the receiver plays.
final class CastTranscoder {
  CastTranscoder({required this.output, this.onLog});

  final Directory output;
  final void Function(String message)? onLog;

  FFmpegSession? _session;
  String? _failure;
  int _lastReportedSecond = -1;
  int _lastTimeMs = 0;
  double _speed = 0;
  final _recentLogs = <String>[];
  DateTime _lastProgressAt = DateTime.now();

  bool get isRunning => _session != null;

  /// The last lines ffmpeg printed, for the diagnostics panel.
  List<String> get recentLogs => List.unmodifiable(_recentLogs);

  /// How many seconds of video the encoder has produced so far.
  int get transcodedSeconds =>
      _lastReportedSecond < 0 ? 0 : _lastReportedSecond;

  /// Encoder throughput relative to real time (1.0 means real time).
  double get speed => _speed;

  /// Filled when ffmpeg exits with a failure: the first lines of its output.
  String? get failure => _failure;

  /// True when ffmpeg stopped producing packets for [timeout].
  ///
  /// MediaCodec encoders can die without ffmpeg noticing, and then the session
  /// hangs forever instead of returning an error. The watchdog turns that into
  /// a normal failure so the caller can fall back to another codec.
  bool hasStalled({
    Duration timeout = const Duration(seconds: 12),
  }) =>
      _session != null &&
      DateTime.now().difference(_lastProgressAt) > timeout;

  Future<void> start({
    required Uri source,
    required Map<String, String> headers,
    required String videoCodec,
    String decoder = 'libdav1d',
    int? scaleHeight,
    int frameRate = 24,
  }) async {
    _failure = null;
    _lastReportedSecond = -1;
    _lastTimeMs = 0;
    _speed = 0;
    _recentLogs.clear();
    _lastProgressAt = DateTime.now();
    final command = _buildCommand(
      source: source,
      headers: headers,
      videoCodec: videoCodec,
      decoder: decoder,
      scaleHeight: scaleHeight,
      frameRate: frameRate,
    );
    onLog?.call('ffmpeg $command');
    _session = await FFmpegKit.executeAsync(
      command,
      (session) async {
        final code = await session.getReturnCode();
        if (!ReturnCode.isSuccess(code) && !ReturnCode.isCancel(code)) {
          final output = await session.getOutput();
          _failure = _firstError(output) ?? 'ffmpeg exited with $code';
          onLog?.call('ffmpeg failed: $_failure');
        }
        _session = null;
      },
      (Log log) {
        final message = log.getMessage().trim();
        if (message.isNotEmpty) {
          _recentLogs.add(message);
          if (_recentLogs.length > 20) _recentLogs.removeAt(0);
        }
        if (message.contains('Error') ||
            message.contains('error') ||
            message.contains('Unable') ||
            message.contains('Invalid')) {
          onLog?.call(message);
        }
      },
      (statistics) {
        // ffmpeg calls this even when the encoder stopped advancing, so only a
        // growing output time proves that real work is happening.
        final time = statistics.getTime();
        if (time > 0 && time > _lastTimeMs) {
          _lastTimeMs = time;
          _lastProgressAt = DateTime.now();
        }
        if (time <= 0) return;
        final speed = statistics.getSpeed();
        _speed = speed;
        final second = (time / 1000).floor();
        if (second == _lastReportedSecond) return;
        _lastReportedSecond = second;
        onLog?.call('transcoded ${second}s at ${statistics.getSpeed()}x');
      },
    );
  }

  Future<void> stop() async {
    final session = _session;
    _session = null;
    if (session == null) return;
    try {
      await session.cancel();
    } on Object {
      // The process may already be gone.
    }
  }

  String _buildCommand({
    required Uri source,
    required Map<String, String> headers,
    required String videoCodec,
    required String decoder,
    required int? scaleHeight,
    required int frameRate,
  }) {
    final headerLines = headers.entries
        .where(
          (entry) => const {
            'referer',
            'origin',
            'user-agent',
          }.contains(entry.key.toLowerCase()),
        )
        .map((entry) => '${entry.key}: ${entry.value}')
        .join('\r\n');
    final headerArgument = headerLines.isEmpty
        ? ''
        : '-headers "$headerLines" ';
    final isHevc = videoCodec == 'hevc_mediacodec';
    final scaled = scaleHeight != null;
    final bitrate = isHevc
        ? (scaled ? '3000k' : '6000k')
        : (scaled ? '5000k' : '8000k');
    final scaleArgument = scaleHeight == null ? '' : '-vf scale=-2:$scaleHeight ';
    final gop = (frameRate * 2).clamp(24, 120);
    final outputPath = output.path.replaceAll('\\', '/');
    // MediaCodec encoders only work through the NDK in async mode, otherwise
    // ffmpeg submits no frames and the session silently hangs.
    return '-y -hide_banner -nostdin -loglevel warning '
        '$headerArgument'
        '-probesize 5M -analyzeduration 8M '
        '-c:v $decoder -i "${source.toString()}" '
        '-map 0:v:0 -map 0:a:0? -sn -dn '
        '$scaleArgument-pix_fmt yuv420p '
        '-c:v $videoCodec -b:v $bitrate '
        '-ndk_codec 1 -ndk_async 1 '
        '-g $gop -keyint_min $gop '
        '-c:a aac -b:a 160k -ac 2 '
        '-f hls -hls_time 2 -hls_list_size 10 '
        '-hls_flags delete_segments+independent_segments '
        '-hls_segment_type mpegts '
        '-hls_segment_filename "$outputPath/seg%05d.ts" '
        '"$outputPath/index.m3u8"';
  }

  static String? _firstError(String? output) {
    if (output == null || output.trim().isEmpty) return null;
    final lines = output
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .take(3)
        .join(' ');
    if (lines.isEmpty) return null;
    return lines.length <= 400 ? lines : lines.substring(0, 400);
  }
}
