// Reads a ZIP of this PC without unpacking it: its list from the central directory (ZIP64 included), and one entry at
// a time as a stream. Nothing is ever written to disk from the names found inside.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

class ZipEntry {
  ZipEntry(this.name, this.size, this.packed, this.method, this.offset, {this.encrypted = false, this.link = false});
  final String name;
  final int size, packed, method, offset;
  final bool encrypted, link;
  bool get folder => name.endsWith('/');
}

class ZipReader {
  ZipReader._(this.file, this.entries);
  final File file;
  final List<ZipEntry> entries;

  ZipEntry? operator [](String name) {
    for (final e in entries) {
      if (e.name == name) return e;
    }
    return null;
  }

  /// Throws a [FormatException] when the file is not a ZIP, or is cut.
  static Future<ZipReader> open(File file) async {
    final f = await file.open();
    try {
      final length = await f.length();
      final tail = await _at(f, length > 65557 ? length - 65557 : 0, length > 65557 ? 65557 : length);
      var end = -1;
      for (var i = tail.lengthInBytes - 22; i >= 0; i--) {
        if (tail.getUint32(i, Endian.little) == 0x06054b50 && i + 22 + tail.getUint16(i + 20, Endian.little) == tail.lengthInBytes) {
          end = i;
          break;
        }
      }
      if (end < 0) throw const FormatException('not a ZIP');
      var count = tail.getUint16(end + 10, Endian.little);
      var size = tail.getUint32(end + 12, Endian.little);
      var start = tail.getUint32(end + 16, Endian.little);
      if ((count == 0xffff || size == 0xffffffff || start == 0xffffffff) && end >= 20 && tail.getUint32(end - 20, Endian.little) == 0x07064b50) {
        final z = await _at(f, tail.getUint64(end - 12, Endian.little), 56);
        if (z.getUint32(0, Endian.little) != 0x06064b50) throw const FormatException('not a ZIP');
        count = z.getUint64(32, Endian.little);
        size = z.getUint64(40, Endian.little);
        start = z.getUint64(48, Endian.little);
      }
      if (start < 0 || size < 0 || start + size > length || size > 512 * 1024 * 1024 || count > 2000000) throw const FormatException('cut');
      final d = await _at(f, start, size);
      final out = <ZipEntry>[];
      var at = 0;
      for (var i = 0; i < count; i++) {
        if (at + 46 > d.lengthInBytes || d.getUint32(at, Endian.little) != 0x02014b50) throw const FormatException('list damaged');
        final flags = d.getUint16(at + 8, Endian.little);
        final n = d.getUint16(at + 28, Endian.little), x = d.getUint16(at + 30, Endian.little), c = d.getUint16(at + 32, Endian.little);
        if (at + 46 + n + x + c > d.lengthInBytes) throw const FormatException('list damaged');
        var packed = d.getUint32(at + 20, Endian.little), real = d.getUint32(at + 24, Endian.little), offset = d.getUint32(at + 42, Endian.little);
        for (var e = at + 46 + n; e + 4 <= at + 46 + n + x;) {
          final id = d.getUint16(e, Endian.little), len = d.getUint16(e + 2, Endian.little);
          if (id == 1) {
            var v = e + 4;
            int next() {
              if (v + 8 > e + 4 + len || v + 8 > d.lengthInBytes) throw const FormatException('list damaged');
              final r = d.getUint64(v, Endian.little);
              v += 8;
              return r;
            }

            if (real == 0xffffffff) real = next();
            if (packed == 0xffffffff) packed = next();
            if (offset == 0xffffffff) offset = next();
          }
          e += 4 + len;
        }
        final bytes = d.buffer.asUint8List(d.offsetInBytes + at + 46, n);
        final unix = (d.getUint16(at + 4, Endian.little) >> 8) == 3;
        out.add(ZipEntry(utf8.decode(bytes, allowMalformed: true), real, packed, d.getUint16(at + 10, Endian.little), offset,
            encrypted: flags & 1 != 0, link: unix && ((d.getUint32(at + 38, Endian.little) >> 16) & 0xf000) == 0xa000));
        at += 46 + n + x + c;
      }
      return ZipReader._(file, out);
    } finally {
      await f.close();
    }
  }

  static Future<ByteData> _at(RandomAccessFile f, int offset, int length) async {
    await f.setPosition(offset);
    final b = await f.read(length);
    if (b.length != length) throw const FormatException('cut');
    return ByteData.sublistView(b);
  }

  /// The content of an entry, never more than the size it announces.
  Stream<List<int>> read(ZipEntry e) async* {
    if (e.encrypted || (e.method != 0 && e.method != 8)) throw const FormatException('cannot be read');
    final f = await file.open();
    final int start;
    try {
      final h = await _at(f, e.offset, 30);
      if (h.getUint32(0, Endian.little) != 0x04034b50) throw const FormatException('entry damaged');
      start = e.offset + 30 + h.getUint16(26, Endian.little) + h.getUint16(28, Endian.little);
    } finally {
      await f.close();
    }
    final raw = e.packed == 0 ? const Stream<List<int>>.empty() : file.openRead(start, start + e.packed);
    var n = 0;
    await for (final part in e.method == 0 ? raw : raw.transform(ZLibDecoder(raw: true))) {
      n += part.length;
      if (n > e.size) throw const FormatException('bigger than announced');
      yield part;
    }
    if (n != e.size) throw const FormatException('entry cut');
  }

  Future<String> sha(ZipEntry e) async => '${await sha256.bind(read(e)).first}';

  /// A small text entry (manifest…).
  Future<String> text(ZipEntry e, {int max = 64 * 1024 * 1024}) async {
    if (e.size > max) throw const FormatException('too big');
    final b = BytesBuilder(copy: false);
    await for (final part in read(e)) {
      b.add(part);
    }
    return utf8.decode(b.takeBytes(), allowMalformed: true);
  }
}
