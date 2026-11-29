import 'dart:async';
import 'dart:convert';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import 'capture_file_cleanup_stub.dart'
    if (dart.library.io) 'capture_file_cleanup_io.dart';

const _configuredBrainUrl = String.fromEnvironment('BRAIN_URL');
const _ink = Color(0xFF101713);
const _panel = Color(0xE61A261F);
const _maxUploadWidth = 512;
const _liveAnalysisInterval = Duration(milliseconds: 175);
const _detectionRequestTimeout = Duration(seconds: 30);
const _boxSmoothing = 0.7;

String get _defaultBrainUrl {
  if (_configuredBrainUrl.isNotEmpty) return _configuredBrainUrl;
  if (kIsWeb) return Uri.base.origin;
  return 'http://127.0.0.1:5000';
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb) {
    await SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
    ]);
  }
  runApp(const WasteApp());
}

class WasteApp extends StatelessWidget {
  const WasteApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'BinThere',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: _ink,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF71D49A),
        brightness: Brightness.dark,
      ),
      useMaterial3: true,
    ),
    home: const LiveCameraPage(),
  );
}

class WasteDetection {
  const WasteDetection({
    required this.bin,
    required this.className,
    required this.confidence,
    required this.box,
  });

  final String bin;
  final String className;
  final double confidence;
  final List<double> box;

  static WasteDetection? fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final bin = value['bin'];
    final label = value['label'];
    final type = value['type'];
    final confidence = value['conf'];
    final box = value['box'];
    if (bin is! String ||
        label is! String ||
        confidence is! num ||
        box is! List ||
        box.length != 4 ||
        box.any((coordinate) => coordinate is! num)) {
      return null;
    }
    return WasteDetection(
      bin: bin,
      className: type is String ? type : label,
      confidence: confidence.toDouble(),
      box: box.map((coordinate) => (coordinate as num).toDouble()).toList(),
    );
  }
}

class WasteScan {
  const WasteScan({
    required this.detections,
    required this.frameWidth,
    required this.frameHeight,
  });

  final List<WasteDetection> detections;
  final int frameWidth;
  final int frameHeight;

  factory WasteScan.fromJson(Map<String, dynamic> json) => WasteScan(
    detections: (json['detections'] as List? ?? const [])
        .map(WasteDetection.fromJson)
        .whereType<WasteDetection>()
        .toList(growable: false),
    frameWidth: (json['width'] as num?)?.toInt() ?? 0,
    frameHeight: (json['height'] as num?)?.toInt() ?? 0,
  );
}

class LiveCameraPage extends StatefulWidget {
  const LiveCameraPage({super.key});

  @override
  State<LiveCameraPage> createState() => _LiveCameraPageState();
}

class _LiveCameraPageState extends State<LiveCameraPage> {
  CameraController? _controller;
  List<CameraDescription> _cameras = const [];
  WasteScan? _scan;
  String _brainUrl = _defaultBrainUrl;
  String? _cameraError;
  String? _serverError;
  Map<String, dynamic>? _arduinoStatus;
  Timer? _arduinoStatusTimer;
  bool _loadingArduinoStatus = false;
  bool _hasArduinoStatus = false;
  String? _lastArduinoAction;
  String? _lastArduinoError;
  bool _lastArduinoConnected = false;
  bool _paused = false;
  bool _analyzing = false;
  int _cameraIndex = 0;
  DateTime _lastStreamUpload = DateTime.fromMillisecondsSinceEpoch(0);

  WasteScan _smoothScan(WasteScan next) {
    final previous = _scan;
    if (previous == null ||
        previous.frameWidth != next.frameWidth ||
        previous.frameHeight != next.frameHeight ||
        previous.detections.isEmpty ||
        next.detections.isEmpty) {
      return next;
    }

    final usedPrevious = <int>{};
    final detections = next.detections
        .map((detection) {
          var bestIndex = -1;
          var bestOverlap = 0.15;
          for (var index = 0; index < previous.detections.length; index++) {
            if (usedPrevious.contains(index) ||
                previous.detections[index].className != detection.className) {
              continue;
            }
            final overlap = _boxIoU(
              previous.detections[index].box,
              detection.box,
            );
            if (overlap > bestOverlap) {
              bestOverlap = overlap;
              bestIndex = index;
            }
          }
          if (bestIndex < 0) return detection;

          usedPrevious.add(bestIndex);
          final oldBox = previous.detections[bestIndex].box;
          final box = List<double>.generate(
            4,
            (index) =>
                oldBox[index] * (1 - _boxSmoothing) +
                detection.box[index] * _boxSmoothing,
            growable: false,
          );
          return WasteDetection(
            bin: detection.bin,
            className: detection.className,
            confidence: detection.confidence,
            box: box,
          );
        })
        .toList(growable: false);

    return WasteScan(
      detections: detections,
      frameWidth: next.frameWidth,
      frameHeight: next.frameHeight,
    );
  }

