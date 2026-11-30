import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

const _configuredAppUrl = String.fromEnvironment('APP_URL');

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const BinThereApp());
}

class BinThereApp extends StatelessWidget {
  const BinThereApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'BinThere',
    theme: ThemeData.dark(useMaterial3: true),
    home: const IframePage(),
  );
}

class IframePage extends StatefulWidget {
  const IframePage({super.key});

  @override
  State<IframePage> createState() => _IframePageState();
}

class _IframePageState extends State<IframePage> {
  WebViewController? _controller;
  final _urlField = TextEditingController(text: _configuredAppUrl);
  String? _error;
  int _progress = 0;
  bool _pageLoaded = false;
  Offset? _swipeStart;
  bool _refreshing = false;
  bool get _useSystemBrowser =>
      defaultTargetPlatform == TargetPlatform.linux || kIsWeb;

  @override
  void initState() {
    super.initState();
    if (!_useSystemBrowser) {
      _controller =
          WebViewController(
              onPermissionRequest: (request) async {
                if (request.types.contains(
                      WebViewPermissionResourceType.camera,
                    ) &&
                    await Permission.camera.request().isGranted) {
                  await request.grant();
                } else {
                  await request.deny();
                }
              },
            )
            ..setJavaScriptMode(JavaScriptMode.unrestricted)
            ..setNavigationDelegate(
              NavigationDelegate(
                onProgress: (progress) {
                  if (mounted) setState(() => _progress = progress);
                },
                onWebResourceError: (error) {
                  if (error.isForMainFrame == true && mounted) {
                    setState(() => _error = error.description);
                  }
                },
              ),
            );
    }
    if (!_useSystemBrowser) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _loadConfiguredUrl());
    }
  }

  Future<void> _loadConfiguredUrl() async {
    if (_configuredAppUrl.isEmpty) return;
    final uri = Uri.tryParse(_configuredAppUrl);
    if (uri == null ||
        !uri.hasAuthority ||
        !{'http', 'https'}.contains(uri.scheme)) {
      setState(() => _error = 'Set APP_URL to your BinThere web app address.');
      return;
    }
    if (!_useSystemBrowser) {
      setState(() => _pageLoaded = true);
      await _controller!.loadRequest(uri);
    }
  }

  Future<void> _enterUrl() async {
    final value = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Connect BinThere'),
        content: TextField(
          controller: _urlField,
          autofocus: true,
          keyboardType: TextInputType.url,
          autocorrect: false,
          decoration: const InputDecoration(
            labelText: 'Web app URL',
            hintText: 'https://your-host/app/',
          ),
          onSubmitted: (text) => Navigator.pop(context, text),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context, _urlField.text),
            child: const Text('Open'),
          ),
        ],
      ),
    );
    if (value == null || !mounted) return;
    _urlField.text = value.trim();
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        !{'http', 'https'}.contains(uri.scheme)) {
      setState(() => _error = 'Enter a full http:// or https:// address.');
      return;
    }
    await _openUrl(uri);
  }

  Future<void> _openEnteredUrl() async {
    final uri = Uri.tryParse(_urlField.text.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        !{'http', 'https'}.contains(uri.scheme)) {
      setState(() => _error = 'Enter a full http:// or https:// address.');
      return;
    }
    await _openUrl(uri);
  }

  Future<void> _openUrl(Uri uri) async {
    setState(() {
      _error = null;
      if (!_useSystemBrowser) _pageLoaded = true;
    });
    if (_useSystemBrowser) {
      await _openInBrowser(uri);
      return;
    }
    try {
      await _controller!.loadRequest(uri);
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  Future<void> _openInBrowser(Uri uri) async {
    try {
      final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!opened) throw Exception('Could not open $uri.');
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  void _onPointerDown(PointerDownEvent event) {
    _swipeStart = event.position;
  }

  void _onPointerUp(PointerUpEvent event) {
    final start = _swipeStart;
    _swipeStart = null;
    if (start == null) return;

    final delta = event.position - start;
    if (delta.dy < -90 && delta.dy.abs() > delta.dx.abs() * 1.4) {
      _refreshPage();
    }
  }

  Future<void> _refreshPage() async {
    if (_refreshing || !_pageLoaded || _controller == null) return;
    setState(() => _refreshing = true);
    try {
      await _controller!.reload();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  @override
  void dispose() {
    _urlField.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: _useSystemBrowser
        ? _browserSetup()
        : !_pageLoaded
        ? _connectSetup()
        : _error == null
        ? Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _onPointerDown,
            onPointerUp: _onPointerUp,
            onPointerCancel: (_) => _swipeStart = null,
            child: Stack(
              fit: StackFit.expand,
              children: [
                WebViewWidget(controller: _controller!),
                if (_refreshing || _progress < 100)
                  const Align(
                    alignment: Alignment.topCenter,
                    child: LinearProgressIndicator(minHeight: 2),
                  ),
              ],
            ),
          )
        : Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.wifi_off, size: 48),
                  const SizedBox(height: 12),
                  Text(_error!, textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _enterUrl,
                    icon: const Icon(Icons.link),
                    label: const Text('Enter web app address'),
                  ),
                ],
              ),
            ),
          ),
  );

  Widget _browserSetup() => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Icon(Icons.language_rounded, size: 48),
            const SizedBox(height: 16),
            const Text(
              'Connect to BinThere',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              _useSystemBrowser
                  ? 'Enter the server address shared by your team. The page will open in your browser.'
                  : 'Enter the server address shared by your team. The page will stay inside this app.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            TextField(
              controller: _urlField,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Server address',
                hintText: 'https://binthere.local/app/',
                border: OutlineInputBorder(),
              ),
              onSubmitted: (_) => _openEnteredUrl(),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _openEnteredUrl,
              icon: Icon(
                _useSystemBrowser ? Icons.open_in_browser : Icons.link,
              ),
              label: Text(
                _useSystemBrowser ? 'Open BinThere' : 'Connect BinThere',
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _connectSetup() => _browserSetup();
}
