import 'dart:convert';
import 'dart:typed_data';

/// Extractor de texto para `.doc` (Word 97-2003), sin IA.
///
/// Implementa lo mínimo necesario del formato:
/// 1. Contenedor OLE (Compound File) para sacar los streams `WordDocument`
///    y `Table`.
/// 2. FIB (File Information Block): `fcClx` y `lcbClx`.
/// 3. Piece table (CLX): trozos de texto, comprimidos (CP1252) o UTF-16.
class DocExtractor {
  DocExtractor._();

  /// Diagnóstico: lista los streams del OLE (para depurar archivos raros).
  static String diagnosticar(Uint8List bytes) {
    try {
      final _Ole ole = _Ole.parse(bytes);
      final buffer = StringBuffer();
      for (final _DirEntry e in ole._dir) {
        buffer.writeln('${e.nombre} | tipo=${e.tipo} | ${e.tamano} bytes');
      }
      final w = ole.stream('WordDocument');
      if (w != null && w.length > 0x01AA) {
        buffer.writeln('fcClx=${_u32(w, 0x01A2)} lcbClx=${_u32(w, 0x01A6)}');
        buffer.writeln('ccpText=${_u32(w, 0x004C)}');
      }
      return buffer.toString();
    } catch (e) {
      return 'error: $e';
    }
  }

  static String extraer(Uint8List bytes) {
    final _Ole ole = _Ole.parse(bytes);
    final Uint8List? word = ole.stream('WordDocument');
    final Uint8List? table = ole.stream('0Table') ?? ole.stream('1Table');
    if (word == null) return '';

    // FIB: fcClx/lcbClx (Word 97+).
    if (word.length < 0x01AA) return '';
    final int fcClx = _u32(word, 0x01A2);
    final int lcbClx = _u32(word, 0x01A6);
    if (table == null || lcbClx <= 0 || fcClx + lcbClx > table.length) {
      return '';
    }

    final int ccpText = _u32(word, 0x004C);
    return _leerPieceTable(table, fcClx, lcbClx, word, ccpText);
  }

  static String _leerPieceTable(
    Uint8List table,
    int fcClx,
    int lcbClx,
    Uint8List word,
    int ccpText,
  ) {
    int pos = fcClx;
    final int fin = fcClx + lcbClx;

    // Saltar los bloques Prc (0x01) hasta el Pcdt (0x02).
    while (pos < fin && table[pos] == 0x01) {
      final int cb = _u16(table, pos + 1);
      pos += 3 + cb;
    }
    if (pos >= fin || table[pos] != 0x02) return '';

    final int lcb = _u32(table, pos + 1);
    final int inicio = pos + 5;
    if (inicio + lcb > table.length) return '';

    // n piezas: (lcb - 4) / 12.
    final int n = (lcb - 4) ~/ 12;
    if (n <= 0) return '';

    final List<int> cps = <int>[];
    for (int i = 0; i <= n; i++) {
      cps.add(_u32(table, inicio + i * 4));
    }

    final StringBuffer buffer = StringBuffer();
    for (int i = 0; i < n; i++) {
      final int pcd = inicio + (n + 1) * 4 + i * 8;
      final int fcRaw = _u32(table, pcd + 2);
      final bool comprimido = (fcRaw & 0x40000000) != 0;
      final int fc = fcRaw & 0x3FFFFFFF;
      final int chars = cps[i + 1] - cps[i];
      if (chars <= 0) continue;

      if (comprimido) {
        final int offset = fc ~/ 2;
        for (int j = 0; j < chars; j++) {
          final int idx = offset + j;
          if (idx >= word.length) break;
          buffer.writeCharCode(_cp1252(word[idx]));
        }
      } else {
        for (int j = 0; j < chars; j++) {
          final int idx = fc + j * 2;
          if (idx + 1 >= word.length) break;
          buffer.writeCharCode(word[idx] | (word[idx + 1] << 8));
        }
      }
    }

    String texto = buffer.toString();
    // El FIB indica cuántos caracteres son del cuerpo principal.
    if (ccpText > 0 && ccpText < texto.length) {
      texto = texto.substring(0, ccpText);
    }
    return _limpiar(texto);
  }

  static String _limpiar(String texto) {
    return texto
        .replaceAll('\r', '\n')
        .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  static int _cp1252(int b) {
    // CP1252: 0x80-0x9F tienen caracteres especiales; el resto es Latin-1.
    const Map<int, int> especiales = <int, int>{
      0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E,
      0x85: 0x2026, 0x86: 0x2020, 0x87: 0x2021, 0x88: 0x02C6,
      0x89: 0x2030, 0x8A: 0x0160, 0x8B: 0x2039, 0x8C: 0x0152,
      0x8E: 0x017D, 0x91: 0x2018, 0x92: 0x2019, 0x93: 0x201C,
      0x94: 0x201D, 0x95: 0x2022, 0x96: 0x2013, 0x97: 0x2014,
      0x98: 0x02DC, 0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A,
      0x9C: 0x0153, 0x9E: 0x017E, 0x9F: 0x0178,
    };
    return especiales[b] ?? b;
  }

  static int _u16(Uint8List b, int o) => b[o] | (b[o + 1] << 8);

  static int _u32(Uint8List b, int o) =>
      b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
}

/// Lector mínimo de un contenedor OLE (Compound File Binary Format).
class _Ole {
  _Ole(this._bytes, this._sectorSize, this._miniSectorSize, this._fat,
      this._miniFat, this._dir);

  final Uint8List _bytes;
  final int _sectorSize;
  final int _miniSectorSize;
  final List<int> _fat;
  final List<int> _miniFat;
  final List<_DirEntry> _dir;

