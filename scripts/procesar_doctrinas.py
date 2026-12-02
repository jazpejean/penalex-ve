"""Extrae los .docx de data/ y genera el SQL de carga de doctrinas."""
import glob
import re
import sys
import zipfile

SALIDA = 'docs/migrations/d1_carga_doctrinas.sql'


def esc(v):
    if v is None:
        return 'NULL'
    return "'" + str(v).replace("'", "''") + "'"


def extraer_docx(ruta):
    z = zipfile.ZipFile(ruta)
    xml = z.read('word/document.xml').decode('utf-8', 'ignore')
    # Párrafos completos
    parrafos = re.findall(r'<w:p[ >].*?</w:p>', xml, re.S)
    lineas = []
    for p in parrafos:
        textos = re.findall(r'<w:t[^>]*>(.*?)</w:t>', p, re.S)
        linea = ''.join(textos).strip()
        if linea:
            lineas.append(linea)
    return '\n'.join(lineas)


def main():
    archivos = sorted(glob.glob('data/*.docx'))
    print(f'archivos: {len(archivos)}', file=sys.stderr)
    salida = []
    total = 0
    for ruta in archivos:
        texto = extraer_docx(ruta)
        if not texto:
            print(f'✗ sin texto: {ruta}', file=sys.stderr)
            continue
        titulo = ruta.split('/')[-1].replace('.docx', '').replace('_', ' ')
        # Trocear en bloques de ~6000 caracteres por párrafos.
        bloques = []
        actual = []
        largo = 0
        for linea in texto.split('\n'):
            actual.append(linea)
            largo += len(linea)
            if largo > 6000:
                bloques.append('\n'.join(actual))
                actual = []
                largo = 0
        if actual:
            bloques.append('\n'.join(actual))

        for i, bloque in enumerate(bloques):
            salida.append(
                'INSERT INTO doctrinas (titulo, autor, obra, pagina, texto, origen) '
                f"VALUES ({esc(titulo + (f' (parte {i+1})' if len(bloques) > 1 else ''))}, "
                f"'Penalex VE', {esc(titulo)}, {esc(str(i + 1))}, {esc(bloque)}, 'data');"
            )
            total += 1
        print(f'✓ {ruta.split("/")[-1][:45]}: {len(texto)} car, {len(bloques)} bloques', file=sys.stderr)

    with open(SALIDA, 'w', encoding='utf-8') as f:
        f.write('\n'.join(salida))
    print(f'OK: {total} bloques → {SALIDA}', file=sys.stderr)


if __name__ == '__main__':
    main()
