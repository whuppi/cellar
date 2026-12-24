import 'package:flutter/material.dart';

import 'tour.dart' show runShowcase;

void main() {
  runApp(const ShowcaseApp());
}

class ShowcaseApp extends StatelessWidget {
  const ShowcaseApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      title: 'Cellar Example',
      home: TourPage(),
    );
  }
}

class TourPage extends StatefulWidget {
  const TourPage({super.key});

  @override
  State<TourPage> createState() => _TourPageState();
}

class _TourPageState extends State<TourPage> {
  late Future<List<String>> _tour;

  @override
  void initState() {
    super.initState();
    _tour = runShowcase();
  }

  void _runAgain() {
    setState(() {
      _tour = runShowcase();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Cellar Example')),
      body: FutureBuilder<List<String>>(
        future: _tour,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text('The tour failed: ${snapshot.error}'),
              ),
            );
          }
          return _Sections(lines: snapshot.requireData);
        },
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _runAgain,
        icon: const Icon(Icons.refresh),
        label: const Text('Run again'),
      ),
    );
  }
}

/// The tour's lines, one heading per section. A line is `section.name: value`,
/// so the text before the first dot names its section.
class _Sections extends StatelessWidget {
  const _Sections({required this.lines});

  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    final sections = <String, List<String>>{};
    for (final line in lines) {
      sections.putIfAbsent(line.split('.').first, () => []).add(line);
    }
    final text = Theme.of(context).textTheme;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
      children: [
        for (final entry in sections.entries) ...[
          Padding(
            padding: const EdgeInsets.only(top: 16, bottom: 4),
            child: Text(entry.key, style: text.titleMedium),
          ),
          for (final line in entry.value) Text(line, style: text.bodyMedium),
        ],
      ],
    );
  }
}
