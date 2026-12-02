"""Envia a IndexNow las URLs de los sitemaps de penalexve.com.

Uso:
    python3 scripts/indexnow.py
Soporta Bing, Yandex, Seznam y Naver. Google NO soporta IndexNow.
"""
import json
import re
import sys
import urllib.request

KEY = 'penalex2026indexnow'
HOST = 'penalexve.com'
ENDPOINT = 'https://api.indexnow.org/indexnow'
SITEMAPS = [
    'https://penalexve.com/sitemap-leyes.xml',
    'https://penalexve.com/sitemap-blog.xml',
    'https://penalexve.com/sitemap-tribunales.xml',
    'https://penalexve.com/sitemap-jurisprudencia-1.xml',
    'https://penalexve.com/sitemap-jurisprudencia-2.xml',
]
LIMITE_POR_ENVIO = 10000


def urls_de_sitemap(url):
    try:
        req = urllib.request.Request(url, headers={'User-Agent': 'PenalexBot/1.0 (+https://penalexve.com)'})
        with urllib.request.urlopen(req, timeout=60) as r:
            xml = r.read().decode('utf-8', 'ignore')
        return re.findall(r'<loc>([^<]+)</loc>', xml)
    except Exception as e:
        print(f'  ✗ {url}: {e}', file=sys.stderr)
        return []


def enviar(urls):
    cuerpo = json.dumps({
        'host': HOST,
        'key': KEY,
        'keyLocation': f'https://{HOST}/{KEY}.txt',
        'urlList': urls,
    }).encode()
    req = urllib.request.Request(
        ENDPOINT, data=cuerpo,
        headers={'Content-Type': 'application/json; charset=utf-8'},
        method='POST',
    )
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception as e:
        print(f'  ✗ error: {e}', file=sys.stderr)
        return None


def main():
    todas = []
    for s in SITEMAPS:
        u = urls_de_sitemap(s)
        print(f'{s.split("/")[-1]}: {len(u)} URLs', file=sys.stderr)
        todas.extend(u)

    todas = sorted(set(todas))
    print(f'total: {len(todas)} URLs', file=sys.stderr)

    for i in range(0, len(todas), LIMITE_POR_ENVIO):
        lote = todas[i:i + LIMITE_POR_ENVIO]
        estado = enviar(lote)
        print(f'lote {i // LIMITE_POR_ENVIO + 1}: {len(lote)} URLs → HTTP {estado}', file=sys.stderr)


if __name__ == '__main__':
    main()
