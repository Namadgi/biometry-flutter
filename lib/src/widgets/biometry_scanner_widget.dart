import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_session/audio_session.dart';
import 'package:camera/camera.dart';
import 'package:flutter/widgets.dart';
import 'package:video_compress/video_compress.dart';

/// A widget that records a video of the user's face for the duration of a
/// phrase, showing a circular progress border while recording.
///
/// Recording starts as soon as the camera is ready and lasts one second per
/// word of [phrase]. The widget does not display the phrase itself — show it
/// alongside the widget so the user knows what to say. When the time is up,
/// the recording stops and the (compressed) video is passed to [onCapture].
class BiometryScannerWidget extends StatefulWidget {
  /// The phrase to be spoken by the user. Its word count sets the recording
  /// length (one second per word).
  final String phrase;

  /// Called when the video recording completes.
  final Function(File videoFile) onCapture;

  /// Called when the camera cannot be set up or recording fails. The widget
  /// also shows an error message in place of the preview.
  final void Function(Object error)? onError;

  /// The test controller to use for testing.
  final CameraController? testController; // Optional test controller

  /// Creates a new [BiometryScannerWidget] instance.
  const BiometryScannerWidget({
    super.key,
    required this.phrase,
    required this.onCapture,
    this.onError,
    this.testController,
  });

  @override
  BiometryScannerWidgetState createState() => BiometryScannerWidgetState();
}

