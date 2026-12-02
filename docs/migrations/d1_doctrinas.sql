-- Doctrinas: análisis propios y citas académicas.
CREATE TABLE IF NOT EXISTS doctrinas (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  titulo TEXT NOT NULL,
  autor TEXT,
  obra TEXT,
  pagina TEXT,
  texto TEXT NOT NULL,
  origen TEXT
);

CREATE INDEX IF NOT EXISTS idx_doctrinas_origen ON doctrinas(origen);

CREATE VIRTUAL TABLE IF NOT EXISTS doctrinas_fts USING fts5(
  texto, titulo, autor,
  content='doctrinas',
  content_rowid='id',
  tokenize='unicode61 remove_diacritics 2'
);

CREATE TRIGGER IF NOT EXISTS doctrinas_ai AFTER INSERT ON doctrinas BEGIN
  INSERT INTO doctrinas_fts(rowid, texto, titulo, autor) VALUES (new.id, new.texto, new.titulo, new.autor);
END;
CREATE TRIGGER IF NOT EXISTS doctrinas_ad AFTER DELETE ON doctrinas BEGIN
  INSERT INTO doctrinas_fts(doctrinas_fts, rowid, texto, titulo, autor) VALUES ('delete', old.id, old.texto, old.titulo, old.autor);
END;
CREATE TRIGGER IF NOT EXISTS doctrinas_au AFTER UPDATE ON doctrinas BEGIN
  INSERT INTO doctrinas_fts(doctrinas_fts, rowid, texto, titulo, autor) VALUES ('delete', old.id, old.texto, old.titulo, old.autor);
  INSERT INTO doctrinas_fts(rowid, texto, titulo, autor) VALUES (new.id, new.texto, new.titulo, new.autor);
END;
