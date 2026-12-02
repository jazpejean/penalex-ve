-- Esquema D1 para las leyes penales venezolanas.
-- Fuente: assets/data/leyes/*.json (misma que usa la app offline).
-- Se carga con el SQL generado por scripts/generar_d1_leyes.py

CREATE TABLE IF NOT EXISTS leyes (
  codigo TEXT PRIMARY KEY,
  nombre TEXT NOT NULL,
  rama TEXT,
  anio INTEGER,
  num_articulos INTEGER DEFAULT 0
);

CREATE TABLE IF NOT EXISTS articulos (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ley_codigo TEXT NOT NULL REFERENCES leyes(codigo) ON DELETE CASCADE,
  numero TEXT NOT NULL,
  titulo TEXT,
  texto TEXT NOT NULL,
  seccion TEXT
);

CREATE INDEX IF NOT EXISTS idx_articulos_ley ON articulos(ley_codigo);
CREATE INDEX IF NOT EXISTS idx_articulos_numero ON articulos(numero);

-- Búsqueda de texto completo (FTS5) sobre el texto del artículo.
CREATE VIRTUAL TABLE IF NOT EXISTS articulos_fts USING fts5(
  texto,
  titulo,
  content='articulos',
  content_rowid='id',
  tokenize='unicode61 remove_diacritics 2'
);

-- Triggers para mantener el índice alineado con la tabla.
CREATE TRIGGER IF NOT EXISTS articulos_ai AFTER INSERT ON articulos BEGIN
  INSERT INTO articulos_fts(rowid, texto, titulo) VALUES (new.id, new.texto, new.titulo);
END;

CREATE TRIGGER IF NOT EXISTS articulos_ad AFTER DELETE ON articulos BEGIN
  INSERT INTO articulos_fts(articulos_fts, rowid, texto, titulo) VALUES ('delete', old.id, old.texto, old.titulo);
END;

CREATE TRIGGER IF NOT EXISTS articulos_au AFTER UPDATE ON articulos BEGIN
  INSERT INTO articulos_fts(articulos_fts, rowid, texto, titulo) VALUES ('delete', old.id, old.texto, old.titulo);
  INSERT INTO articulos_fts(rowid, texto, titulo) VALUES (new.id, new.texto, new.titulo);
END;
