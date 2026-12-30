// Settings pages save by themselves: a moment after a change, on leaving the page, on closing the app.
import 'dart:async';

import 'package:flutter/material.dart';

import 'app_state.dart';

mixin AutoSave<T extends StatefulWidget> on State<T> {
  AppState get app;
  Map<String, TextEditingController> get c; // the fields of the page; the mixin disposes of them

  /// Puts what is on the screen into the project or the target.
  void apply();

  /// The mark next to the title: null nothing changed, false saving, true saved.
  final saved = ValueNotifier<bool?>(null);
  final _texts = <String, String>{};
  Timer? _timer;
  bool _dirty = false;

  @override
  void initState() {
    super.initState();
    for (final e in c.entries) {
      _texts[e.key] = e.value.text;
      e.value.addListener(() {
        if (_texts[e.key] == e.value.text) return; // only the cursor moved
        _texts[e.key] = e.value.text;
        saveLater();
      });
    }
    app.flushers.add(flushQuietly);
  }

  void saveLater() {
    _dirty = true;
    saved.value = false;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 700), flush);
  }

  void saveNow() {
    _dirty = true;
    flush();
  }

  void flush() {
    _timer?.cancel();
    if (!_dirty || !mounted) return;
    _dirty = false;
    apply();
    app.save();
    saved.value = true;
  }

  /// When leaving the page or closing the app: written to disk without redrawing anything.
  void flushQuietly() {
    _timer?.cancel();
    if (!_dirty) return;
    _dirty = false;
    apply();
    app.persistQuietly();
  }

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    saveLater();
  }

  @override
  void dispose() {
    flushQuietly();
    app.flushers.remove(flushQuietly);
    saved.dispose();
    for (final x in c.values) {
      x.dispose();
    }
    super.dispose();
  }
}
