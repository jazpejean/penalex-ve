/// Servicio RAG (Retrieval-Augmented Generation).
///
/// Recupera jurisprudencia REAL del TSJ desde Supabase y la convierte en:
/// - Contexto para prompts de IA (chat legal, redactor).
/// - Fuentes citables ([MessageSource]) para el chat legal.
/// - Listas de sentencias para el módulo de "relacionadas" en leyes.
library;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'dart:convert';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/chat_message.dart';
import '../models/sentencia_model.dart';
import '../pages/glosario_screen.dart';
import 'jurisprudencia_service.dart';

class RAGService {
  RAGService._();

  static final JurisprudenciaService _jurisprudenciaService =
      JurisprudenciaService();

  /// Busca jurisprudencias reales del TSJ relevantes a una consulta en Supabase.
  ///
  /// Internamente usa búsqueda semántica (DeepSeek) + fulltext + fallback `ilike`.
  /// Nunca lanza excepción: ante cualquier error devuelve una lista vacía.
  static Future<List<SentenciaModel>> buscarJurisprudenciaRelevante({
    required String consulta,
    int limit = 5,
    String? salaFiltro,
  }) async {
    if (consulta.trim().isEmpty) return [];

    try {
      final sentencias = await _jurisprudenciaService.buscarEnSupabase(
        textoBusqueda: consulta.trim(),
        tipoFiltro: 'sentencias',
        salaFiltro: salaFiltro,
        limit: limit,
      );

      // Descartar resultados sin número de sentencia (poco útiles como cita).
      final utiles = sentencias
          .where((s) => s.numeroSentencia.isNotEmpty && s.numeroSentencia != 'null')
          .take(limit)
          .toList();

      // Combinar SIEMPRE texto + semántico: el fulltext puede traer
      // coincidencias parciales irrelevantes y el útil estar en Qdrant.
      final semanticas = await _buscarEnWorkerSemantico(consulta, limit);
      // Si el semántico encontró, se usan SOLO esas: son relevantes por
      // significado. El fulltext suele traer coincidencias parciales que el
      // modelo cita como si fueran del tema (ruido impertinente).
      if (semanticas.isNotEmpty) return semanticas;
      return utiles;
    } catch (e) {
      debugPrint('❌ RAGService.buscarJurisprudenciaRelevante: $e');
      return [];
    }
  }

  /// Formatea una lista de sentencias como bloque de contexto para prompts.
  static String construirContextoJurisprudencial(List<SentenciaModel> sentencias) {
    if (sentencias.isEmpty) return '';

    final buffer = StringBuffer();
    for (var i = 0; i < sentencias.length; i++) {
      buffer.writeln(_formatearSentencia(sentencias[i], i + 1));
    }
    return buffer.toString().trim();
  }


  /// Traduce la abreviatura de la sala a su nombre completo.
  static String salaLegible(String sala) {
    switch (sala.toLowerCase().trim()) {
      case 'scon':
        return 'Sala Constitucional';
      case 'scp':
        return 'Sala de Casación Penal';
      case 'scc':
        return 'Sala de Casación Civil';
      case 'scs':
        return 'Sala de Casación Social';
      case 'spa':
        return 'Sala Político Administrativa';
      case 'se':
        return 'Sala Electoral';
      case 'sp':
        return 'Sala Plena';
      default:
        return sala;
    }
  }

  /// Convierte sentencias reales en fuentes citables para el chat.
  static List<MessageSource> construirFuentes(List<SentenciaModel> sentencias) {
    return sentencias.map((s) {
      final contenido = _contenidoUtil(s);
      final url = _urlUtil(s);
      return MessageSource(
        type: SourceType.jurisprudencia,
        title: 'Sentencia Nº ${s.numeroSentencia}',
        reference:
            '${salaLegible(s.sala)} · Ponente: ${s.ponente} · ${s.fechaSentencia}',
        url: url,
        excerpt: contenido.length > 300
            ? '${contenido.substring(0, 300)}...'
            : contenido,
      );
    }).toList();
  }

  /// Conveniencia: recupera sentencias + contexto + fuentes en una sola llamada.
  static Future<
      ({
        List<SentenciaModel> sentencias,
        String contexto,
        List<MessageSource> fuentes,
      })> obtenerContextoYFuentes({
    required String consulta,
    int limit = 5,
    String? salaFiltro,
  }) async {
    // Ahora incluye doctrinas + glosario (toda la base como fundamento).
    final completo = await obtenerContextoCompleto(
      consulta: consulta,
      limit: limit,
      salaFiltro: salaFiltro,
    );
    return (
      sentencias: completo.sentencias,
      contexto: completo.contexto,
      fuentes: completo.fuentes,
    );
  }


