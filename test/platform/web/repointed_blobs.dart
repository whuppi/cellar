/// A browser fault, imitated: a Blob that came out of a row is only the path of
/// a file, a delete of the row removes the file, and the next Blob that is
/// stored takes the free name. WebKit does so. Every other browser keeps the
/// bytes of a Blob for as long as the page has it.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

/// The program of the imitation. It keeps `files`, the name and the bytes of the
/// Blob of each row of `parts`; a Blob read from a row holds its file's name.
const String _program = r'''
(function (beforeRead) {
  const store = IDBObjectStore.prototype, blob = Blob.prototype;
  const was = { put: store.put, delete: store.delete, getAll: store.getAll,
    stream: blob.stream, arrayBuffer: blob.arrayBuffer, slice: blob.slice };
  let rows = [];  // { key, name, bytes }, one for each row that holds a Blob
  store.put = function (value, key) {
    if (this.name === 'parts' && value instanceof Blob) {
      const name = rows.reduce((most, row) => Math.max(most, row.name), 0) + 1;
      rows.push({ key, name, bytes: value });
    }
    return was.put.apply(this, arguments);
  };
  store.delete = function (range) {
    if (this.name === 'parts') {
      const holds = range instanceof IDBKeyRange
        ? (key) => range.includes(key) : (key) => indexedDB.cmp(range, key) === 0;
      rows = rows.filter((row) => !holds(row.key));
    }
    return was.delete.apply(this, arguments);
  };
  store.getAll = function (range) {
    const request = was.getAll.apply(this, arguments);
    if (this.name === 'parts' && range instanceof IDBKeyRange) {
      const found = rows.filter((row) => range.includes(row.key))
        .sort((a, b) => indexedDB.cmp(a.key, b.key));
      request.addEventListener('success', () => request.result
        .filter((value) => value instanceof Blob)
        .forEach((value, i) => { value.path = found[i].name; value.from = 0; }));
    }
    return request;
  };
  blob.slice = function (start, end) {
    const cut = was.slice.apply(this, arguments);
    if (this.path !== undefined) { cut.path = this.path; cut.from = this.from + (start || 0); }
    return cut;
  };
  // What the file of that name holds when it is read.
  const now = (value) => {
    if (value.path === undefined) return value;
    const file = rows.find((row) => row.name === value.path);
    if (!file) throw new DOMException('the file is gone', 'NotFoundError');
    return was.slice.call(file.bytes, value.from, value.from + value.size);
  };
  blob.arrayBuffer = async function () {
    if (this.path !== undefined) await beforeRead();
    return was.arrayBuffer.call(now(this));
  };
  blob.stream = function () {
    if (this.path === undefined) return was.stream.call(this);
    const self = this;
    let reader;
    return new ReadableStream({ async pull(controller) {
      if (!reader) { await beforeRead(); reader = was.stream.call(now(self)).getReader(); }
      const next = await reader.read();
      if (next.done) controller.close(); else controller.enqueue(next.value);
    } }, { highWaterMark: 0 });
  };
  return () => { Object.assign(store, { put: was.put, delete: was.delete, getAll: was.getAll });
    Object.assign(blob, { stream: was.stream, arrayBuffer: was.arrayBuffer, slice: was.slice }); };
})
''';

/// Makes the Blobs of this page paths, until the answer is called. [beforeRead]
/// runs before the file of a stored Blob is opened, with the count of those
/// reads, this one included.
void Function() repointBlobs({FutureOr<void> Function(int read)? beforeRead}) {
  var reads = 0;
  final install =
      globalContext.callMethod<JSAny?>('eval'.toJS, _program.toJS)!
          as JSFunction;
  final restore =
      install.callAsFunction(
            null,
            (() {
              reads++;
              return Future<void>.sync(() => beforeRead?.call(reads)).toJS;
            }).toJS,
          )!
          as JSFunction;
  return () => restore.callAsFunction();
}
