"""Genera el SQL de carga de D1 desde assets/data/leyes/*.json.

Uso:
    python3 scripts/generar_d1_leyes.py > /tmp/carga_leyes.sql
    npx wrangler d1 execute penalex-leyes --file=/tmp/carga_leyes.sql --remote
"""
import glob
import json
import os


def esc(valor):
    if valor is None:
        return 'NULL'
    texto = str(valor).replace("'", "''")
    return "'" + texto + "'"


def texto_articulo(art):
    partes = []
    for p in art.get('parrafos') or []:
        t = (p.get('texto') or '').strip()
        if t:
            partes.append(t)
    return '\n'.join(partes).strip()


def main():
    archivos = sorted(
        a for a in glob.glob('assets/data/leyes/*.json')
        if not a.endswith('_indice.json')
    )
    print('PRAGMA foreign_keys=ON;')
    print('BEGIN TRANSACTION;')

    total_leyes = 0
    total_arts = 0
    for ruta in archivos:
        with open(ruta, encoding='utf-8') as f:
            data = json.load(f)

        codigo = (data.get('codigo') or os.path.basename(ruta)).strip()
        nombre = (data.get('nombre') or codigo).strip()
        rama = data.get('rama')
        anio = data.get('anio')
        arts = data.get('articulos') or []

        print(
            'INSERT OR REPLACE INTO leyes (codigo, nombre, rama, anio, num_articulos) '
            f'VALUES ({esc(codigo)}, {esc(nombre)}, {esc(rama)}, '
            f'{anio if isinstance(anio, int) else "NULL"}, {len(arts)});'
        )
        total_leyes += 1

        for art in arts:
            numero = (art.get('numero_texto') or art.get('numero') or '').strip()
            if not numero:
                continue
            titulo = (art.get('titulo') or '').strip()
            seccion = (art.get('seccion_id') or '').strip()
            texto = texto_articulo(art)
            if not texto:
                continue
            print(
                'INSERT INTO articulos (ley_codigo, numero, titulo, texto, seccion) '
                f'VALUES ({esc(codigo)}, {esc(numero)}, {esc(titulo)}, '
                f'{esc(texto)}, {esc(seccion)});'
            )
            total_arts += 1

    print('COMMIT;')
    print(f'-- leyes: {total_leyes} | articulos: {total_arts}', file=__import__('sys').stderr)


if __name__ == '__main__':
    main()