  /// Busca doctrinas (criterios de la Sala extraídos por IA) relevantes.
  /// Nunca lanza: ante cualquier error devuelve una lista vacía.
  static Future<List<Map<String, dynamic>>> buscarDoctrinasRelevantes({
    required String consulta,
    int limit = 5,
  }) async {
    if (consulta.trim().isEmpty) return [];
    try {
      return await _jurisprudenciaService.buscarDoctrinas(
        textoBusqueda: consulta.trim(),
        limit: limit,
      );
    } catch (e) {
      debugPrint('❌ RAGService.buscarDoctrinasRelevantes: $e');
      return [];
    }
  }

  /// Formatea doctrinas como bloque de contexto para prompts.
  static String construirContextoDoctrinal(List<Map<String, dynamic>> doctrinas) {
    if (doctrinas.isEmpty) return '';
    final buffer = StringBuffer();
    for (var i = 0; i < doctrinas.length; i++) {
      final d = doctrinas[i];
      final texto = _limpio((d['texto_ratio'] ?? '').toString());
      final evidencia = _limpio((d['parrafo_evidencia'] ?? '').toString());
      final instrumento = _limpio((d['instrumento'] ?? '').toString());
      final art = _limpio((d['articulo_numero'] ?? '').toString());
      final tipo = _limpio((d['tipo'] ?? '').toString());
      final refCitada = _limpio((d['referencia_citada'] ?? '').toString());
      buffer
        ..writeln('DOCTRINA ${i + 1}:')
        ..writeln('- Criterio: $texto')
        ..writeln('- Instrumento: ${instrumento}${art.isNotEmpty ? ' · Art. $art' : ''}');
      if (tipo.isNotEmpty) buffer.writeln('- Tipo: $tipo');
      // Referencia EXACTA de la sentencia citada (verificada en el scraper):
      // el redactor debe citarla TAL CUAL, sin inventar número/fecha/ponente.
      if (refCitada.isNotEmpty) {
        buffer.writeln('- Sentencia citada (fuente del criterio): $refCitada');
      }
      if (evidencia.isNotEmpty) {
        final corta = evidencia.length > 700 ? '${evidencia.substring(0, 700)}...' : evidencia;
        buffer.writeln('- Cita textual: "$corta"');
      }
      buffer.writeln('- Sentencia origen: ${d['sentencia_id']}');
    }
    return buffer.toString().trim();
  }

  /// Convierte doctrinas en fuentes citables para el chat.
  static List<MessageSource> construirFuentesDoctrinas(
      List<Map<String, dynamic>> doctrinas) {
    return doctrinas.map((d) {
      final texto = _limpio((d['texto_ratio'] ?? '').toString());
      final instrumento = _limpio((d['instrumento'] ?? '').toString());
      final art = _limpio((d['articulo_numero'] ?? '').toString());
      return MessageSource(
        type: SourceType.doctrina,
        title: 'Criterio de la Sala${art.isNotEmpty ? ' · Art. $art' : ''}',
        reference: instrumento.isNotEmpty ? instrumento : 'Criterio de la Sala',
        excerpt: texto.length > 300 ? '${texto.substring(0, 300)}...' : texto,
      );
    }).toList();
  }

  /// Busca citas a DOCTRINA ACADÉMICA (autor/obra/página) relevantes a la
  /// consulta. Nunca lanza: ante cualquier error devuelve [].
  static Future<List<Map<String, dynamic>>> buscarDoctrinasAcademicasRelevantes({
    required String consulta,
    int limit = 5,
  }) async {
    if (consulta.trim().isEmpty) return [];
    try {
      return await _jurisprudenciaService.buscarDoctrinasAcademicas(
        textoBusqueda: consulta.trim(),
        limit: limit,
      );
    } catch (e) {
      debugPrint('❌ RAGService.buscarDoctrinasAcademicasRelevantes: $e');
      return [];
    }
  }

  /// Formatea citas de DOCTRINA ACADÉMICA (autor/obra/página) como bloque de
  /// contexto para prompts, con instrucciones anti-alucinación: el redactor
  /// debe citar SOLO el autor/obra/página que aparezca aquí, nunca inventar.
  static String construirContextoDoctrinasAcademicas(
      List<Map<String, dynamic>> citas) {
    if (citas.isEmpty) return '';
    final buffer = StringBuffer();
    for (var i = 0; i < citas.length; i++) {
      final c = citas[i];
      final autor = _limpio((c['autor'] ?? '').toString());
      final obra = _limpio((c['obra'] ?? '').toString());
      final pagina = _limpio((c['pagina'] ?? '').toString());
      final evidencia = _limpio((c['parrafo_evidencia'] ?? '').toString());
      buffer
        ..writeln('DOCTRINA ACADÉMICA ${i + 1}:')
        ..writeln('- Autor: ${autor.isEmpty ? '(no indicado)' : autor}')
        ..writeln('- Obra: ${obra.isEmpty ? '(no indicada)' : obra}');
      if (pagina.isNotEmpty) buffer.writeln('- Página: $pagina');
      if (evidencia.isNotEmpty) {
        final corta = evidencia.length > 700
            ? '${evidencia.substring(0, 700)}...'
            : evidencia;
        buffer.writeln('- Cita textual de la sentencia: "$corta"');
      }
      final sentenciaOrigen = _limpio((c['sentencia_id'] ?? '').toString());
      if (sentenciaOrigen.isNotEmpty) {
        buffer.writeln('- Sentencia origen: $sentenciaOrigen');
      }
    }
    return buffer.toString().trim();
  }

