import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';
import 'package:permission_handler/permission_handler.dart';
// path_provider removed — export/share of measurements disabled
import 'concentration.dart';

class EyeTrackingPage extends StatefulWidget {
  const EyeTrackingPage({super.key});

  @override
  State<EyeTrackingPage> createState() => _EyeTrackingPageState();
}

class _EyeTrackingPageState extends State<EyeTrackingPage> {
  CameraController? _controller;
  FaceDetector? _faceDetector;

  bool _streaming = false;
  bool _isDetecting = false;
  Timer? _captureTimer;
  int _frames = 0;
  // Show fatigue panel after starting stream
  bool _showFatiguePanel = false;

  // Lowered for easier debugging/repro (was 400ms)
  final int _captureIntervalMs = 200;
  final double _eyeClosedThreshold = 0.55;
  final int _blinkMinClosedMs = 100;
  final double _headTiltAngleThresholdDeg = 7.0;
  final int _headTiltSustainedMs = 700;
  // Lowered no-blink threshold to 5s for quick repro during debugging (was 12000)
  // Increase to 15s to avoid over-eager alarms
  final int _noBlinkThresholdMs = 15000;

  Size? _previewSize;
  Size? _lastImageSize;
  Offset? _leftEyePreview;
  Offset? _rightEyePreview;

  // Measurement/logging of events disabled (no saving/sharing)
  bool _measuring = false; // kept for UI toggle but recording is disabled
  // Fatigue index tracking
  final List<DateTime> _blinkTimes = [];
  final List<Map<String, DateTime?>> _tiltPeriods =
      []; // {'start': DateTime, 'end': DateTime?}
  final int _fatigueWindowMs = 60000; // 1 minute window
  double _fatigueIndex = 0.0; // 0..100
  double _fatigueBlinkComponent = 0.0;
  double _fatigueTiltComponent = 0.0;
  double _blinkRatePerMin = 0.0;
  double _tiltProportion = 0.0; // 0..1
  Timer? _fatigueTimer;
  // Alert when fatigue index exceeds this threshold (0..100)
  // Fatigue alerting: raise threshold and add hysteresis + sustained check
  final double _fatigueAlertThreshold = 80.0;
  final double _fatigueAlertHysteresis =
      10.0; // amount below threshold to clear
  final int _fatigueAlertConsecutiveNeeded = 3; // checks (timer runs every 2s)
  int _fatigueAlertCounter = 0;
  bool _fatigueAlerted = false;
  // 20-20-20 hint timer
  Timer? _rule202020PeriodicTimer;
  Timer? _rule202020HideTimer;
  Timer? _rule202020InitialTimer;
  bool _show202020Hint = false;
  bool _noBlinkAlerted = false;
  bool _headTiltAlerted = false;
  // No-blink alarm state (audible + repeating)
  bool _noBlinkAlarmActive = false;
  Timer? _noBlinkAlarmTimer;
  final int _noBlinkAlarmIntervalMs = 2000; // ms between alarm sounds

  DateTime? _eyesClosedSince;
  bool _eyesClosed = false;
  // Track sustained very-high-open probability (to detect unnatural prolonged open eyes)
  DateTime? _eyesOpenSince;
  bool _eyesVeryOpenAlerted = false;
  final double _eyeVeryOpenThreshold =
      0.95; // probability threshold considered "very open"
  // Increase sustained very-open duration to 15s
  final int _eyeVeryOpenDurationMs =
      15000; // duration to trigger alarm when very open
  DateTime? _lastBlinkTime;
  DateTime? _headTiltSince;
  // (audio playback removed)
  // Proximity (too-close) detection
  // If the face bounding-box height is >= this fraction of the captured image height,
  // consider the user "very close". Adjust to taste (0.45 = ~45% of image height).
  final double _closeFaceHeightRatioThreshold = 0.45;
  // Require sustained close proximity to avoid flicker (ms)
  final int _closeSustainedMs = 1200;
  DateTime? _closeSince;
  bool _closeAlerted = false;

