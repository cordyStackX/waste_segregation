import 'dart:ui_web' as ui_web;

import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' as web;

void main() {
  ui_web.platformViewRegistry.registerViewFactory('binthere-iframe', (viewId) {
    final iframe = web.HTMLIFrameElement()
      ..src = Uri.base.replace(path: '/app/').toString()
      ..title = 'BinThere'
      ..allowFullscreen = true
      ..style.border = '0'
      ..style.width = '100%'
      ..style.height = '100%'
      ..allow = 'camera; fullscreen';
    return iframe;
  });
  runApp(const BinThereWebShell());
}

class BinThereWebShell extends StatelessWidget {
  const BinThereWebShell({super.key});

  @override
  Widget build(BuildContext context) {
    final appUrl = Uri.base.replace(path: '/app/').toString();
    return MaterialApp(
      title: 'BinThere',
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        appBar: AppBar(
          title: const Text('BinThere'),
          actions: [
            IconButton(
              tooltip: 'Open in browser',
              onPressed: () => web.window.open(appUrl, '_blank'),
              icon: const Icon(Icons.open_in_new),
            ),
          ],
        ),
        body: HtmlElementView(viewType: 'binthere-iframe'),
      ),
    );
  }
}