/// The state of the [BiometryScannerWidget].
class BiometryScannerWidgetState extends State<BiometryScannerWidget>
    with TickerProviderStateMixin {
  /// Creates the state for a [BiometryScannerWidget].
  BiometryScannerWidgetState();

  CameraController? _cameraController;
  late Future<void> _initializeControllerFuture;
  Object? _error;

  /// The number of seconds to display based on the number of words in the phrase.
  late int scanTime;

  // Animation controller for the circular timer.
  late AnimationController _timerController;
  late Animation<double> _timerAnimation;

  int _elapsedSeconds = 0;
  Timer? _recordingTimer;

  @override
  void initState() {
    super.initState();
    _initializeControllerFuture = _setupCamera();
    scanTime = widget.phrase.split(" ").length; // 1 second per word.
    _timerController = AnimationController(
      vsync: this,
      duration: Duration(seconds: scanTime),
    );
    _timerAnimation = Tween<double>(begin: 0, end: 1).animate(_timerController);

    // Start after the camera is ready.
    _initializeControllerFuture.then((_) {
      if (!mounted || _error != null) return;
      _startRecording();
      _timerController.forward();
    });
  }

  Future<void> _setupCamera() async {
    try {
      await _configureAudioSession();
      if (widget.testController != null) {
        _cameraController = widget.testController;
      } else {
        final cameras = await availableCameras();
        if (cameras.isEmpty) {
          throw CameraException('NoCamera', 'No camera is available.');
        }
        final frontCamera = cameras.firstWhere(
          (camera) => camera.lensDirection == CameraLensDirection.front,
          orElse: () => cameras.first,
        );
        _cameraController = CameraController(
          frontCamera,
          ResolutionPreset.medium,
          enableAudio: true,
        );
      }
      await _cameraController!.initialize();
    } catch (e) {
      _handleError(e);
    }
  }

  /// Configures the shared audio session for recording speech. Done here
  /// rather than at SDK initialization so the host app's audio is only
  /// affected while a capture is in progress.
  Future<void> _configureAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(
        AudioSessionConfiguration(
          avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
          avAudioSessionCategoryOptions:
              AVAudioSessionCategoryOptions.mixWithOthers,
          androidAudioAttributes: const AndroidAudioAttributes(
            contentType: AndroidAudioContentType.speech,
            usage: AndroidAudioUsage.voiceCommunication,
          ),
          androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
          androidWillPauseWhenDucked: false,
        ),
      );
    } catch (e) {
      debugPrint('Error configuring audio session: $e');
    }
  }

  void _handleError(Object error) {
    debugPrint('Biometry scanner error: $error');
    _recordingTimer?.cancel();
    if (!mounted) return;
    setState(() => _error = error);
    widget.onError?.call(error);
  }

  Future<void> _startRecording() async {
    try {
      await _cameraController!.startVideoRecording();
      if (!mounted) return;
      _recordingTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
        _elapsedSeconds++;
        if (_elapsedSeconds >= scanTime) {
          timer.cancel();
          _stopRecording();
        }
      });
    } catch (e) {
      _handleError(e);
    }
  }

  Future<void> _stopRecording() async {
    try {
      final file = await _cameraController!.stopVideoRecording();
      File videoFile;
      try {
        final compressedFile = await compressVideo(file.path);
        videoFile = compressedFile ?? File(file.path);
      } catch (e) {
        videoFile = File(file.path);
      }
      if (videoFile.path != file.path) {
        // The uncompressed original is no longer needed.
        try {
          await File(file.path).delete();
        } catch (_) {}
      }
      if (!mounted) return;
      widget.onCapture(videoFile);
    } catch (e) {
      _handleError(e);
    }
  }

  /// Compresses the video file at the given path and returns the compressed file.
  Future<File?> compressVideo(String videoPath) async {
    final compressedVideo = await VideoCompress.compressVideo(
      videoPath,
      quality: VideoQuality.DefaultQuality,
    );
    return compressedVideo?.file;
  }

  @override
  void dispose() {
    _recordingTimer?.cancel();
    _cameraController?.dispose();
    _timerController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: _initializeControllerFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          // An empty progress ring while the camera starts.
          return const Center(
            child: SizedBox(
              width: 400,
              height: 400,
              child: CustomPaint(painter: TimerBorderPainter(0)),
            ),
          );
        }
        final controller = _cameraController;
        if (_error != null ||
            controller == null ||
            !controller.value.isInitialized) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.all(16),
              child: Text(
                'The camera could not be started.',
                textAlign: TextAlign.center,
              ),
            ),
          );
        }
        return Stack(
          children: [
            Positioned.fill(
              child: Center(
                child: SizedBox(
                  width: 400,
                  height: 400,
                  child: ClipOval(
                    child: Center(
                      child: Transform.scale(
                        scale: controller.value.aspectRatio,
                        child: CameraPreview(controller),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Center(
              child: SizedBox(
                width: 400,
                height: 400,
                child: AnimatedBuilder(
                  animation: _timerAnimation,
                  builder: (context, child) {
                    return CustomPaint(
                      painter: TimerBorderPainter(
                        _timerAnimation.value,
                        boxSize: 400,
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Custom painter that draws a circular progress border.
class TimerBorderPainter extends CustomPainter {
  /// The progress value between 0 and 1.
  final double progress;

  /// The size of the box to draw in.
  final double boxSize;

  /// Creates a new [TimerBorderPainter] instance.
  const TimerBorderPainter(this.progress, {this.boxSize = 400});

  @override
  void paint(Canvas canvas, Size size) {
    final double strokeWidth = 16;
    final double radius = (boxSize / 2) - (strokeWidth / 2);
    final Offset center = Offset(size.width / 2, size.height / 2);
    final Rect arcRect = Rect.fromCircle(center: center, radius: radius);

    final backgroundPaint = Paint()
      ..color =
          const Color(0x4D9E9E9E) // grey, 30% opacity
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawArc(arcRect, -pi / 2, 2 * pi, false, backgroundPaint);

    final progressPaint = Paint()
      ..color =
          const Color(0xFF2196F3) // blue
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    double sweepAngle = 2 * pi * progress;
    canvas.drawArc(arcRect, -pi / 2, sweepAngle, false, progressPaint);
  }

  @override
  bool shouldRepaint(covariant TimerBorderPainter oldDelegate) {
    return oldDelegate.progress != progress;
  }
}