  /// Convierte citas de DOCTRINA ACADÉMICA en fuentes citables para el chat.
  static List<MessageSource> construirFuentesDoctrinasAcademicas(
      List<Map<String, dynamic>> citas) {
    return citas.map((c) {
      final autor = _limpio((c['autor'] ?? '').toString());
      final obra = _limpio((c['obra'] ?? '').toString());
      final pagina = _limpio((c['pagina'] ?? '').toString());
      final evidencia = _limpio((c['parrafo_evidencia'] ?? '').toString());
      final titulo = obra.isNotEmpty
          ? '${autor.isNotEmpty ? '$autor — ' : ''}$obra'
          : (autor.isNotEmpty ? autor : 'Cita doctrinal');
      return MessageSource(
        type: SourceType.doctrina,
        title: titulo,
        reference: pagina.isNotEmpty ? pagina : 'Cita doctrinal',
        excerpt: evidencia.length > 300
            ? '${evidencia.substring(0, 300)}...'
            : evidencia,
      );
    }).toList();
  }

  /// Términos del glosario que coinciden con la consulta (definiciones).
  static List<Map<String, String>> buscarGlosarioRelevante(String consulta) {
    if (consulta.trim().isEmpty) return [];
    final lower = consulta.toLowerCase();
    final terminos = GlosarioScreen.terminos;
    return terminos
        .where((t) =>
            (t['term'] ?? '').toLowerCase().contains(lower) ||
            lower.contains((t['term'] ?? '').toLowerCase()) ||
            (t['definition'] ?? '').toLowerCase().contains(lower))
        .take(4)
        .toList();
  }

  /// Bloque de contexto con definiciones del glosario que aplican.
  static String construirContextoGlosario(List<Map<String, String>> terminos) {
    if (terminos.isEmpty) return '';
    final buffer = StringBuffer();
    for (var i = 0; i < terminos.length; i++) {
      final ref = (terminos[i]['reference'] ?? '').trim();
      final sufijo = ref.isNotEmpty ? ' (Fuente: $ref)' : '';
      buffer.writeln(
          'GLOSARIO ${i + 1}: ${terminos[i]['term']} — ${terminos[i]['definition']}$sufijo');
    }
    return buffer.toString().trim();
  }

  /// Conveniencia: contexto y fuentes de la consulta usando TODA la base:
  /// jurisprudencia (sentencias) + doctrinas + glosario + doctrina académica.
  static Future<
      ({
        List<SentenciaModel> sentencias,
        List<Map<String, dynamic>> doctrinas,
        List<Map<String, dynamic>> doctrinasAcademicas,
        String contexto,
        List<MessageSource> fuentes,
      })> obtenerContextoCompleto({
    required String consulta,
    int limit = 5,
    String? salaFiltro,
  }) async {
    final sentencias = await buscarJurisprudenciaRelevante(
      consulta: consulta,
      limit: limit,
      salaFiltro: salaFiltro,
    );
    final doctrinas = await buscarDoctrinasRelevantes(
      consulta: consulta,
      limit: limit,
    );
    final doctrinasAcademicas = await buscarDoctrinasAcademicasRelevantes(
      consulta: consulta,
      limit: limit,
    );
    final glosario = buscarGlosarioRelevante(consulta);

    final bloques = <String>[
      construirContextoJurisprudencial(sentencias),
      construirContextoDoctrinal(doctrinas),
      construirContextoDoctrinasAcademicas(doctrinasAcademicas),
      construirContextoGlosario(glosario),
    ].where((b) => b.isNotEmpty);

    return (
      sentencias: sentencias,
      doctrinas: doctrinas,
      doctrinasAcademicas: doctrinasAcademicas,
      contexto: bloques.join('\n\n'),
      fuentes: [
        ...construirFuentes(sentencias),
        ...construirFuentesDoctrinas(doctrinas),
        ...construirFuentesDoctrinasAcademicas(doctrinasAcademicas),
      ],
    );
  }

