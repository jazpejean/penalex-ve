"""Normaliza la fecha de sentencias al formato dd-mm-aaaa (Venezuela).

Salida: /tmp/penalex_fechas/fechas_norm.json  [{id, fecha, fecha_norm}]
No usa IA. Solo regex y tabla de meses.
"""
import json
import os
import re
import sys
import time
import urllib.parse
import urllib.request

SALIDA_DIR = '/tmp/penalex_fechas'
PAGINA = 1000

MESES = {
    'enero': 1, 'febrero': 2, 'marzo': 3, 'abril': 4, 'mayo': 5, 'junio': 6,
    'julio': 7, 'agosto': 8, 'septiembre': 9, 'setiembre': 9, 'octubre': 10,
    'noviembre': 11, 'diciembre': 12,
}


def norm(texto):
    if not texto:
        return None
    t = texto.strip().lower()
    t = t.replace('de ', ' ').replace('.', ' ')
    t = re.sub(r'\s+', ' ', t).strip()

    # 1) dd-mm-aaaa o dd/mm/aaaa o dd.mm.aaaa
    m = re.match(r'^(\d{1,2})[-/.](\d{1,2})[-/.](\d{4})$', t)
    if m:
        d, mes, a = int(m.group(1)), int(m.group(2)), int(m.group(3))
        if 1 <= d <= 31 and 1 <= mes <= 12:
            return f'{d:02d}-{mes:02d}-{a:04d}'
        return None

    # 2) aaaa-mm-dd
    m = re.match(r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})$', t)
    if m:
        a, mes, d = int(m.group(1)), int(m.group(2)), int(m.group(3))
        if 1 <= d <= 31 and 1 <= mes <= 12:
            return f'{d:02d}-{mes:02d}-{a:04d}'
        return None

    # 3) "10 de abril de 2026" -> ya limpio "10 abril 2026"
    m = re.match(r'^(\d{1,2})\s+([a-záéíóúñ]+)\s+(\d{4})$', t)
    if m:
        d = int(m.group(1))
        mes = MESES.get(m.group(2))
        a = int(m.group(3))
        if mes and 1 <= d <= 31:
            return f'{d:02d}-{mes:02d}-{a:04d}'
        return None

    # 4) "abril 10 de 2026"
    m = re.match(r'^([a-záéíóúñ]+)\s+(\d{1,2})\s+(\d{4})$', t)
    if m:
        mes = MESES.get(m.group(1))
        d = int(m.group(2))
        a = int(m.group(3))
        if mes and 1 <= d <= 31:
            return f'{d:02d}-{mes:02d}-{a:04d}'
        return None

    # 5) solo año
    m = re.match(r'^(\d{4})$', t)
    if m:
        return f'01-01-{m.group(1)}'

    return None


def bajar_todo(base, key):
    filas = []
    offset = 0
    while True:
        url = f"{base}/rest/v1/sentencias?select=id,fecha&limit={PAGINA}&offset={offset}&order=id.asc"
        req = urllib.request.Request(url, headers={
            'apikey': key,
            'Authorization': f'Bearer {key}',
        })
        for intento in range(4):
            try:
                with urllib.request.urlopen(req, timeout=90) as r:
                    lote = json.loads(r.read().decode())
                break
            except Exception as e:
                print(f'  reintento offset {offset}: {e}', file=sys.stderr)
                time.sleep(4)
        else:
            print(f'  ✗ falló offset {offset}', file=sys.stderr)
            break
        if not lote:
            break
        filas.extend(lote)
        offset += PAGINA
        print(f'  {len(filas)} filas', file=sys.stderr)
    return filas


def main():
    base = os.environ.get('SUPABASE_URL', '')
    key = os.environ.get('SUPABASE_SERVICE_KEY', '')
    if not base or not key:
        print('faltan SUPABASE_URL / SUPABASE_SERVICE_KEY', file=sys.stderr)
        sys.exit(1)

    filas = bajar_todo(base, key)
    print(f'total: {len(filas)}', file=sys.stderr)

    ok = 0
    malas = []
    salida = []
    for x in filas:
        n = norm(x.get('fecha'))
        salida.append({'id': x['id'], 'fecha': x.get('fecha'), 'fecha_norm': n})
        if n:
            ok += 1
        else:
            malas.append(x.get('fecha'))

    os.makedirs(SALIDA_DIR, exist_ok=True)
    with open(f'{SALIDA_DIR}/fechas_norm.json', 'w', encoding='utf-8') as f:
        json.dump(salida, f, ensure_ascii=False)

    print(f'normalizadas: {ok}/{len(filas)}', file=sys.stderr)
    from collections import Counter
    for v, c in Counter(malas).most_common(8):
        print(f'  sin parsear: {v!r} x{c}', file=sys.stderr)


if __name__ == '__main__':
    main()