  double _boxIoU(List<double> a, List<double> b) {
    final left = a[0] > b[0] ? a[0] : b[0];
    final top = a[1] > b[1] ? a[1] : b[1];
    final right = a[2] < b[2] ? a[2] : b[2];
    final bottom = a[3] < b[3] ? a[3] : b[3];
    final intersection =
        (right - left).clamp(0.0, double.infinity) *
        (bottom - top).clamp(0.0, double.infinity);
    final areaA = (a[2] - a[0]) * (a[3] - a[1]);
    final areaB = (b[2] - b[0]) * (b[3] - b[1]);
    final union = areaA + areaB - intersection;
    return union > 0 ? intersection / union : 0;
  }

  static const BoxFit _cameraFit = BoxFit.contain;

  bool _isUltraWideBackCamera(CameraDescription camera) {
    if (camera.lensDirection != CameraLensDirection.back) return false;
    final name = camera.name.toLowerCase().replaceAll('_', ' ');
    return camera.lensType == CameraLensType.ultraWide ||
        name.contains('ultra wide') ||
        name.contains('ultrawide') ||
        name.contains('0.5x') ||
        name.contains('0.5×');
  }

  @override
  void initState() {
    super.initState();
    unawaited(_refreshArduinoStatus());
    _arduinoStatusTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_refreshArduinoStatus()),
    );
    unawaited(_initializeCamera());
  }

  Future<void> _refreshArduinoStatus() async {
    if (_loadingArduinoStatus) return;
    _loadingArduinoStatus = true;
    try {
      final baseUrl = _brainUrl.replaceFirst(RegExp(r'/+$'), '');
      final response = await http
          .get(Uri.parse('$baseUrl/api/arduino/status'))
          .timeout(const Duration(seconds: 4));
      if (response.statusCode != 200) {
        throw Exception('Status returned HTTP ${response.statusCode}.');
      }
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid Arduino status response.');
      }
      if (!mounted) return;

      final connected = decoded['connected'] == true;
      final action = decoded['last_action'] as String?;
      final error = decoded['last_error'] as String?;
      final notification = !_hasArduinoStatus
          ? null
          : action != null && action != _lastArduinoAction
          ? 'Arduino acknowledged $action'
          : error != null && error.isNotEmpty && error != _lastArduinoError
          ? 'Arduino signal error: $error'
          : connected && !_lastArduinoConnected
          ? 'Arduino signal connected'
          : null;

      setState(() {
        _arduinoStatus = decoded;
        _hasArduinoStatus = true;
        _lastArduinoAction = action;
        _lastArduinoError = error;
        _lastArduinoConnected = connected;
      });
      if (notification != null) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(notification),
              behavior: SnackBarBehavior.floating,
              duration: const Duration(seconds: 3),
            ),
          );
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _arduinoStatus = {
            'connected': false,
            'last_error': 'Status unavailable: $error',
            'bins': const <String, dynamic>{},
          },
        );
      }
    } finally {
      _loadingArduinoStatus = false;
    }
  }

  Future<void> _initializeCamera() async {
    try {
      _cameras = await availableCameras().timeout(const Duration(seconds: 12));
      if (_cameras.isEmpty) {
        _setCameraError('No camera was found. Connect a camera and try again.');
        return;
      }
      if (!mounted) return;
      final ultraWideIndex = _cameras.indexWhere(_isUltraWideBackCamera);
      final preferredIndex = _cameras.indexWhere(
        (camera) => camera.lensDirection == CameraLensDirection.back,
      );
      final cameraIndex = ultraWideIndex >= 0
          ? ultraWideIndex
          : (preferredIndex < 0 ? 0 : preferredIndex);
      await _startCamera(cameraIndex);
    } on CameraException catch (error) {
      _setCameraError(_cameraMessage(error));
    } on MissingPluginException {
      _setCameraError(
        'Camera support is not installed for this target. Run flutter pub get, then rebuild the app.',
      );
    } on TimeoutException {
      _setCameraError(
        'Camera discovery timed out. Check that the camera is connected.',
      );
    } catch (error) {
      _setCameraError('Could not find a camera: $error');
    }
  }

  Future<void> _startCamera(int index) async {
    final controller = CameraController(
      _cameras[index],
      // Medium reduces capture and upload latency; detector input is 512 px.
      ResolutionPreset.medium,
      enableAudio: false,
    );
    if (!mounted) {
      await controller.dispose();
      return;
    }
    setState(() {
      _cameraIndex = index;
      _controller = controller;
      _cameraError = null;
      _scan = null;
    });
    try {
      await controller.initialize().timeout(const Duration(seconds: 20));
      if (!mounted || !identical(_controller, controller)) return;
      // Use the widest zoom the active lens/browser exposes. On iPhones that
      // report the ultra-wide lens, it is selected above; web browsers may
      // instead expose a zoom range that can start below 1x.
      try {
        final minZoom = await controller.getMinZoomLevel();
        if (minZoom < 1.0) await controller.setZoomLevel(minZoom);
      } on CameraException catch (error) {
        debugPrint('Could not set the camera to its widest zoom: $error');
      }
      if (!mounted || !identical(_controller, controller)) return;
      setState(() => _cameraError = null);
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
        await controller.startImageStream(
          (frame) => _onLinuxFrame(controller, frame),
        );
      } else {
        unawaited(_analyzeLoop(controller));
      }
    } on CameraException catch (error) {
      if (mounted && identical(_controller, controller)) {
        setState(() {
          _cameraError = _cameraMessage(error);
          _controller = null;
        });
      }
      await controller.dispose();
    } on TimeoutException {
      if (mounted && identical(_controller, controller)) {
        setState(() {
          _cameraError =
              'Camera startup timed out. Check camera access and try again.';
          _controller = null;
        });
      }
      await controller.dispose();
    } catch (error) {
      if (mounted && identical(_controller, controller)) {
        setState(() {
          _cameraError = 'Could not start the camera: $error';
          _controller = null;
        });
      }
      await controller.dispose();
    }
  }

  String _cameraMessage(CameraException error) {
    final message = error.description ?? error.code;
    if (message.toLowerCase().contains('permission') ||
        message.toLowerCase().contains('denied')) {
      return 'Camera access was denied. Allow camera access and restart the app.';
    }
    return 'Could not open the camera: $message';
  }

  void _setCameraError(String message) {
    if (mounted) setState(() => _cameraError = message);
  }

  Future<void> _switchCamera() async {
    if (_cameras.length < 2) return;
    final previous = _controller;
    setState(() {
      _controller = null;
      _scan = null;
    });
    await previous?.dispose();
    if (!mounted) return;
    await _startCamera((_cameraIndex + 1) % _cameras.length);
  }

  Future<void> _analyzeLoop(CameraController controller) async {
    while (mounted && identical(_controller, controller)) {
      if (_paused || !controller.value.isInitialized) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        continue;
      }

      final timer = Stopwatch()..start();
      XFile? photo;
      if (mounted) setState(() => _analyzing = true);
      try {
        photo = await controller.takePicture();
        final bytes = await photo.readAsBytes();
        await _requestDetection(controller, bytes);
      } catch (error) {
        if (mounted && identical(_controller, controller)) {
          setState(() => _serverError = 'Python detector unavailable: $error');
        }
      } finally {
        if (photo != null) unawaited(cleanupCapturedFile(photo.path));
        if (mounted) setState(() => _analyzing = false);
      }

      final remaining = _liveAnalysisInterval - timer.elapsed;
      if (remaining > Duration.zero) await Future<void>.delayed(remaining);
    }
  }

  void _onLinuxFrame(CameraController controller, CameraImage frame) {
    if (!mounted ||
        _paused ||
        _analyzing ||
        !identical(_controller, controller) ||
        DateTime.now().difference(_lastStreamUpload) < _liveAnalysisInterval) {
      return;
    }
    _lastStreamUpload = DateTime.now();
    setState(() => _analyzing = true);
    unawaited(_analyzeLinuxFrame(controller, frame));
  }

  Future<void> _analyzeLinuxFrame(
    CameraController controller,
    CameraImage frame,
  ) async {
    try {
      if (frame.format.group != ImageFormatGroup.bgra8888 ||
          frame.planes.length != 1) {
        throw StateError('Linux camera returned an unsupported frame format.');
      }
      final plane = frame.planes.first;
      final decoded = img.Image.fromBytes(
        width: frame.width,
        height: frame.height,
        bytes: plane.bytes.buffer,
        bytesOffset: plane.bytes.offsetInBytes,
        numChannels: 4,
        rowStride: plane.bytesPerRow,
        order: img.ChannelOrder.bgra,
      );
      final resized = frame.width > _maxUploadWidth
          ? img.copyResize(decoded, width: _maxUploadWidth)
          : decoded;
      final jpeg = Uint8List.fromList(img.encodeJpg(resized, quality: 68));
      await _requestDetection(controller, jpeg);
    } catch (error) {
      if (mounted && identical(_controller, controller)) {
        setState(() => _serverError = 'Live analysis failed: $error');
      }
    } finally {
      if (mounted) setState(() => _analyzing = false);
    }
  }

  Future<void> _requestDetection(
    CameraController controller,
    Uint8List bytes,
  ) async {
    final response = await http
        .post(
          Uri.parse('${_brainUrl.replaceFirst(RegExp(r'/+$'), '')}/predict'),
          headers: const {'Content-Type': 'image/jpeg'},
          body: bytes,
        )
        .timeout(_detectionRequestTimeout);
    if (response.statusCode != 200) {
      throw Exception('Python detector returned HTTP ${response.statusCode}.');
    }
    final data = jsonDecode(utf8.decode(response.bodyBytes));
    if (data is! Map<String, dynamic>) {
      throw const FormatException(
        'Python detector returned an invalid response.',
      );
    }
    if (mounted && identical(_controller, controller)) {
      setState(() {
        _scan = _smoothScan(WasteScan.fromJson(data));
        _serverError = null;
      });
    }
  }

  Future<void> _editServerUrl() async {
    final field = TextEditingController(text: _brainUrl);
    final url = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Python detector address'),
        content: TextField(
          controller: field,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            labelText: 'Server URL',
            hintText: 'http://192.168.1.10:5000',
          ),
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, field.text.trim()),
            child: const Text('Connect'),
          ),
        ],
      ),
    );
    field.dispose();
    if (url == null || url.trim().isEmpty || !mounted) return;

    final normalizedUrl = url.trim().replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(normalizedUrl);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        !const {'http', 'https'}.contains(uri.scheme)) {
      setState(
        () => _serverError =
            'Enter a server URL such as http://192.168.1.20:5000.',
      );
      return;
    }

    try {
      final response = await http
          .get(uri.replace(path: '/health', query: null, fragment: null))
          .timeout(const Duration(seconds: 5));
      if (response.statusCode != 200) {
        throw Exception('Server returned HTTP ${response.statusCode}.');
      }
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      if (body is! Map<String, dynamic> || body['status'] != 'ok') {
        throw const FormatException('This URL is not a waste detector API.');
      }
      if (!mounted) return;
      setState(() {
        _brainUrl = normalizedUrl;
        _scan = null;
        _serverError = null;
      });
      unawaited(_refreshArduinoStatus());
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Connected to Python API at ${uri.authority}')),
      );
    } catch (error) {
      if (!mounted) return;
      setState(
        () => _serverError = 'Could not connect to ${uri.authority}: $error',
      );
    }
  }

  @override
  void dispose() {
    _arduinoStatusTimer?.cancel();
    final controller = _controller;
    if (controller != null) unawaited(controller.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final ready = controller?.value.isInitialized == true;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (ready && controller != null)
            _cameraView(controller)
          else
            _cameraPlaceholder(),
          if (ready && _scan != null)
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _DetectionPainter(_scan!, fit: _cameraFit),
                ),
              ),
            ),
          const IgnorePointer(child: _ScreenShade()),
          SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 900),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight:
                          MediaQuery.sizeOf(context).height -
                          MediaQuery.paddingOf(context).vertical,
                    ),
                    child: IntrinsicHeight(
                      child: Column(
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(12, 8, 14, 8),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.recycling_rounded,
                                  color: Color(0xFF75D79C),
                                ),
                                const SizedBox(width: 9),
                                const Text(
                                  'BinThere',
                                  style: TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const Spacer(),
                                _ConnectionPill(
                                  connected:
                                      _serverError == null && _scan != null,
                                  analyzing: _analyzing,
                                ),
                                IconButton(
                                  onPressed: _editServerUrl,
                                  tooltip: 'Python server settings',
                                  icon: const Icon(
                                    Icons.settings_outlined,
                                    color: Colors.white,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Spacer(),
                          _ResultPanel(
                            scan: _scan,
                            error: _serverError,
                            analyzing: _analyzing,
                          ),
                          _ArduinoStatusPanel(status: _arduinoStatus),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                            child: Row(
                              children: [
                                Expanded(
                                  child: OutlinedButton.icon(
                                    onPressed: ready
                                        ? () =>
                                              setState(() => _paused = !_paused)
                                        : null,
                                    icon: Icon(
                                      _paused
                                          ? Icons.play_arrow_rounded
                                          : Icons.pause_rounded,
                                    ),
                                    label: Text(
                                      _paused ? 'Resume scan' : 'Pause scan',
                                    ),
                                    style: OutlinedButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 14,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 10),
                                IconButton.filledTonal(
                                  onPressed: _cameras.length > 1
                                      ? _switchCamera
                                      : null,
                                  tooltip: 'Switch camera or available lens',
                                  icon: const Icon(Icons.cameraswitch_rounded),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _cameraView(CameraController controller) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        final aspectRatio = controller.value.aspectRatio;
        final previewAspectRatio =
            MediaQuery.orientationOf(context) == Orientation.portrait
            ? 1 / aspectRatio
            : aspectRatio;
        final preview = SizedBox(
          width: size.width,
          height: size.width / previewAspectRatio,
          child: CameraPreview(controller),
        );
        return ClipRect(
          child: SizedBox.expand(
            child: FittedBox(
              fit: _cameraFit,
              alignment: Alignment.center,
              child: preview,
            ),
          ),
        );
      },
    );
  }

  Widget _cameraPlaceholder() => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_cameraError == null)
            const CircularProgressIndicator()
          else ...[
            const Icon(
              Icons.no_photography_outlined,
              size: 48,
              color: Colors.white70,
            ),
            const SizedBox(height: 14),
            Text(_cameraError!, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _initializeCamera,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Try again'),
            ),
          ],
        ],
      ),
    ),
  );
}