  /// Texto corto y útil de una sentencia (resumen IA > extracto > decisión).
  static String _contenidoUtil(SentenciaModel s) {
    final criterio = s.ratioDecidendi.trim();
    if (criterio.isNotEmpty && criterio != 'null') {
      return criterio.length > 700 ? criterio.substring(0, 700) : criterio;
    }
    final resumen = s.resumen.trim();
    if (resumen.isNotEmpty && resumen != 'null') {
      return resumen.length > 700 ? resumen.substring(0, 700) : resumen;
    }
    final extracto = s.extracto.trim();
    if (extracto.isNotEmpty && extracto != 'null') {
      return extracto.length > 700 ? extracto.substring(0, 700) : extracto;
    }
    return s.delito.trim();
  }

  /// URL para abrir la sentencia, priorizando las copias propias en R2
  /// (estables) antes que el servidor del TSJ (que suele tener fallas).
  static String? _urlUtil(SentenciaModel s) {
    final url = s.urlParaVer;
    return url.isEmpty ? null : url;
  }

  static String _formatearSentencia(SentenciaModel s, int indice) {
    final criterio = _limpio(s.ratioDecidendi);
    final resumen = _limpio(s.resumen);
    final extracto = _limpio(s.extracto);

    final buffer = StringBuffer()
      ..writeln('JURISPRUDENCIA $indice:')
      ..writeln('- Nº de sentencia: ${s.numeroSentencia}')
      ..writeln('- Sala: ${salaLegible(s.sala)}')
      ..writeln('- Ponente: ${s.ponente}')
      ..writeln('- Fecha: ${s.fechaSentencia}')
      ..writeln('- Delito/Tema: ${s.delito}');

    if (criterio.isNotEmpty) {
      final corto = criterio.length > 900 ? '${criterio.substring(0, 900)}...' : criterio;
      buffer.writeln('- CRITERIO DE LA SALA (ratio decidendi): $corto');
    } else if (resumen.isNotEmpty) {
      final corto = resumen.length > 900 ? '${resumen.substring(0, 900)}...' : resumen;
      buffer.writeln('- CRITERIO DE LA SALA: $corto');
    }
    if (extracto.isNotEmpty) {
      final cita = extracto.length > 700 ? '${extracto.substring(0, 700)}...' : extracto;
      buffer.writeln('- CITA TEXTUAL: "$cita"');
    }

    return buffer.toString();
  }

  static String _limpio(String v) {
    final t = v.trim();
    return (t.isEmpty || t == 'null') ? '' : t;
  }

  /// Recupera sentencias por significado desde el worker (Qdrant) y las
  /// hidrata desde Supabase. Devuelve [] si no hay worker o falla.
  static Future<List<SentenciaModel>> _buscarEnWorkerSemantico(
    String consulta,
    int limit,
  ) async {
    final String url = dotenv.env['BRIDGE_URL'] ?? '';
    if (url.isEmpty) return [];
    try {
      final http.Response res = await http
          .post(
            Uri.parse('$url/buscar/semantica'),
            headers: <String, String>{'Content-Type': 'application/json'},
            body: jsonEncode(<String, dynamic>{
              'query': consulta,
              'categoria': 'sentencia',
              'limite': limit * 3,
            }),
          )
          .timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) return [];

      final Map<String, dynamic> data =
          jsonDecode(res.body) as Map<String, dynamic>;
      final List<dynamic> resultados =
          (data['resultados'] as List<dynamic>?) ?? <dynamic>[];

      final List<String> ids = <String>[];
      for (final dynamic r in resultados) {
        final String? id = (r as Map<String, dynamic>)['documento_id'] as String?;
        if (id != null && id.isNotEmpty && !ids.contains(id)) ids.add(id);
      }
      if (ids.isEmpty) return [];

      final List<dynamic> filas = await Supabase.instance.client
          .from('sentencias')
          .select('*')
          .inFilter('id', ids);

      // Respetar el orden de relevancia que devolvió el worker: Supabase
      // devuelve las filas en orden arbitrario y perdíamos las correctas.
      final Map<String, Map<String, dynamic>> porId =
          <String, Map<String, dynamic>>{};
      for (final dynamic f in filas) {
        final Map<String, dynamic> fila = f as Map<String, dynamic>;
        porId[fila['id'].toString()] = fila;
      }

      final List<SentenciaModel> ordenadas = <SentenciaModel>[];
      for (final String id in ids) {
        final Map<String, dynamic>? fila = porId[id];
        if (fila == null) continue;
        final SentenciaModel s = SentenciaModel.fromSupabase(fila);
        if (s.numeroSentencia.isNotEmpty && s.numeroSentencia != 'null') {
          ordenadas.add(s);
        }
      }
      return ordenadas.take(limit).toList();
    } catch (e) {
      debugPrint('⚠️ RAG semántico (worker) falló: $e');
      return [];
    }
  }

}
