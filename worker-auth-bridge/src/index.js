// penalex-auth-bridge: traduce la sesión de Firebase a una sesión de Supabase.
//
// Recibe el ID token de Firebase, lo verifica (RS256 contra los certificados
// públicos de Firebase) y firma un JWT de Supabase con la MISMA identidad
// (sub = uid de Firebase, rol authenticated). La app lo usa con
// `supabase.auth.signInWithToken(jwt)` para que Supabase sepa quién es el
// usuario y el RLS aplique las políticas por `auth.uid()`.
//
// También expone POST /buscar/semantica: búsqueda semántica sobre Qdrant
// Cloud (colecciones sentencias_chunks y doctrinas_vectores, 1024 dims,
// embeddings bge-m3 de Workers AI). Las credenciales de Qdrant y de
// Cloudflare viven SOLO aquí (secrets del worker); el APK nunca las ve.
//
// Env: FIREBASE_PROJECT_ID, SUPABASE_JWT_SECRET (auth).
// Env: QDRANT_URL, QDRANT_API_KEY, CF_AI_ACCOUNT_ID, CF_AI_API_KEY (semántica).
//   - QDRANT_URL: https://<cluster>.aws.cloud.qdrant.io:6333
//   - CF_AI_API_KEY: token de Workers AI (Bearer) para bge-m3.

const CERT_URL =
  'https://www.googleapis.com/robot/v1/metadata/x509/securetoken@system.gserviceaccount.com';

const MODELO_EMBEDDING = '@cf/baai/bge-m3';

import { servirHtmlConSeo } from './seo_jurisprudencia.js';
import { consultaJuridica, redactarEscrito } from './rag.js';
import { paginaBuscador } from './buscador_juridico.js';
import {
  servirPaginaLeyes,
  servirPaginaLey,
  servirPaginaArticulo,
  servirIndice,
} from './leyes_web.js';

let certsCache = { data: null, at: 0 };

function json(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}

// Log auxiliar (solo visible en las trazas del worker; sin secretos).
function debug(msg) {
  // eslint-disable-next-line no-console
  console.log('[super-buscador] ' + msg);
}

function b64urlToBytes(s) {
  const b = s.replace(/-/g, '+').replace(/_/g, '/');
  const padded = b + '='.repeat((4 - (b.length % 4)) % 4);
  const bin = atob(padded);
  return Uint8Array.from(bin, (c) => c.charCodeAt(0));
}

function decodePart(s) {
  return JSON.parse(new TextDecoder().decode(b64urlToBytes(s)));
}

