import 'package:flutter/foundation.dart';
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
    if (!_useSystemBrowser) await _controller!.loadRequest(uri);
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
    setState(() => _error = null);
    await _openInBrowser(uri);
  }

  Future<void> _openEnteredUrl() async {
    final uri = Uri.tryParse(_urlField.text.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        !{'http', 'https'}.contains(uri.scheme)) {
      setState(() => _error = 'Enter a full http:// or https:// address.');
      return;
    }
    setState(() => _error = null);
    await _openInBrowser(uri);
  }

  Future<void> _openInBrowser(Uri uri) async {
    try {
      final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!opened) throw Exception('Could not open $uri.');
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  @override
  void dispose() {
    _urlField.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('BinThere'),
      actions: [
        if (!_useSystemBrowser)
          IconButton(
            onPressed: _enterUrl,
            tooltip: 'Enter web app address',
            icon: const Icon(Icons.link),
          ),
        if (!_useSystemBrowser)
          IconButton(
            onPressed: _controller?.reload,
            tooltip: 'Reload',
            icon: const Icon(Icons.refresh),
          ),
      ],
      bottom: !_useSystemBrowser && _progress < 100
          ? PreferredSize(
              preferredSize: const Size.fromHeight(2),
              child: LinearProgressIndicator(value: _progress / 100),
            )
          : null,
    ),
    body: _useSystemBrowser
        ? _browserSetup()
        : _error == null
        ? WebViewWidget(controller: _controller!)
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
            const Text(
              'Enter the server address shared by your team. The app will open in your browser.',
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
              icon: const Icon(Icons.open_in_browser),
              label: const Text('Open BinThere'),
            ),
          ],
        ),
      ),
    ),
  );
}