class _ScreenShade extends StatelessWidget {
  const _ScreenShade();

  @override
  Widget build(BuildContext context) => const DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Color(0x44000000),
          Colors.transparent,
          Colors.transparent,
          Color(0xD9000000),
        ],
        stops: [0, 0.2, 0.55, 1],
      ),
    ),
  );
}

class _ConnectionPill extends StatelessWidget {
  const _ConnectionPill({required this.connected, required this.analyzing});

  final bool connected;
  final bool analyzing;

  @override
  Widget build(BuildContext context) {
    final color = connected ? const Color(0xFF72E39B) : Colors.orangeAccent;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.circle, size: 8, color: color),
          const SizedBox(width: 6),
          Text(
            connected
                ? (analyzing ? 'ANALYZING' : 'PYTHON ONLINE')
                : 'CONNECTING',
            style: const TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.6,
            ),
          ),
        ],
      ),
    );
  }
}

class _ResultPanel extends StatelessWidget {
  const _ResultPanel({
    required this.scan,
    required this.error,
    required this.analyzing,
  });

  final WasteScan? scan;
  final String? error;
  final bool analyzing;

  @override
  Widget build(BuildContext context) {
    final top = scan != null && scan!.detections.isNotEmpty
        ? scan!.detections.first
        : null;
    final color = top == null ? Colors.white : _binColor(top.bin);
    final title = top == null
        ? (error != null
              ? 'Detector not connected'
              : scan == null
              ? 'Looking for waste…'
              : 'No waste item detected')
        : _binName(top.bin);
    final subtitle = top == null
        ? (error ??
              (scan == null
                  ? 'Flutter camera · Python analysis'
                  : 'Show a waste item to the camera.'))
        : '${top.className.replaceAll('_', ' ')} · ${(top.confidence * 100).round()}% confidence · ${scan!.detections.length} item(s)';
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(horizontal: 18),
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      decoration: BoxDecoration(
        color: _panel,
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: color,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  subtitle,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              ],
            ),
          ),
          if (analyzing)
            const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
        ],
      ),
    );
  }
}