  static _Ole parse(Uint8List bytes) {
    if (bytes.length < 512) {
      throw const FormatException('Archivo OLE demasiado pequeño');
    }
    // Sector size = 2^ssz (offset 0x1E).
    final int ssz = 1 << (bytes[0x1E] | (bytes[0x1F] << 8));
    final int numFat = _u32(bytes, 0x2C);
    final int dirStart = _u32(bytes, 0x30);
    final int miniFatStart = _u32(bytes, 0x3C);
    final int miniSectorSize = 1 << (bytes[0x20] | (bytes[0x21] << 8));

    final List<int> fatSectores = <int>[];
    for (int i = 0; i < 109 && i < numFat; i++) {
      final int s = _u32(bytes, 0x4C + i * 4);
      if (s >= 0xFFFFFFFA) break;
      fatSectores.add(s);
    }

    int offset(int sector) => 512 + sector * ssz;

    final List<int> fat = <int>[];
    for (final int s in fatSectores) {
      final int base = offset(s);
      for (int i = 0; i < ssz; i += 4) {
        if (base + i + 3 >= bytes.length) break;
        fat.add(_u32(bytes, base + i));
      }
    }

    final List<int> miniFat = <int>[];
    int mf = miniFatStart;
    final Set<int> visitados = <int>{};
    while (mf < 0xFFFFFFFA && !visitados.contains(mf)) {
      visitados.add(mf);
      if (mf >= fat.length) break;
      final int base = offset(mf);
      for (int i = 0; i < ssz; i += 4) {
        if (base + i + 3 >= bytes.length) break;
        miniFat.add(_u32(bytes, base + i));
      }
      mf = fat[mf];
    }

    // Directorio.
    final List<int> dirSectores = <int>[];
    int d = dirStart;
    final Set<int> vd = <int>{};
    while (d < 0xFFFFFFFA && !vd.contains(d)) {
      vd.add(d);
      if (d >= fat.length) break;
      dirSectores.add(d);
      d = fat[d];
    }

    final Uint8List dirBytes = _concatenar(bytes, dirSectores, ssz, offset);
    final List<_DirEntry> dir = <_DirEntry>[];
    for (int i = 0; i + 127 < dirBytes.length; i += 128) {
      final int nameLen = _u16(dirBytes, i + 64);
      if (nameLen < 2 || nameLen > 64) continue;
      final String name =
          String.fromCharCodes(dirBytes.sublist(i, i + nameLen - 2));
      final int tipo = dirBytes[i + 66];
      final int inicio = _u32(dirBytes, i + 116);
      final int tamano = _u32(dirBytes, i + 120);
      dir.add(_DirEntry(name, tipo, inicio, tamano));
    }

    final _Ole ole = _Ole(bytes, ssz, miniSectorSize, fat, miniFat, dir);
    // El mini stream (para flujos < 4096) vive en el entry raíz.
    final _DirEntry? raiz = dir.isNotEmpty ? dir.first : null;
    if (raiz != null && raiz.tipo == 5) {
      ole._miniStream = _concatenar(bytes, _cadena(fat, raiz.inicio), ssz,
          (int s) => 512 + s * ssz);
    }
    return ole;
  }

  Uint8List? _miniStream;

  static Uint8List _concatenar(
    Uint8List bytes,
    List<int> sectores,
    int ssz,
    int Function(int) offset,
  ) {
    final BytesBuilder b = BytesBuilder();
    for (final int s in sectores) {
      final int base = offset(s);
      if (base + ssz > bytes.length) break;
      b.add(bytes.sublist(base, base + ssz));
    }
    return b.toBytes();
  }

  static List<int> _cadena(List<int> tabla, int inicio) {
    final List<int> out = <int>[];
    final Set<int> vistos = <int>{};
    int s = inicio;
    while (s < 0xFFFFFFFA && !vistos.contains(s)) {
      vistos.add(s);
      if (s >= tabla.length) break;
      out.add(s);
      s = tabla[s];
    }
    return out;
  }

  Uint8List? stream(String nombre) {
    for (final _DirEntry e in _dir) {
      final limpio = e.nombre.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
      if (!limpio.contains(nombre) || e.tipo != 2) continue;
      if (e.tamano < 4096 && _miniStream != null && _miniFat.isNotEmpty) {
        final List<int> sectores = _cadena(_miniFat, e.inicio);
        final BytesBuilder b = BytesBuilder();
        for (final int s in sectores) {
          final int base = s * _miniSectorSize;
          if (base + _miniSectorSize > _miniStream!.length) break;
          b.add(_miniStream!.sublist(base, base + _miniSectorSize));
        }
        final Uint8List out = b.toBytes();
        return out.length > e.tamano ? out.sublist(0, e.tamano) : out;
      }
      final List<int> sectores = _cadena(_fat, e.inicio);
      final Uint8List out = _concatenar(
          _bytes, sectores, _sectorSize, (int s) => 512 + s * _sectorSize);
      return out.length > e.tamano ? out.sublist(0, e.tamano) : out;
    }
    return null;
  }

  static int _u16(Uint8List b, int o) => b[o] | (b[o + 1] << 8);
  static int _u32(Uint8List b, int o) =>
      b[o] | (b[o + 1] << 8) | (b[o + 2] << 16) | (b[o + 3] << 24);
}

class _DirEntry {
  _DirEntry(this.nombre, this.tipo, this.inicio, this.tamano);

  final String nombre;
  final int tipo; // 2 = stream, 5 = root
  final int inicio;
  final int tamano;
}