  @override
  void dispose() {
    _captureTimer?.cancel();
    _captureTimer = null;
    try {
      _faceDetector?.close();
    } catch (_) {}
    try {
      _controller?.dispose();
    } catch (_) {}
    _stopFatigueTimer();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
  }

  Future<void> _ensureInitialized() async {
    if (_controller != null && _controller!.value.isInitialized) return;

    if (!kIsWeb) {
      final status = await Permission.camera.request();
      if (!status.isGranted) return;
    }

    final cams = await availableCameras();
    final cam = cams.firstWhere(
      (c) => c.lensDirection == CameraLensDirection.front,
      orElse: () => cams.first,
    );
    _controller = CameraController(
      cam,
      ResolutionPreset.medium,
      enableAudio: false,
    );
    await _controller!.initialize();

    if (!kIsWeb) {
      _faceDetector = FaceDetector(
        options: FaceDetectorOptions(
          enableContours: true,
          enableLandmarks: true,
          enableClassification: true,
          performanceMode: FaceDetectorMode.fast,
        ),
      );
    } else {
      _faceDetector = null;
    }
  }

  Future<void> _startStream() async {
    if (_streaming) return;
    try {
      await _ensureInitialized();
    } catch (e) {
      debugPrint('Camera init failed: $e');
      return;
    }
    _streaming = true;
    _captureTimer?.cancel();
    _captureTimer = Timer.periodic(Duration(milliseconds: _captureIntervalMs), (
      _,
    ) async {
      if (!_streaming) return;
      if (_isDetecting) return;
      await _captureAndDetect();
    });
    _startFatigueTimer();
    // show fatigue panel once streaming starts
    _showFatiguePanel = true;
    debugPrint('MY_UI: _startStream -> _showFatiguePanel=$_showFatiguePanel');
    // schedule the 20-20-20 hint to appear after 10 seconds (one-shot),
    // then the periodic timer will continue showing it every 30s.
    _rule202020InitialTimer?.cancel();
    _rule202020InitialTimer = Timer(const Duration(seconds: 10), () {
      if (!_streaming) return;
      _show202020Hint = true;
      debugPrint(
        'MY_UI: initial 20-20-20 timer fired -> _show202020Hint=$_show202020Hint',
      );
      _rule202020HideTimer?.cancel();
      _rule202020HideTimer = Timer(const Duration(seconds: 4), () {
        _show202020Hint = false;
        debugPrint(
          'MY_UI: initial 20-20-20 hide -> _show202020Hint=$_show202020Hint',
        );
        if (mounted) setState(() {});
      });
      if (mounted) setState(() {});
    });
    _start202020Timer();
    if (mounted) setState(() {});
  }

  Future<void> _stopStream() async {
    _streaming = false;
    _captureTimer?.cancel();
    _captureTimer = null;
    _stopFatigueTimer();
    // close any open tilt period when stopping
    final now = DateTime.now();
    for (var i = _tiltPeriods.length - 1; i >= 0; --i) {
      if (_tiltPeriods[i]['end'] == null) {
        _tiltPeriods[i]['end'] = now;
      }
    }
    _rule202020InitialTimer?.cancel();
    _rule202020InitialTimer = null;
    _stop202020Timer();
    _showFatiguePanel = false;
    if (mounted) setState(() {});
  }

