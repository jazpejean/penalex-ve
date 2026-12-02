"""Descarga las 53 leyes del bucket `leyes` y genera el SQL de carga para D1.

Uso:
    python3 scripts/procesar_leyes_d1.py
Salida:
    /tmp/leyes53/*.json  (las leyes)
    docs/migrations/d1_carga_leyes.sql
"""
import json
import os
import sys
import time
import urllib.request

MANIFEST = '/tmp/leyes53/manifest.json'
DESTINO = '/tmp/leyes53'
SALIDA = 'docs/migrations/d1_carga_leyes.sql'


def esc(valor):
    if valor is None:
        return 'NULL'
    return "'" + str(valor).replace("'", "''") + "'"


def texto_articulo(art):
    partes = []
    principal = (art.get('texto_principal') or '').strip()
    if principal:
        partes.append(principal)
    for p in art.get('parrafos') or []:
        t = (p.get('texto') or '').strip()
        if t and t != principal:
            partes.append(t)
    if not partes and art.get('texto'):
        partes.append(str(art['texto']).strip())
    return '\n'.join(partes).strip()


def recorrer_articulos(data):
    """Devuelve (numero, titulo, texto, seccion) de los artículos del JSON."""
    salida = []
    for bloque in data.get('estructura') or []:
        seccion = ' / '.join(
            x for x in (bloque.get('libro'), bloque.get('titulo'),
                        bloque.get('capitulo'), bloque.get('seccion')) if x
        )
        for art in bloque.get('articulos') or []:
            numero = (art.get('identificador') or art.get('numero') or '').strip()
            if not numero:
                continue
            texto = texto_articulo(art)
            if not texto:
                continue
            titulo = (art.get('encabezado') or art.get('titulo') or '').strip()
            salida.append((numero, titulo, texto, seccion))
    return salida


def descargar(url, ruta):
    if os.path.exists(ruta) and os.path.getsize(ruta) > 100:
        return True
    for intento in range(3):
        try:
            with urllib.request.urlopen(url, timeout=60) as r:
                data = r.read()
            with open(ruta, 'wb') as f:
                f.write(data)
            return True
        except Exception as e:
            print(f'  reintento {intento + 1}: {e}', file=sys.stderr)
            time.sleep(3)
    return False


def main():
    with open(MANIFEST, encoding='utf-8') as f:
        manifest = json.load(f)
    leyes = manifest.get('leyes') or []
    print(f'leyes en manifest: {len(leyes)}', file=sys.stderr)

    salida = []
    salida.append('PRAGMA foreign_keys=ON;')
    salida.append('BEGIN TRANSACTION;')

    total_arts = 0
    total_leyes = 0
    for meta in leyes:
        archivo = meta['archivo']
        ruta = os.path.join(DESTINO, archivo)
        if not descargar(meta['url'], ruta):
            print(f'✗ no se pudo descargar {archivo}', file=sys.stderr)
            continue
        try:
            with open(ruta, encoding='utf-8') as f:
                data = json.load(f)
        except Exception as e:
            print(f'✗ {archivo} no es JSON válido: {e}', file=sys.stderr)
            continue

        codigo = (data.get('codigo') or meta.get('slug') or archivo).strip()
        nombre = (data.get('nombre') or meta.get('nombre') or codigo).strip()
        rama = data.get('rama')
        anio = data.get('anio')
        arts = recorrer_articulos(data)

        salida.append(
            'INSERT OR REPLACE INTO leyes (codigo, nombre, rama, anio, num_articulos) '
            f'VALUES ({esc(codigo)}, {esc(nombre)}, {esc(rama)}, '
            f'{anio if isinstance(anio, int) else "NULL"}, {len(arts)});'
        )
        total_leyes += 1

        for numero, titulo, texto, seccion in arts:
            salida.append(
                'INSERT INTO articulos (ley_codigo, numero, titulo, texto, seccion) '
                f'VALUES ({esc(codigo)}, {esc(numero)}, {esc(titulo)}, '
                f'{esc(texto)}, {esc(seccion)});'
            )
            total_arts += 1

    salida.append('COMMIT;')
    with open(SALIDA, 'w', encoding='utf-8') as f:
        f.write('\n'.join(salida))
    print(f'OK: {total_leyes} leyes, {total_arts} artículos → {SALIDA}', file=sys.stderr)


if __name__ == '__main__':
    main()