class _ArduinoStatusPanel extends StatelessWidget {
  const _ArduinoStatusPanel({required this.status});

  final Map<String, dynamic>? status;

  @override
  Widget build(BuildContext context) {
    final connected = status?['connected'] == true;
    final color = connected ? const Color(0xFF72E39B) : Colors.orangeAccent;
    final error = status?['last_error'];
    final lastAction = status?['last_action'];
    final bins = status?['bins'];
    final binStatuses = bins is Map<String, dynamic> ? bins : const {};
    final confirmFrames = (status?['confirm_frames'] as num?)?.toInt() ?? 2;

    String binState(String name) {
      final value = binStatuses[name];
      if (value is! Map<String, dynamic>) return 'UNKNOWN';
      if (value['pending'] == true) return 'SENDING';
      if (value['latched'] == true) return 'LATCHED';
      final confirmations = (value['confirmations'] as num?)?.toInt() ?? 0;
      return confirmations > 0
          ? '$confirmations/$confirmFrames VERIFY'
          : 'READY';
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(18, 8, 18, 0),
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: _panel,
        border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.usb_rounded, size: 17, color: color),
              const SizedBox(width: 7),
              const Text(
                'Arduino signal',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              Text(
                status == null
                    ? 'CHECKING'
                    : connected
                    ? 'CONNECTED'
                    : 'NO SIGNAL',
                style: TextStyle(
                  color: status == null ? Colors.white70 : color,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.6,
                ),
              ),
            ],
          ),
          if (lastAction is String || error is String) ...[
            const SizedBox(height: 5),
            Text(
              error is String && error.isNotEmpty
                  ? error
                  : 'Last signal: $lastAction',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: error is String && error.isNotEmpty
                    ? Colors.orangeAccent
                    : Colors.white70,
                fontSize: 11,
              ),
            ),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              _ArduinoBinStatus(label: 'BIO', state: binState('biodegradable')),
              const SizedBox(width: 7),
              _ArduinoBinStatus(
                label: 'NONBIO',
                state: binState('non_biodegradable'),
              ),
              const SizedBox(width: 7),
              _ArduinoBinStatus(
                label: 'RESIDUAL',
                state: binState('residual_special_waste'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ArduinoBinStatus extends StatelessWidget {
  const _ArduinoBinStatus({required this.label, required this.state});

  final String label;
  final String state;

  @override
  Widget build(BuildContext context) => Expanded(
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.black26,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(fontSize: 9, color: Colors.white60),
          ),
          const SizedBox(height: 3),
          Text(
            state,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w700),
          ),
        ],
      ),
    ),
  );
}