  void _start202020Timer() {
    _rule202020PeriodicTimer?.cancel();
    // show hint every 30 seconds
    _rule202020PeriodicTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!_streaming) return;
      _show202020Hint = true;
      debugPrint(
        'MY_UI: periodic 20-20-20 timer fired -> _show202020Hint=$_show202020Hint',
      );
      // hide after 4 seconds
      _rule202020HideTimer?.cancel();
      _rule202020HideTimer = Timer(const Duration(seconds: 4), () {
        _show202020Hint = false;
        debugPrint(
          'MY_UI: periodic 20-20-20 hide -> _show202020Hint=$_show202020Hint',
        );
        if (mounted) setState(() {});
      });
      if (mounted) setState(() {});
    });
  }

  void _stop202020Timer() {
    _rule202020PeriodicTimer?.cancel();
    _rule202020PeriodicTimer = null;
    _rule202020HideTimer?.cancel();
    _rule202020HideTimer = null;
    _show202020Hint = false;
  }

  void _startFatigueTimer() {
    _fatigueTimer?.cancel();
    _fatigueTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _computeFatigueIndex();
    });
  }

  void _stopFatigueTimer() {
    _fatigueTimer?.cancel();
    _fatigueTimer = null;
  }

  Future<void> _captureAndDetect() async {
    if (_controller == null || !_controller!.value.isInitialized) return;
    _isDetecting = true;
    try {
      final file = await _controller!.takePicture();
      _frames++;
      final bytes = await file.readAsBytes();
      _lastImageSize = await _decodeImageSize(bytes);

      if (_faceDetector == null) return; // ML Kit not available on web
      final input = InputImage.fromFilePath(file.path);
      final faces = await _faceDetector!.processImage(input);
      debugPrint(
        'MY_DEBUG_FACE: faces=${faces.length} frames=$_frames streaming=$_streaming isDetecting=$_isDetecting',
      );
      if (faces.isNotEmpty) {
        _processFace(faces.first);
      } else {
        debugPrint('MY_DEBUG_FACE: no face detected at frame=$_frames');
      }
    } catch (e) {
      debugPrint('capture error: $e');
    } finally {
      _isDetecting = false;
      if (mounted) setState(() {});
    }
  }

  Future<Size?> _decodeImageSize(Uint8List bytes) async {
    try {
      final c = Completer<ui.Image>();
      ui.decodeImageFromList(bytes, (img) => c.complete(img));
      final img = await c.future;
      return Size(img.width.toDouble(), img.height.toDouble());
    } catch (_) {
      return null;
    }
  }

  void _processFace(Face f) {
    // Verbose per-frame diagnostics for debugging no-blink detection
    final leftLm = f.landmarks[FaceLandmarkType.leftEye];
    final rightLm = f.landmarks[FaceLandmarkType.rightEye];

    if (leftLm != null && _lastImageSize != null && _previewSize != null) {
      _leftEyePreview = _mapToPreview(
        Offset(leftLm.position.x.toDouble(), leftLm.position.y.toDouble()),
      );
    } else {
      _leftEyePreview = null;
    }
    if (rightLm != null && _lastImageSize != null && _previewSize != null) {
      _rightEyePreview = _mapToPreview(
        Offset(rightLm.position.x.toDouble(), rightLm.position.y.toDouble()),
      );
    } else {
      _rightEyePreview = null;
    }

    final lop = f.leftEyeOpenProbability;
    final rop = f.rightEyeOpenProbability;
    debugPrint(
      'MY_DEBUG_FACE: probs lop=${lop?.toStringAsFixed(3)} rop=${rop?.toStringAsFixed(3)}',
    );
    bool? closed;
    if (lop != null && rop != null) {
      closed = ((lop + rop) / 2.0) < _eyeClosedThreshold;
    } else if (lop != null)
      closed = lop < _eyeClosedThreshold;
    else if (rop != null)
      closed = rop < _eyeClosedThreshold;
    debugPrint(
      'MY_DEBUG_FACE: closed=$closed (threshold=$_eyeClosedThreshold)',
    );

    // Contour-based diagnostics and fallback (helps when probabilities are unreliable)
    double? leftContourRatio;
    double? rightContourRatio;
    final leftContour = f.contours[FaceContourType.leftEye];
    final rightContour = f.contours[FaceContourType.rightEye];
    if (leftContour != null && leftContour.points.isNotEmpty) {
      final ys = leftContour.points.map((p) => p.y.toDouble()).toList();
      final xs = leftContour.points.map((p) => p.x.toDouble()).toList();
      final minY = ys.reduce(math.min);
      final maxY = ys.reduce(math.max);
      final minX = xs.reduce(math.min);
      final maxX = xs.reduce(math.max);
      final h = maxY - minY;
      final w = maxX - minX;
      leftContourRatio = w > 0 ? h / w : 0.0;
      debugPrint(
        'MY_DEBUG_FACE: leftContour h=${h.toStringAsFixed(1)} w=${w.toStringAsFixed(1)} ratio=${leftContourRatio.toStringAsFixed(3)}',
      );
    }
    if (rightContour != null && rightContour.points.isNotEmpty) {
      final ys = rightContour.points.map((p) => p.y.toDouble()).toList();
      final xs = rightContour.points.map((p) => p.x.toDouble()).toList();
      final minY = ys.reduce(math.min);
      final maxY = ys.reduce(math.max);
      final minX = xs.reduce(math.min);
      final maxX = xs.reduce(math.max);
      final h = maxY - minY;
      final w = maxX - minX;
      rightContourRatio = w > 0 ? h / w : 0.0;
      debugPrint(
        'MY_DEBUG_FACE: rightContour h=${h.toStringAsFixed(1)} w=${w.toStringAsFixed(1)} ratio=${rightContourRatio.toStringAsFixed(3)}',
      );
    }

    // If probabilities say 'very open' but contour ratios indicate very small vertical span (eyes closed), override.
    if (closed == false && lop != null && rop != null) {
      if (lop >= 0.9 && rop >= 0.9) {
        const contourClosedRatioThreshold = 0.16;
        if ((leftContourRatio != null &&
                leftContourRatio < contourClosedRatioThreshold) &&
            (rightContourRatio != null &&
                rightContourRatio < contourClosedRatioThreshold)) {
          closed = true;
          debugPrint(
            'MY_DEBUG_FACE: contour override -> treating as CLOSED (low contour ratios)',
          );
        }
      }
    }

    final now = DateTime.now();

    // Detect sustained very-high-open probability for a continuous duration
    final lopVal = lop ?? -1.0;
    final ropVal = rop ?? -1.0;
    final isVeryOpen =
        lopVal >= _eyeVeryOpenThreshold && ropVal >= _eyeVeryOpenThreshold;
    if (isVeryOpen) {
      if (_eyesOpenSince == null) {
        _eyesOpenSince = now;
      } else {
        final openDur = now.difference(_eyesOpenSince!).inMilliseconds;
        if (!_eyesVeryOpenAlerted && openDur >= _eyeVeryOpenDurationMs) {
          _eyesVeryOpenAlerted = true;
          debugPrint(
            'MY_DEBUG_FACE: sustained VERY-OPEN detected openDur=${openDur}ms -> triggering alarm',
          );
          try {
            HapticFeedback.vibrate();
          } catch (_) {}
          // recording disabled: very-open sustained event not saved
          if (!_noBlinkAlarmActive) _startNoBlinkAlarm();
        }
      }
    } else {
      // Reset sustained-open tracking
      _eyesOpenSince = null;
      _eyesVeryOpenAlerted = false;
    }

    // --- Proximity detection: check face bounding box size relative to image height
    final bbox = f.boundingBox;
    if (_lastImageSize != null) {
      final faceH = bbox.height;
      final imgH = _lastImageSize!.height;
      final closeRatio = imgH > 0 ? faceH / imgH : 0.0;
      debugPrint(
        'MY_DEBUG_FACE: proximity closeRatio=${closeRatio.toStringAsFixed(3)} threshold=$_closeFaceHeightRatioThreshold',
      );
      if (closeRatio >= _closeFaceHeightRatioThreshold) {
        if (_closeSince == null) {
          _closeSince = now;
        } else {
          final dur = now.difference(_closeSince!).inMilliseconds;
          if (!_closeAlerted && dur >= _closeSustainedMs) {
            _closeAlerted = true;
            debugPrint(
              'MY_DEBUG_FACE: sustained CLOSE detected dur=${dur}ms -> alert',
            );
            try {
              HapticFeedback.vibrate();
            } catch (_) {}
            // recording disabled: too-close event not saved
            // Try a short audible cue (fire-and-forget) using system sound
            try {
              SystemSound.play(SystemSoundType.alert);
            } catch (_) {}
          }
        }
      } else {
        _closeSince = null;
        _closeAlerted = false;
      }
    }

    final lastBlinkSinceMs = _lastBlinkTime == null
        ? null
        : now.difference(_lastBlinkTime!).inMilliseconds;
    debugPrint(
      'MY_DEBUG_FACE: lastBlinkTime=${_lastBlinkTime?.toIso8601String()} lastBlinkSinceMs=$lastBlinkSinceMs',
    );
    if (closed == true) {
      if (!_eyesClosed) {
        _eyesClosed = true;
        _eyesClosedSince = now;
      }
    } else if (closed == false) {
      if (_eyesClosed && _eyesClosedSince != null) {
        final dur = now.difference(_eyesClosedSince!).inMilliseconds;
        // recording disabled: blink event not saved
        // record blink time for fatigue index
        _blinkTimes.add(now);
        _lastBlinkTime = now;
        debugPrint(
          'MY_DEBUG_FACE: blink recorded at frame=$_frames dur=${dur}ms lastBlinkTime=$_lastBlinkTime',
        );
        _noBlinkAlerted = false;
      }
      _eyesClosed = false;
      _eyesClosedSince = null;
      // stop audible alarm if it was active
      if (_noBlinkAlarmActive) _stopNoBlinkAlarm();
    }

    final roll = f.headEulerAngleZ;
    final pitch = f.headEulerAngleX;
    bool tilted = false;
    if (roll != null && roll.abs() >= _headTiltAngleThresholdDeg) tilted = true;
    if (pitch != null && pitch.abs() >= _headTiltAngleThresholdDeg) {
      tilted = true;
    }
    if (tilted) {
      if (_headTiltSince == null) {
        _headTiltSince = now;
        // start a tilt period for fatigue tracking
        _tiltPeriods.add({'start': now, 'end': null});
      } else {
        final dur = now.difference(_headTiltSince!).inMilliseconds;
        if (!_headTiltAlerted && dur >= _headTiltSustainedMs) {
          _headTiltAlerted = true;
          try {
            HapticFeedback.vibrate();
          } catch (_) {}
          // recording disabled: head tilt event not saved
        }
      }
    } else {
      if (_headTiltSince != null) {
        // close last tilt period
        for (var i = _tiltPeriods.length - 1; i >= 0; --i) {
          if (_tiltPeriods[i]['end'] == null) {
            _tiltPeriods[i]['end'] = now;
            break;
          }
        }
      }
      _headTiltSince = null;
      _headTiltAlerted = false;
    }

    bool shouldNoBlink = false;
    if (_lastBlinkTime != null) {
      final since = now.difference(_lastBlinkTime!).inMilliseconds;
      if (since >= _noBlinkThresholdMs && !_noBlinkAlerted) {
        shouldNoBlink = true;
      }
    } else if (_frames * _captureIntervalMs >= _noBlinkThresholdMs &&
        !_noBlinkAlerted) {
      shouldNoBlink = true;
    }
    if (shouldNoBlink) {
      _noBlinkAlerted = true;
      debugPrint(
        'MY_DEBUG_FACE: shouldNoBlink triggered frames=$_frames lastBlinkTime=$_lastBlinkTime',
      );
      try {
        HapticFeedback.vibrate();
      } catch (_) {}
      // recording disabled: no-blink event not saved
      // start audible periodic alarm
      if (!_noBlinkAlarmActive) _startNoBlinkAlarm();
    }
  }

  // Start a repeating audible alarm while the no-blink condition remains.
  Future<void> _startNoBlinkAlarm() async {
    _noBlinkAlarmActive = true;
    debugPrint('MY_DEBUG_FACE: _startNoBlinkAlarm() called');
    try {
      SystemSound.play(SystemSoundType.alert);
    } catch (_) {
      debugPrint('MY_DEBUG_FACE: SystemSound.play threw');
    }
    // Audible fallback: play system alert (some devices may ignore)
    try {
      SystemSound.play(SystemSoundType.alert);
    } catch (_) {}

    _noBlinkAlarmTimer?.cancel();
    _noBlinkAlarmTimer = Timer.periodic(
      Duration(milliseconds: _noBlinkAlarmIntervalMs),
      (_) {
        if (!_noBlinkAlarmActive) return;
        try {
          SystemSound.play(SystemSoundType.alert);
        } catch (_) {}
      },
    );
    if (mounted) setState(() {});
  }

  Future<void> _stopNoBlinkAlarm() async {
    debugPrint('MY_DEBUG_FACE: _stopNoBlinkAlarm() called');
    _noBlinkAlarmActive = false;
    _noBlinkAlarmTimer?.cancel();
    _noBlinkAlarmTimer = null;
    _noBlinkAlerted = false;
    // stop audio: nothing to stop (we used system sounds)
    if (mounted) setState(() {});
  }

  Offset _mapToPreview(Offset imgPt) {
    final wImg = _lastImageSize!.width;
    final hImg = _lastImageSize!.height;
    final wDst = _previewSize!.width;
    final hDst = _previewSize!.height;
    double x = (imgPt.dx / wImg) * wDst;
    double y = (imgPt.dy / hImg) * hDst;
    if (_controller?.description.lensDirection == CameraLensDirection.front) {
      x = wDst - x;
    }
    return Offset(x, y);
  }

  void _computeFatigueIndex() {
    final now = DateTime.now();
    final windowStart = now.subtract(Duration(milliseconds: _fatigueWindowMs));

    // Clean old blink times
    _blinkTimes.removeWhere((t) => t.isBefore(windowStart));
    final blinkCount = _blinkTimes.length;
    final windowMinutes = _fatigueWindowMs / 60000.0;
    final blinkRatePerMin = windowMinutes > 0
        ? blinkCount / windowMinutes
        : 0.0;
    _blinkRatePerMin = blinkRatePerMin;

    // Blink component: expected normal ~15 blinks/min. Lower rate -> higher fatigue.
    const expectedBlinkRate = 15.0;
    final blinkRatio = (blinkRatePerMin / expectedBlinkRate).clamp(0.0, 1.0);
    final blinkComponent = (1.0 - blinkRatio) * 100.0; // 0..100

    // Tilt component: sum tilt durations overlapping the window
    int tiltMs = 0;
    for (final p in _tiltPeriods) {
      final s = p['start'];
      final e = p['end'] ?? now;
      if (s == null) continue;
      final overlapStart = s.isBefore(windowStart) ? windowStart : s;
      final overlapEnd = e.isAfter(now) ? now : e;
      final diff = overlapEnd.difference(overlapStart).inMilliseconds;
      if (diff > 0) tiltMs += diff;
    }
    final tiltProportion = (_fatigueWindowMs > 0)
        ? (tiltMs / _fatigueWindowMs)
        : 0.0;
    _tiltProportion = tiltProportion;
    // Map proportion to 0..100, where 50% tilt -> 100
    final tiltComponent = (tiltProportion * 200.0).clamp(0.0, 100.0);

    // Weighted combination
    const blinkWeight = 0.6;
    const tiltWeight = 0.4;
    final index = (blinkComponent * blinkWeight) + (tiltComponent * tiltWeight);

    _fatigueBlinkComponent = blinkComponent;
    _fatigueTiltComponent = tiltComponent;
    _fatigueIndex = index.clamp(0.0, 100.0);
    // Alert logic: show visual notification when index crosses threshold
    // Improved alert logic: require sustained high index and add hysteresis
    if (_fatigueIndex >= _fatigueAlertThreshold) {
      _fatigueAlertCounter++;
      if (_fatigueAlertCounter >= _fatigueAlertConsecutiveNeeded &&
          !_fatigueAlerted) {
        _fatigueAlerted = true;
        try {
          HapticFeedback.vibrate();
        } catch (_) {}
        // recording disabled: fatigue alert not saved
      }
    } else if (_fatigueIndex <
        (_fatigueAlertThreshold - _fatigueAlertHysteresis)) {
      // clear alert and reset counter only when index drops sufficiently below threshold
      _fatigueAlertCounter = 0;
      if (_fatigueAlerted) _fatigueAlerted = false;
    } else {
      // between threshold and hysteresis - reset counter but keep current alert state
      _fatigueAlertCounter = 0;
    }
    if (mounted) setState(() {});
  }

  // Exporting/share of measurements disabled per user request.

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Eye Tracking'),
        actions: [
          IconButton(
            tooltip: 'Test alarm',
            icon: const Icon(Icons.volume_up),
            onPressed: () {
              if (!_noBlinkAlarmActive) {
                debugPrint('MY_DEBUG_FACE: AppBar manual alarm TEST -> start');
                _startNoBlinkAlarm();
              } else {
                debugPrint('MY_DEBUG_FACE: AppBar manual alarm TEST -> stop');
                _stopNoBlinkAlarm();
              }
            },
          ),
        ],
      ),
      body: _controller == null || !_controller!.value.isInitialized
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ElevatedButton(
                    onPressed: _startStream,
                    child: const Text('Iniciar'),
                  ),
                  const SizedBox(height: 12),
                  ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute(
                          builder: (_) => const ConcentrationPage(),
                        ),
                      );
                    },
                    child: const Text('Ejercicio de Concentración'),
                  ),
                ],
              ),
            )
          : LayoutBuilder(
              builder: (context, bc) {
                final s = Size(bc.maxWidth, bc.maxHeight);
                if (_previewSize == null || _previewSize != s) _previewSize = s;
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    CameraPreview(_controller!),
                    // Persistent alarm test button overlay (top-right) so it's always reachable
                    Positioned(
                      top: 24,
                      right: 12,
                      child: FloatingActionButton(
                        heroTag: 'fab_overlay_test',
                        onPressed: () {
                          if (!_noBlinkAlarmActive) {
                            debugPrint(
                              'MY_DEBUG_FACE: Overlay manual alarm TEST -> start',
                            );
                            _startNoBlinkAlarm();
                          } else {
                            debugPrint(
                              'MY_DEBUG_FACE: Overlay manual alarm TEST -> stop',
                            );
                            _stopNoBlinkAlarm();
                          }
                        },
                        mini: true,
                        backgroundColor: _noBlinkAlarmActive
                            ? Colors.orange
                            : Colors.white70,
                        child: const Icon(
                          Icons.volume_up,
                          color: Colors.black87,
                        ),
                      ),
                    ),
                    if (_leftEyePreview != null)
                      Positioned(
                        left: _leftEyePreview!.dx - 8,
                        top: _leftEyePreview!.dy - 8,
                        child: _dot(Colors.green),
                      ),
                    if (_rightEyePreview != null)
                      Positioned(
                        left: _rightEyePreview!.dx - 8,
                        top: _rightEyePreview!.dy - 8,
                        child: _dot(Colors.blue),
                      ),
                    if (_headTiltAlerted)
                      Positioned(
                        left: 16,
                        right: 16,
                        top: 16,
                        child: _banner(
                          'Alerta: inclinación de cabeza',
                          Colors.redAccent,
                        ),
                      ),
                    if (_closeAlerted)
                      Positioned(
                        left: 16,
                        right: 16,
                        top: 72,
                        child: _banner(
                          'Alerta: muy cerca del dispositivo',
                          Colors.purpleAccent,
                        ),
                      ),
                    if (_noBlinkAlerted)
                      Align(
                        alignment: const Alignment(0, -0.15),
                        child: _banner(
                          'Alerta: no se han detectado parpadeos',
                          Colors.deepOrangeAccent,
                          showIcon: false, // icon hidden per user request
                        ),
                      ),
                    if (_show202020Hint)
                      Positioned(
                        left: 0,
                        right: 0,
                        top: 110,
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.black87,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: const Text(
                              'Recuerda la regla 20-20-20: cada 20 minutos mira a 20 pies durante 20 segundos',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ),
                        ),
                      ),
                    if (_fatigueAlerted)
                      Align(
                        alignment: const Alignment(0, 0.25),
                        child: _banner('Toma un descanso', Colors.redAccent),
                      ),
                    Positioned(
                      left: 12,
                      top: 12,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Streaming: ${_streaming ? 'ON' : 'OFF'}',
                            style: const TextStyle(color: Colors.white),
                          ),
                          Text(
                            'Frames: $_frames',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ],
                      ),
                    ),
                    // Fatigue index card (top-right) - show while streaming or when alerting
                    if (_streaming || _fatigueAlerted)
                      Positioned(
                        right: 12,
                        top: 12,
                        child: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              Text(
                                'Fatiga: ${_fatigueIndex.toStringAsFixed(0)}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'Parpadeo (bpm): ${_blinkRatePerMin.toStringAsFixed(1)}',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                              Text(
                                'Inclinación (%): ${(100.0 * _tiltProportion).toStringAsFixed(0)}',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 12,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'Parp comp: ${_fatigueBlinkComponent.toStringAsFixed(0)} | Tilt comp: ${_fatigueTiltComponent.toStringAsFixed(0)}',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
      floatingActionButton: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          FloatingActionButton(
            onPressed: () async {
              if (_streaming) {
                await _stopStream();
              } else {
                await _startStream();
              }
            },
            heroTag: 'fab_start',
            child: Icon(_streaming ? Icons.pause : Icons.play_arrow),
          ),
          const SizedBox(width: 8),
          FloatingActionButton(
            onPressed: () {
              setState(() => _measuring = !_measuring);
            },
            heroTag: 'fab_measure',
            backgroundColor: _measuring ? Colors.red : null,
            child: Icon(_measuring ? Icons.stop : Icons.fiber_manual_record),
          ),
          const SizedBox(width: 8),
          // Manual test button for the audible/vibrate alarm
          FloatingActionButton(
            onPressed: () {
              if (!_noBlinkAlarmActive) {
                debugPrint('MY_DEBUG_FACE: manual alarm TEST -> start');
                _startNoBlinkAlarm();
              } else {
                debugPrint('MY_DEBUG_FACE: manual alarm TEST -> stop');
                _stopNoBlinkAlarm();
              }
            },
            heroTag: 'fab_test_alarm',
            backgroundColor: _noBlinkAlarmActive ? Colors.orange : null,
            tooltip: 'Test alarm',
            child: const Icon(Icons.volume_up),
          ),
          // export/share button removed
        ],
      ),
    );
  }

  Widget _dot(Color c) => Container(
    width: 16,
    height: 16,
    decoration: BoxDecoration(
      color: c.withOpacity(0.9),
      shape: BoxShape.circle,
      border: Border.all(color: Colors.white),
    ),
  );
  // Banner helper: can optionally hide the leading icon (useful for no-blink)
  Widget _banner(String t, Color c, {bool showIcon = true}) => Container(
    padding: const EdgeInsets.all(10),
    margin: const EdgeInsets.symmetric(horizontal: 8),
    decoration: BoxDecoration(
      color: c.withOpacity(0.95),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showIcon) ...[
          const Icon(Icons.warning, color: Colors.white),
          const SizedBox(width: 8),
        ],
        Flexible(
          child: Text(t, style: const TextStyle(color: Colors.white)),
        ),
      ],
    ),
  );
}
