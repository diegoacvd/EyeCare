import 'dart:async';

import 'package:flutter/material.dart';

class ConcentrationPage extends StatefulWidget {
  const ConcentrationPage({super.key});

  @override
  State<ConcentrationPage> createState() => _ConcentrationPageState();
}

class _ConcentrationPageState extends State<ConcentrationPage> {
  int _durationSec = 60;
  int _remaining = 60;
  Timer? _timer;
  bool _running = false;

  void _start() {
    if (_running) return;
    setState(() {
      _remaining = _durationSec;
      _running = true;
    });
    _timer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (_remaining <= 1) {
        t.cancel();
        setState(() => _running = false);
        // simple feedback
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Ejercicio terminado — buen trabajo!')),
        );
        return;
      }
      setState(() => _remaining--);
    });
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    setState(() => _running = false);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final pct = (_durationSec > 0) ? (_remaining / _durationSec) : 0.0;
    return Scaffold(
      appBar: AppBar(title: const Text('Ejercicios de concentración')),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Concentra la vista en el punto central y respira con calma.',
              style: TextStyle(fontSize: 16),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12.0),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Text('Duración (seg): '),
                        DropdownButton<int>(
                          value: _durationSec,
                          items: const [30, 60, 120]
                              .map(
                                (v) => DropdownMenuItem(
                                  value: v,
                                  child: Text('$v'),
                                ),
                              )
                              .toList(),
                          onChanged: _running
                              ? null
                              : (v) {
                                  if (v == null) return;
                                  setState(() {
                                    _durationSec = v;
                                    _remaining = v;
                                  });
                                },
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      height: 220,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          SizedBox(
                            width: 160,
                            height: 160,
                            child: CircularProgressIndicator(
                              value: pct,
                              strokeWidth: 8,
                            ),
                          ),
                          Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 24,
                                height: 24,
                                decoration: const BoxDecoration(
                                  color: Colors.blue,
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                _running ? '$_remaining s' : '${_durationSec}s',
                                style: const TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        ElevatedButton(
                          onPressed: _running ? null : _start,
                          child: const Text('Iniciar (mirar punto azul)'),
                        ),
                        const SizedBox(width: 12),
                        ElevatedButton(
                          onPressed: _running ? _stop : null,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.grey,
                          ),
                          child: const Text('Detener'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            const SizedBox(height: 8),
            const Text(
              'Sugerencia: Mantén la mirada en el punto azul y evita mover la cabeza durante el ejercicio.',
              textAlign: TextAlign.center,
            ),
            const Spacer(),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Volver'),
            ),
          ],
        ),
      ),
    );
  }
}