function pemToSpki(pem) {
  const b64 = pem.replace(/-----[^-]+-----/g, '').replace(/\s+/g, '');
  return b64urlToBytes(b64.replace(/\+/g, '-').replace(/\//g, '_'));
}

async function getCerts() {
  if (certsCache.data && Date.now() - certsCache.at < 5 * 60 * 1000) {
    return certsCache.data;
  }
  const res = await fetch(CERT_URL);
  if (!res.ok) throw new Error('certificados Firebase HTTP ' + res.status);
  const data = await res.json();
  certsCache = { data, at: Date.now() };
  return data;
}

async function verifyFirebase(idToken, env) {
  const parts = idToken.split('.');
  if (parts.length !== 3) throw new Error('formato de token inválido');
  const header = decodePart(parts[0]);
  const payload = decodePart(parts[1]);
  const project = env.FIREBASE_PROJECT_ID;

  if (payload.aud !== project) throw new Error('aud no coincide con el proyecto');
  if (payload.iss !== 'https://securetoken.google.com/' + project) {
    throw new Error('iss no coincide con el proyecto');
  }
  if (typeof payload.exp !== 'number' || payload.exp * 1000 < Date.now()) {
    throw new Error('token expirado');
  }
  if (!payload.sub) throw new Error('token sin sub');

  const certs = await getCerts();
  const key = certs[header.kid];
  if (!key) throw new Error('kid desconocido (certificados rotados?)');

  const cryptoKey = await crypto.subtle.importKey(
    'spki',
    pemToSpki(key),
    { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' },
    false,
    ['verify'],
  );
  const ok = await crypto.subtle.verify(
    'RSASSA-PKCS1-v1_5',
    cryptoKey,
    b64urlToBytes(parts[2]),
    new TextEncoder().encode(parts[0] + '.' + parts[1]),
  );
  if (!ok) throw new Error('firma inválida');

  return {
    uid: payload.sub,
    email: payload.email ?? null,
    nombre: payload.name ?? null,
    foto: payload.picture ?? null,
  };
}

function b64urlJson(o) {
  return btoa(JSON.stringify(o))
    .replace(/=+$/, '')
    .replace(/\+/g, '-')
    .replace(/\//g, '_');
}

async function mintSupabaseJwt(user, env) {
  const secret = env.SUPABASE_JWT_SECRET;
  if (!secret || secret.length < 16) throw new Error('SUPABASE_JWT_SECRET no configurada');
  const now = Math.floor(Date.now() / 1000);
  const header = { alg: 'HS256', typ: 'JWT' };
  const payload = {
    sub: user.uid,
    aud: 'authenticated',
    role: 'authenticated',
    iat: now,
    exp: now + 3600,
    app_metadata: { provider: 'firebase', user_id: user.uid },
    user_metadata: {
      firebase: true,
      email: user.email,
      nombre: user.nombre,
      foto: user.foto,
    },
  };
  const data = b64urlJson(header) + '.' + b64urlJson(payload);
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(data));
  const sigB64 = btoa(String.fromCharCode(...new Uint8Array(sig)))
    .replace(/=+$/, '')
    .replace(/\+/g, '-')
    .replace(/\//g, '_');
  return data + '.' + sigB64;
}

// ---------------------------------------------------------------------------
// Búsqueda semántica (Qdrant + Workers AI bge-m3)
// ---------------------------------------------------------------------------

/** Genera el embedding 1024-d de un texto con Workers AI (bge-m3). */
async function generarEmbedding(env, texto) {
  // Endpoint NATIVO /ai/run/<model> (el /ai/v1/embeddings devolvía 404).
  const url =
    'https://api.cloudflare.com/client/v4/accounts/' +
    env.CF_AI_ACCOUNT_ID +
    '/ai/run/' +
    MODELO_EMBEDDING;
  const res = await fetch(url, {
    method: 'POST',
    headers: {
      Authorization: 'Bearer ' + env.CF_AI_API_KEY,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({ text: [texto] }),
  });
  if (!res.ok) throw new Error('embedding HTTP ' + res.status);
  const data = await res.json();
  // Formato nativo: { result: { data: [[...]] } } o { result: { shape, data } }.
  const r = data?.result ?? data;
  let vec = r?.data?.[0] ?? r?.data;
  if (Array.isArray(vec) && Array.isArray(vec[0])) vec = vec[0];
  if (!Array.isArray(vec) || typeof vec[0] !== 'number') {
    throw new Error('respuesta de embedding inválida');
  }
  return vec;
}

/** Consulta top-k de Qdrant con filtro opcional de payload. */
async function buscarQdrant(env, coleccion, vector, filtro, limite) {
  const body = { vector, limit: limite, with_payload: true };
  if (filtro) body.filter = filtro;
  const res = await fetch(
    env.QDRANT_URL.replace(/\/+$/, '') + '/collections/' + coleccion + '/points/search',
    {
      method: 'POST',
      headers: {
        'api-key': env.QDRANT_API_KEY,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify(body),
    },
  );
  if (!res.ok) throw new Error('Qdrant HTTP ' + res.status);
  return (await res.json())?.result ?? [];
}

/** Filtro de Qdrant por sala y/o año (payload string, igual que el scraper). */
function filtroPayload(sala, anio) {
  const must = [];
  if (sala) must.push({ key: 'sala', match: { value: sala } });
  if (anio) must.push({ key: 'anio', match: { value: String(anio) } });
  return must.length ? { must } : null;
}

/**
 * POST /buscar/semantica
 * Body: { query, categoria, sala?, anio?, limite? }
 *   categoria: 'sentencia' | 'jurisprudencia' | 'resolucion' | 'doctrina'
 * Devuelve: { resultados: [{ documento_id, score, texto_chunk, sala, anio,
 *   fuente, doctrina_id? }] }
 */
async function buscarSemantica(env, body) {
  const query = typeof body.query === 'string' ? body.query.trim().slice(0, 300) : '';
  if (!query) return { resultados: [] };

  const categoria = body.categoria === 'doctrina' ? 'doctrina' : body.categoria === 'articulo' ? 'articulo' : 'sentencia';
  const sala = typeof body.sala === 'string' ? body.sala.trim().toLowerCase() : '';
  const anio = body.anio != null ? String(body.anio) : '';
  const limite = Math.min(Math.max(parseInt(body.limite ?? '30', 10) || 30, 5), 60);

  // Colección según categoría: doctrinas a su colección; artículos de ley a
  // articulos_vectores (bge-m3, 1024 dims); el resto (sentencia,
  // jurisprudencia, resolución) viven en sentencias_chunks.
  const coleccion = categoria === 'doctrina' ? 'doctrinas_vectores'
    : categoria === 'articulo' ? 'articulos_vectores'
    : 'sentencias_chunks';

  const vector = await generarEmbedding(env, query);

  let hits;
  const filtro = filtroPayload(sala, anio);
  if (filtro) {
    try {
      hits = await buscarQdrant(env, coleccion, vector, filtro, limite);
    } catch (e) {
      // Qdrant exige un índice keyword para filtrar por payload; si aún no
      // existe (HTTP 400 "Index required but not found"), hacemos fallback:
      // búsqueda sin filtro con un lote mayor y filtramos localmente.
      debug('filtro Qdrant no disponible (' + e.message + '); fallback local');
      const bruto = await buscarQdrant(env, coleccion, vector, null, 60);
      hits = bruto
        .filter((h) => {
          const p = h.payload ?? {};
          if (sala && String(p.sala ?? '').toLowerCase() !== sala) return false;
          if (anio && String(p.anio ?? '') !== anio) return false;
          return true;
        })
        .slice(0, limite);
    }
  } else {
    hits = await buscarQdrant(env, coleccion, vector, null, limite);
  }

  // Devolver lo útil para el RRF en la app. Para artículos de ley se
  // incluyen los campos normativos (ley, articulo, titulo, texto).
  return {
    resultados: hits.map((h) => {
      const p = h.payload ?? {};
      return {
        documento_id: p.documento_id ?? null,
        doctrina_id: p.doctrina_id ?? null,
        score: h.score ?? 0,
        texto_chunk: p.texto_chunk ?? '',
        sala: p.sala ?? '',
        anio: p.anio ?? '',
        fuente: p.fuente ?? '',
        ley: p.ley ?? null,
        articulo: p.articulo ?? null,
        encabezado: p.encabezado ?? null,
        titulo: p.titulo ?? null,
      };
    }),
  };
}


/** Leyes en D1: catálogo, artículo puntual y búsqueda de texto completo. */
async function leyesD1(env, url) {
  const db = env.DB_LEYES;
  if (!db) return json(500, { error: 'D1 no configurado' });

  // GET /leyes
  if (url.pathname === '/leyes') {
    const { results } = await db
      .prepare('SELECT codigo, nombre, rama, anio, num_articulos FROM leyes ORDER BY nombre')
      .all();
    return json(200, { leyes: results || [] });
  }

  // GET /leyes/buscar?q=...&limite=8
  if (url.pathname === '/leyes/buscar') {
    const q = (url.searchParams.get('q') || '').trim();
    if (!q) return json(400, { error: 'falta q' });
    const limite = Math.min(Math.max(parseInt(url.searchParams.get('limite') || '8', 10) || 8, 1), 30);
    const { results } = await db
      .prepare(
        `SELECT a.ley_codigo, l.nombre AS ley, a.numero, a.titulo,
                snippet(articulos_fts, 0, '', '', '…', 24) AS extracto
         FROM articulos_fts
         JOIN articulos a ON a.id = articulos_fts.rowid
         JOIN leyes l ON l.codigo = a.ley_codigo
         WHERE articulos_fts MATCH ?
         ORDER BY bm25(articulos_fts)
         LIMIT ?`,
      )
      .bind(q, limite)
      .all();
    return json(200, { resultados: results || [] });
  }

  // GET /leyes/:codigo/:numero
  const m = url.pathname.match(/^\/leyes\/([^/]+)\/([^/]+)$/);
  if (m) {
    const codigo = decodeURIComponent(m[1]);
    const numero = decodeURIComponent(m[2]);
    const art = await db
      .prepare(
        `SELECT l.nombre AS ley, a.numero, a.titulo, a.texto, a.seccion
         FROM articulos a JOIN leyes l ON l.codigo = a.ley_codigo
         WHERE a.ley_codigo = ? AND a.numero = ? LIMIT 1`,
      )
      .bind(codigo, numero)
      .first();
    if (!art) return json(404, { error: 'artículo no encontrado' });
    return json(200, art);
  }

  return json(404, { error: 'ruta no encontrada' });
}


/** Doctrinas en D1: búsqueda de texto completo. */
async function doctrinasD1(env, url) {
  const db = env.DB_LEYES;
  if (!db) return json(500, { error: 'D1 no configurado' });
  if (url.pathname !== '/doctrinas/buscar') {
    return json(404, { error: 'no encontrado' });
  }
  const q = (url.searchParams.get('q') || '').trim();
  if (!q) return json(400, { error: 'falta q' });
  const limite = Math.min(Math.max(parseInt(url.searchParams.get('limite') || '8', 10) || 8, 1), 30);
  const { results } = await db
    .prepare(
      `SELECT d.titulo, d.autor, d.obra, d.pagina,
              snippet(doctrinas_fts, 0, '', '', '…', 30) AS extracto
       FROM doctrinas_fts
       JOIN doctrinas d ON d.id = doctrinas_fts.rowid
       WHERE doctrinas_fts MATCH ?
       ORDER BY bm25(doctrinas_fts)
       LIMIT ?`,
    )
    .bind(q, limite)
    .all();
  return json(200, { resultados: results || [] });
}

export default {
  async fetch(request, env) {
  // Bloquear rastreadores de IA que no aportan tráfico y saturan el Worker.
  const ua = (request.headers.get('user-agent') || '').toLowerCase();
  // ClaudeBot se deja pasar: indexar en IA es visibilidad para Penalex.
  // Solo se bloquean escaneos basura y rastreadores que no citan la fuente.
  if (
    ua.includes('seobilitybot') ||
    ua.includes('bytespider') ||
    ua.includes('wp-admin')
  ) {
    return new Response('Forbidden', { status: 403 });
  }

    const url = new URL(request.url);

    if (request.method === 'POST' && url.pathname === '/auth/bridge') {
      try {
        const body = await request.json();
        const idToken = typeof body.idToken === 'string' ? body.idToken : '';
        if (!idToken) return json(400, { error: 'idToken requerido' });
        const user = await verifyFirebase(idToken, env);
        const token = await mintSupabaseJwt(user, env);
        return json(200, { token });
      } catch (e) {
        return json(401, { error: 'token inválido: ' + e.message });
      }
    }

    if (request.method === 'GET' && url.pathname.startsWith('/doctrinas')) {
      try {
        return await doctrinasD1(env, url);
      } catch (e) {
        return json(500, { error: 'doctrinas falló: ' + e.message });
      }
    }

    if (request.method === 'GET' && url.pathname.startsWith('/leyes')) {
      try {
        return await leyesD1(env, url);
      } catch (e) {
        return json(500, { error: 'leyes falló: ' + e.message });
      }
    }

    if (request.method === 'POST' && url.pathname === '/buscar/semantica') {
      try {
        const body = await request.json();
        return json(200, await buscarSemantica(env, body));
      } catch (e) {
        return json(500, { error: 'semántica falló: ' + e.message });
      }
    }

    // POST /redactar — genera un escrito jurídico fundamentado con la base.
    if (request.method === 'POST' && url.pathname === '/redactar') {
      try {
        const body = await request.json();
        const r = await redactarEscrito(env, body, { generarEmbedding, buscarQdrant, debug });
        return json(r.error ? 400 : 200, r);
      } catch (e) {
        return json(500, { error: 'redactar falló: ' + e.message });
      }
    }

    // POST /consulta — pregunta en lenguaje natural a la base jurídica.
    // Devuelve respuesta redactada con citas [n] y las fuentes verificables.
    if (request.method === 'POST' && url.pathname === '/consulta') {
      try {
        const body = await request.json();
        const r = await consultaJuridica(env, body, {
          generarEmbedding,
          buscarQdrant,
          debug,
        });
        return json(r.error ? 400 : 200, r);
      } catch (e) {
        return json(500, { error: 'consulta falló: ' + e.message });
      }
    }

    // GET o HEAD (crawlers/validadores usan HEAD; responder igual que GET)
    const esLectura = request.method === 'GET' || request.method === 'HEAD';

    // Ruta canónica única de jurisprudencia: /sentencias.
    // La antigua /jurisprudencia (y sus detalles) redirige 301 para no romper
    // enlaces ni perder posicionamiento.
    if (
      (url.pathname === '/jurisprudencia' || url.pathname.startsWith('/jurisprudencia/')) &&
      (request.method === 'GET' || request.method === 'HEAD')
    ) {
      const destino = '/sentencias' + url.pathname.slice('/jurisprudencia'.length) + url.search;
      return Response.redirect(new URL(destino, url).toString(), 301);
    }

    if (esLectura && url.pathname === '/health') {
      return json(200, { ok: true });
    }

    // Buscador de jurisprudencia: página raíz /sentencias y /sentencias/.
    // (indexable: listado inicial SSR con enlaces a las sentencias
    // individuales, que son las páginas canónicas de contenido).
    if (esLectura && (url.pathname === '/sentencias' || url.pathname === '/sentencias/')) {
      try {
        const html = await paginaBuscador(env);
        return new Response(html, {
          headers: { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'public, max-age=300' },
        });
      } catch (e) {
        console.error('Buscador falló:', e.message);
        return json(500, { error: 'buscador falló: ' + e.message });
      }
    }

    // Sección /leyes: índice SPA (noindex), páginas de ley y de artículo
    // (indexables con SEO + JSON-LD Legislation).
    // 0) /leyes/indice.json → índice plano de artículos (para la SPA)
    if (esLectura && url.pathname === '/leyes/indice.json') {
      try {
        const res = await servirIndice(env, url);
        if (res) return res;
      } catch (e) {
        console.error('Leyes índice json falló:', e.message);
        return json(500, { error: 'leyes índice json falló: ' + e.message });
      }
    }
    // 1) /leyes y /leyes/ → índice
    if (esLectura && (url.pathname === '/leyes' || url.pathname === '/leyes/')) {
      try {
        const res = await servirPaginaLeyes(env, url);
        if (res) return res;
      } catch (e) {
        console.error('Leyes índice falló:', e.message);
        return json(500, { error: 'leyes índice falló: ' + e.message });
      }
    }
    // 2) /leyes/{slug}/articulos/{id} → artículo indexable
    if (esLectura && /^\/leyes\/[a-z0-9-]+\/articulos\/[a-z0-9-]+$/.test(url.pathname)) {
      try {
        const res = await servirPaginaArticulo(env, url);
        if (res) return res;
      } catch (e) {
        console.error('Leyes artículo falló:', e.message);
        return json(500, { error: 'leyes artículo falló: ' + e.message });
      }
    }
    // 3) /leyes/{slug} → ley indexable
    if (esLectura && /^\/leyes\/[a-z0-9-]+\/?$/.test(url.pathname)) {
      try {
        const res = await servirPaginaLey(env, url);
        if (res) return res;
      } catch (e) {
        console.error('Leyes ley falló:', e.message);
        return json(500, { error: 'leyes ley falló: ' + e.message });
      }
    }

    // SEO de jurisprudencia: sirve los HTML íntegros de R2 con metadatos
    // inyectados (title/meta/canonical/JSON-LD LegalCase).
    // Rutas: /sentencias/... (canónica) y /html/... (compatibilidad).
    if (esLectura && (url.pathname.startsWith('/sentencias/') || url.pathname.startsWith('/html/'))) {
      try {
        const res = await servirHtmlConSeo(env, url);
        if (res) return res;
      } catch (e) {
        console.error('SEO html falló:', e.message);
        return json(500, { error: 'seo falló: ' + e.message });
      }
    }

    // sitemap-tribunales.xml dinámico: lista los estados con tribunales desde
    // Supabase y genera las URLs del directorio SEO (/tribunales/[estado]).
    if (esLectura && url.pathname === '/sitemap-tribunales.xml') {
      try {
        const slug = (t) => t.toLowerCase()
          .normalize('NFD').replace(/[\u0300-\u036f]/g, '')
          .replace(/[^a-z0-9]+/g, '-').replace(/(^-|-$)/g, '');
        const resp = await fetch(
          `${env.SUPABASE_URL}/rest/v1/tribunales?select=estado`,
          {
            headers: {
              apikey: env.SUPABASE_ANON_KEY,
              Authorization: `Bearer ${env.SUPABASE_ANON_KEY}`,
            },
          },
        );
        const filas = resp.ok ? await resp.json() : [];
        const estados = [...new Set((filas || []).map((r) => r.estado).filter(Boolean))].sort();
        const urls = ['https://penalexve.com/tribunales'];
        for (const e of estados) {
          urls.push('https://penalexve.com/tribunales/' + slug(e));
        }
        const cuerpo = '<?xml version="1.0" encoding="UTF-8"?>\n' +
          '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n' +
          urls.map((u) => '  <url>\n    <loc>' + u + '</loc>\n    <changefreq>monthly</changefreq>\n    <priority>0.7</priority>\n  </url>').join('\n') +
          '\n</urlset>\n';
        const headers = { 'content-type': 'application/xml; charset=utf-8', 'cache-control': 'public, max-age=3600' };
        if (request.method === 'HEAD') return new Response(null, { headers, status: 200 });
        return new Response(cuerpo, { headers });
      } catch (e) {
        console.error('sitemap-tribunales falló:', e.message);
        return json(500, { error: 'sitemap-tribunales falló: ' + e.message });
      }
    }

    // sitemap-blog.xml se GENERA dinámicamente listando los artículos reales
    // del bucket (blog/articulos/*.html). Nunca hay que editarlo a mano.
    if (esLectura && url.pathname === '/sitemap-blog.xml') {
      try {
        const lista = await env.R2_JURISPRUDENCIA.list({ prefix: 'blog/articulos/', limit: 1000 });
        const urls = ['https://penalexve.com/articulos'];
        for (const o of lista.objects || []) {
          const m = o.key.match(/^blog\/articulos\/([^/]+)\.html$/);
          if (m && m[1] !== 'autor-jean-jazpe') urls.push('https://penalexve.com/articulos/' + m[1] + '.html');
        }
        urls.push('https://penalexve.com/autor/jean-jazpe');
        const cuerpo = '<?xml version="1.0" encoding="UTF-8"?>\n' +
          '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n' +
          urls.map(u => '  <url>\n    <loc>' + u + '</loc>\n    <changefreq>monthly</changefreq>\n    <priority>0.8</priority>\n  </url>').join('\n') +
          '\n</urlset>\n';
        const headers = { 'content-type': 'application/xml; charset=utf-8', 'cache-control': 'public, max-age=3600' };
        if (request.method === 'HEAD') return new Response(null, { headers, status: 200 });
        return new Response(cuerpo, { headers });
      } catch (e) {
        console.error('sitemap-blog dinámico falló:', e.message);
        return json(500, { error: 'sitemap-blog falló: ' + e.message });
      }
    }

    // robots.txt y sitemaps: se sirven desde el bucket (raíz), con su
    // content-type correcto, para que Google encuentre Allow /sentencias/.
    const archivosSeo = {
      '/robots.txt': ['robots.txt', 'text/plain; charset=utf-8'],
      '/sitemap.xml': ['sitemap.xml', 'application/xml; charset=utf-8'],
      '/sitemap-jurisprudencia-1.xml': ['sitemap-jurisprudencia-1.xml', 'application/xml; charset=utf-8'],
      '/sitemap-jurisprudencia-2.xml': ['sitemap-jurisprudencia-2.xml', 'application/xml; charset=utf-8'],
      '/sitemap-leyes.xml': ['sitemap-leyes.xml', 'application/xml; charset=utf-8'],
    };
    if (esLectura && archivosSeo[url.pathname]) {
      try {
        const [key, tipo] = archivosSeo[url.pathname];
        const obj = await env.R2_JURISPRUDENCIA.get(key);
        if (!obj) return json(404, { error: 'no encontrado' });
        const cuerpo = await obj.text();
        const headers = { 'content-type': tipo, 'cache-control': 'public, max-age=3600' };
        if (request.method === 'HEAD') {
          return new Response(null, { headers, status: 200 });
        }
        return new Response(cuerpo, { headers });
      } catch (e) {
        console.error('SEO archivo falló:', e.message);
        return json(500, { error: 'seo archivo falló: ' + e.message });
      }
    }

    // Blog Nulidad Absoluta: SOLO los artículos individuales y sus assets se
    // sirven desde R2 (prefijo blog/). El índice /articulos (SPA de la web)
    // NO se toca: las rutas aquí son específicas (*.html, portada-dolo-*,
    // estilos, logo, favicon) para no capturar las imágenes de la SPA.
    if (esLectura && (
      /^\/articulos\/[^/]+\.html$/.test(url.pathname) ||
      /^\/articulos\/portada-(dolo-eventual|nulidad|ia|alcabalas)\.(webp|png|jpg|jpeg)$/.test(url.pathname) ||
      url.pathname === '/autor/jean-jazpe' ||
      url.pathname === '/estilos/revista.css' ||
      url.pathname === '/logo-horizontal.png' ||
      url.pathname === '/favicon.png' || url.pathname === '/favicon.ico'
    )) {
      try {
        let key;
        const mHtml = url.pathname.match(/^\/articulos\/([^/]+\.html)$/);
        const mImg = url.pathname.match(/^\/articulos\/(portada-(?:dolo-eventual|nulidad|ia|alcabalas)\.(?:webp|png|jpg|jpeg))$/);
        if (mHtml) {
          key = 'blog/articulos/' + mHtml[1];
        } else if (mImg) {
          key = 'blog/articulos/' + mImg[1];
        } else if (url.pathname === '/autor/jean-jazpe') {
          key = 'blog/articulos/autor-jean-jazpe.html';
        } else {
          key = 'blog' + url.pathname;
        }
        const obj = await env.R2_JURISPRUDENCIA.get(key);
        if (!obj) return json(404, { error: 'no encontrado' });
        const headers = {
          'content-type': key.endsWith('.css') ? 'text/css; charset=utf-8'
            : key.endsWith('.webp') ? 'image/webp'
            : key.endsWith('.png') ? 'image/png'
            : key.endsWith('.jpg') || key.endsWith('.jpeg') ? 'image/jpeg'
            : key.endsWith('.ico') ? 'image/x-icon'
            : 'text/html; charset=utf-8',
          'cache-control': 'public, max-age=3600',
        };
        if (request.method === 'HEAD') return new Response(null, { headers, status: 200 });
        return new Response(await obj.arrayBuffer(), { headers });
      } catch (e) {
        console.error('Blog falló:', e.message);
        return json(500, { error: 'blog falló: ' + e.message });
      }
    }

    return json(404, { error: 'no encontrado' });
  },
};