class _DetectionPainter extends CustomPainter {
  const _DetectionPainter(this.scan, {required this.fit});

  final WasteScan scan;
  final BoxFit fit;

  @override
  void paint(Canvas canvas, Size size) {
    if (scan.frameWidth <= 0 || scan.frameHeight <= 0) return;
    final imageSize = Size(
      scan.frameWidth.toDouble(),
      scan.frameHeight.toDouble(),
    );
    final fitted = applyBoxFit(fit, imageSize, size);
    final source = Alignment.center.inscribe(
      fitted.source,
      Offset.zero & imageSize,
    );
    final destination = Alignment.center.inscribe(
      fitted.destination,
      Offset.zero & size,
    );
    final sx = destination.width / source.width;
    final sy = destination.height / source.height;
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3;

    for (final detection in scan.detections) {
      final rect = Rect.fromLTRB(
        destination.left + (detection.box[0] - source.left) * sx,
        destination.top + (detection.box[1] - source.top) * sy,
        destination.left + (detection.box[2] - source.left) * sx,
        destination.top + (detection.box[3] - source.top) * sy,
      ).intersect(Offset.zero & size);
      if (rect.isEmpty) continue;
      final color = _binColor(detection.bin);
      stroke.color = color;
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, const Radius.circular(10)),
        stroke,
      );

      final text =
          '${_binName(detection.bin)} ${(detection.confidence * 100).round()}%';
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 12,
            fontWeight: FontWeight.w800,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: size.width);
      final labelRect = Rect.fromLTWH(
        rect.left,
        rect.top >= painter.height + 8
            ? rect.top - painter.height - 8
            : rect.top,
        painter.width + 14,
        painter.height + 8,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(labelRect, const Radius.circular(7)),
        Paint()..color = color,
      );
      painter.paint(canvas, Offset(labelRect.left + 7, labelRect.top + 4));
    }
  }

  @override
  bool shouldRepaint(covariant _DetectionPainter oldDelegate) =>
      oldDelegate.scan != scan || oldDelegate.fit != fit;
}

String _binName(String code) => switch (code) {
  'biodegradable' => 'Biodegradable',
  'non_biodegradable' => 'Non-biodegradable',
  'residual_special_waste' => 'Residual',
  _ => code.replaceAll('_', ' '),
};

Color _binColor(String code) => switch (code) {
  'biodegradable' => const Color(0xFF54C982),
  'non_biodegradable' => const Color(0xFF55A6D2),
  'residual_special_waste' => const Color(0xFFE59B4A),
  _ => Colors.white,
};
