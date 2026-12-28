/// The origin's private file system with one call refused, for the web tests of
/// what cellar keeps there. Invoked ONLY by the web suite.
library;

import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// The methods of the origin's private file system that cellar calls, by the
/// class that has them.
const _methods = {
  'StorageManager': ['getDirectory'],
  'FileSystemDirectoryHandle': [
    'getDirectoryHandle',
    'getFileHandle',
    'removeEntry',
    'values',
  ],
  'FileSystemFileHandle': ['createWritable', 'getFile'],
  'FileSystemWritableFileStream': ['write', 'close', 'abort'],
  'ReadableStream': ['pipeTo'],
};

/// The page's private file system, whose calls are counted and one of which is
/// refused. No fake of that file system exists, so the browser's own methods are
/// wrapped, and put back by [restore].
final class RefusingFiles {
  /// Wraps the methods of this page; the caller restores them.
  RefusingFiles() {
    final wrap = globalContext
        .getProperty<JSFunction>('Function'.toJS)
        .callAsConstructor<JSFunction>(
          'state'.toJS,
          'name'.toJS,
          'original'.toJS,
          'return function () {'
                  ' state.calls++;'
                  ' if (state.calls === state.at) {'
                  ' state.refused = name;'
                  ' var refuse = function () {'
                  ' return Promise.reject(new DOMException("simulated", state.error)); };'
                  // A listing is refused at its first step, as a browser does.
                  ' return name === "values" ? { next: refuse } : refuse(); }'
                  ' return original.apply(this, arguments); };'
              .toJS,
        );
    for (final MapEntry(key: type, value: methods) in _methods.entries) {
      // A browser that writes no files lacks some of them.
      final of = globalContext.getProperty<JSObject?>(type.toJS);
      if (of == null) continue;
      final proto = of.getProperty<JSObject>('prototype'.toJS);
      for (final method in methods) {
        final original = proto.getProperty<JSFunction?>(method.toJS);
        if (original == null) continue;
        _originals.add((proto, method, original));
        proto.setProperty(
          method.toJS,
          wrap.callAsFunction(null, _state, method.toJS, original),
        );
      }
    }
  }

  final JSObject _state =
      {'calls': 0, 'at': 0, 'error': ''}.jsify()! as JSObject;
  final List<(JSObject, String, JSFunction)> _originals = [];

  /// How many calls were made since the wrapping.
  int get calls => _state.getProperty<JSNumber>('calls'.toJS).toDartInt;

  /// The method that was refused, or null when none was.
  String? get refused => _state.getProperty<JSString?>('refused'.toJS)?.toDart;

  /// Refuses the [n]-th call from now with a `DOMException` named [error].
  void refuseCall(int n, String error) {
    _state
      ..setProperty('at'.toJS, (calls + n).toJS)
      ..setProperty('error'.toJS, error.toJS)
      ..setProperty('refused'.toJS, null);
  }

  /// Puts the browser's own methods back; harmless when called again.
  void restore() {
    for (final (proto, method, original) in _originals) {
      proto.setProperty(method.toJS, original);
    }
  }
}
