import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../models/document_template.dart';
import 'template_service.dart';
import 'ai_service.dart';
import 'ai_analytics_service.dart';
import 'rag_service.dart';
import 'leyes_rag_service.dart';
import 'leyes_repositorio_service.dart';
import 'catalogo_documentos.dart';
import 'package:flutter/services.dart';

class DocumentChatService {
  final TemplateService _templateService = TemplateService();

  String _currentTemplateId = '';
  String _procesalPhase = '';
  Map<String, String> _collectedData = {};
  List<TemplateField> _remainingFields = [];
  int _currentFieldIndex = 0;

  // Flujo por catálogo (lenguaje natural + requisitos legales)
  TipoDocumentoLegal? _tipoActivo;
  List<int> _datosPendientes = [];
  String _requisitosTexto = '';

  /// Último documento generado (para guardarlo en el historial).
  String? _ultimoDocumento;
  String? _ultimoTitulo;
  String? get ultimoDocumento => _ultimoDocumento;
  String? get ultimoTitulo => _ultimoTitulo;

  /// Genera un documento a partir de una indicación libre (sin catálogo).

  /// Doctrinas académicas relevantes para fundamentar el escrito.
  Future<String> _obtenerDoctrinasContexto(String consulta) async {
    try {
      final doctrinas =
          await RAGService.buscarDoctrinasAcademicasRelevantes(consulta: consulta, limit: 3);
      if (doctrinas.isEmpty) return '';
      final buffer = StringBuffer();
      for (final d in doctrinas) {
        final autor = (d['autor'] ?? '').toString();
        final obra = (d['obra'] ?? '').toString();
        final pagina = (d['pagina'] ?? '').toString();
        final cita = (d['cita'] ?? d['texto'] ?? '').toString();
        if (cita.isEmpty) continue;
        buffer.writeln('- ${autor.isNotEmpty ? '$autor, ' : ''}'
            '${obra.isNotEmpty ? '$obra' : ''}'
            '${pagina.isNotEmpty ? ', p. $pagina' : ''}: "$cita"');
      }
      return buffer.toString().trim();
    } catch (e) {
      debugPrint('⚠️ Doctrinas no disponibles: $e');
      return '';
    }
  }

  /// Carga los artículos relevantes de la Ley de Violencia desde el asset
  /// (texto vigente), porque esa ley no está indexada en Qdrant.
  Future<String> _obtenerLodDesdeAssets(
      {List<String> numeros = const <String>[]}) async {
    try {
      final String crudo = await rootBundle.loadString(
          'assets/data/leyes/ley_organica_sobre_el_derecho_de_las_mujeres_a_una_vida_libre_de_violencia_2021.json');
      final Map<String, dynamic> data =
          jsonDecode(crudo) as Map<String, dynamic>;
      final List<dynamic> arts =
          (data['articulos'] as List<dynamic>?) ?? <dynamic>[];
      final StringBuffer buffer = StringBuffer();
      for (final dynamic a in arts) {
        final Map<String, dynamic> art = a as Map<String, dynamic>;
        final String num =
            (art['numero_texto'] ?? art['numero'] ?? '').toString().trim();
        if (numeros.isNotEmpty && !numeros.contains(num)) continue;
        final String titulo = (art['titulo'] ?? '').toString().trim();
        final List<dynamic> parrafos =
            (art['parrafos'] as List<dynamic>?) ?? <dynamic>[];
        final String texto = parrafos
            .map((dynamic p) =>
                ((p as Map<String, dynamic>)['texto'] ?? '').toString())
            .join('\n')
            .trim();
        if (texto.isEmpty) continue;
        buffer.writeln('Artículo $num. $titulo');
        buffer.writeln(texto);
        buffer.writeln();
      }
      return buffer.toString().trim();
    } catch (e) {
      debugPrint('⚠️ No se pudo leer la Ley de Violencia: $e');
      return '';
    }
  }

  Future<String> _generarDocumentoLibre(String userMessage) async {
    _ultimoDocumento = null;
    _ultimoTitulo = null;
    final consulta =
        userMessage.length > 500 ? userMessage.substring(0, 500) : userMessage;
    final contextoLegal = await _obtenerLeyesContexto(consulta);
    final contextoJurisprudencial =
        await _obtenerJurisprudenciaContexto(consulta);
    final contextoDoctrinal = await _obtenerDoctrinasContexto(consulta);

    // La Ley de Violencia no está en Qdrant: se lee del asset para citarla
    // con su texto vigente y no de memoria.
    final String contextoLod = await _obtenerLodDesdeAssets(
        numeros: const <String>['39', '42', '43', '53', '56', '109']);

    final prompt = 'Redacta un escrito legal venezolano EXTENSO y FUNDAMENTADO. '
        'GUÍA DE VICIOS EN VIOLENCIA DE GÉNERO (apelación de absolutoria): '
        'busca y desarrolla al menos estos frentes: '
        '(1) SILENCIO DE PRUEBA: omisión de valorar el informe psicológico, el '
        'reconocimiento médico legal o testigos que corroboran; '
        '(2) VALORACIÓN ARBITRARIA DEL TESTIMONIO: descartar a la víctima por '
        'contradicciones menores sin analizar persistencia en la incriminación '
        'ni corroboraciones; '
        '(3) FALTA DE PERSPECTIVA DE GÉNERO: no aplicar la Ley Orgánica ni la '
        'jurisprudencia de la Sala Constitucional (sentencia 486/2010) sobre '
        'juzgar con enfoque de género; '
        '(4) ERRÓNEA APLICACIÓN DEL IN DUBIO PRO REO: resolver la duda con '
        'inferencias (celos, motivación espuria) en lugar de hechos probados; '
        '(5) FALTA DE PRONUNCIAMIENTO sobre la violencia física y psicológica '
        'cuando la acusación comprende varios delitos; '
        '(6) CONTRADICCIÓN O ILOGICIDAD en la motivación.\n\n'
        
        'PROHIBIDO EL RELLENO: no incluyas meta-comentarios como "ADVERTENCIA '
        'PRELIMINAR DEL ANALISTA", "Se advierte", "Debe distinguirse", "Es '
        'importante señalar" ni explicaciones sobre cómo redactaste. El escrito '
        'empieza con la identificación del tribunal y las partes, y termina con '
        'el petitorio. Nada más.\n'
        'MÍNIMO TRES VICIOS: un recurso de apelación contra una sentencia '
        'absolutoria debe atacar al menos tres frentes (por ejemplo: falta de '
        'motivación, incongruencia, valoración arbitraria de pruebas, errónea '
        'aplicación de la norma, quebrantamiento de formas sustanciales). Si la '
        'sentencia solo tiene uno, explica por qué los demás no aplican.\n\n'
        
        'REGLA IMPERATIVA SOBRE EL LAPSO: si el caso es de VIOLENCIA DE GÉNERO, '
        'el recurso de apelación se interpone dentro de los TRES (3) DÍAS '
        'HÁBILES siguientes a la notificación, conforme al ARTÍCULO 109 de la '
        'Ley Orgánica sobre el Derecho de las Mujeres a una Vida Libre de '
        'Violencia. ESTÁ PROHIBIDO citar el artículo 445 del Código Orgánico '
        'Procesal Penal o el lapso de diez días en casos de violencia de '
        'género. No cites el artículo 454 (casación) en un recurso de '
        'apelación. En otras materias, usa el artículo 445 con sus diez días.\n\n'
        
        'No resumas y no escribas tres párrafos: un recurso de apelación '
        'desarrolla cada vicio en su propio capítulo.\n\n'
        'MÉTODO OBLIGATORIO:\n'
        '1. Analiza el texto de la sentencia y encuentra sus puntos débiles: '
        'falta o insuficiencia de motivación, incongruencia, valoración '
        'arbitraria de pruebas, errónea aplicación o inaplicación de una norma, '
        'quebrantamiento de formas sustanciales.\n'
        '2. Para cada vicio, TRANSCRIBE el extracto textual de la sentencia que '
        'lo evidencia (entre comillas) y explica por qué es un vicio.\n'
        '3. Funda cada vicio con la norma aplicable (ley especial primero), '
        'jurisprudencia del TSJ (sala, número, fecha y ponente) y doctrina '
        '(autor, obra y página) tomadas de las fuentes entregadas.\n'
        '4. Usa la terminología correcta (imputado en control, acusado en '
        'juicio, penado en ejecución).\n'
        '5. Estructura: identificación, legitimación, oportunidad con el lapso '
        'correcto, antecedentes, vicios (uno por capítulo con su fundamento), '
        'petitorio.\n'
        '6. Al final incluye un bloque de CIERRE Y FIRMA con: lugar y fecha, '
        'nombre del profesional, número de Inpreabogado y el espacio para la '
        'firma ("____________________").\n'
        '7. Extensión mínima: 3.000 palabras (unas 10 páginas). Desarrolla '
        'cada vicio con su fundamento, extractos y jurisprudencia; no resumas. '
        'No dejes marcadores [Completar]: si '
        'falta un dato, indícalo al final en DATOS FALTANTES.\n\n'
        'INDICACIÓN: $userMessage\n\n'
        '${contextoLegal.isNotEmpty ? 'LEYES: $contextoLegal\n\n' : ''}'
        '${contextoJurisprudencial.isNotEmpty ? 'JURISPRUDENCIA: $contextoJurisprudencial\n\n' : ''}'
        '${contextoDoctrinal.isNotEmpty ? 'DOCTRINA: $contextoDoctrinal\n\n' : ''}'
        '${contextoLod.isNotEmpty ? 'LEY DE VIOLENCIA (texto vigente): $contextoLod\n\n' : ''}';

    final documento = await _askAI(prompt);
    _ultimoDocumento = documento;
    _ultimoTitulo = 'Documento Legal';
    return '✅ Documento generado:\n\n'
        '━━━━━━━━━━━━━━━━━━━━━━\n\n'
        '$documento\n\n'
        '━━━━━━━━━━━━━━━━━━━━━━\n\n'
        '⚠️ Revísalo y pídeme los cambios que quieras.';
  }

  Future<String> startDocumentCreation(String userMessage) async {
    _ultimoDocumento = null;
    _ultimoTitulo = null;

    // 1. Clasificación por lenguaje natural (catálogo + requisitos del COPP)
    final tipoCatalogo = CatalogoDocumentos.clasificar(userMessage);
    if (tipoCatalogo != null) {
      // Si el usuario ya describió el caso con detalle, generar el escrito
      // de una vez. Preguntar campo por campo cuando ya dio el contexto es
      // lo que hacía inútil el redactor.
      final palabras = userMessage.trim().split(RegExp(r'\s+')).length;
      if (palabras >= 12) {
        return await _generarDocumentoLibre(userMessage);
      }
      return await _iniciarDocumentoCatalogo(tipoCatalogo,
          promptOriginal: userMessage);
    }

    // 2. Buscar template JSON por palabras clave
    final templates = _templateService.getAllTemplates();
    DocumentTemplate? selectedTemplate;

    // Buscar coincidencias por palabras clave
    final messageLower = userMessage.toLowerCase();
    for (final template in templates) {
      final templateNameLower = template.name.toLowerCase();
      if (messageLower.contains(templateNameLower) ||
          templateNameLower.contains(messageLower)) {
        selectedTemplate = template;
        break;
      }
    }

    // Si no encuentra coincidencia directa, usar palabras clave comunes
    if (selectedTemplate == null) {
      if (messageLower.contains('acusatorio') ||
          messageLower.contains('acusación')) {
        selectedTemplate = templates.firstWhere(
          (t) => t.name.contains('Acusatorio'),
          orElse: () => templates.first,
        );
      } else if (messageLower.contains('apelación') ||
          messageLower.contains('recurso')) {
        selectedTemplate = templates.firstWhere(
          (t) => t.name.contains('Apelación'),
          orElse: () => templates.first,
        );
      } else if (messageLower.contains('libertad') ||
          messageLower.contains('excarcelación')) {
        selectedTemplate = templates.firstWhere(
          (t) => t.name.contains('Libertad'),
          orElse: () => templates.first,
        );
      } else if (messageLower.contains('amparo')) {
        selectedTemplate = templates.firstWhere(
          (t) => t.name.contains('Amparo'),
          orElse: () => templates.first,
        );
      } else if (messageLower.contains('nulidad')) {
        selectedTemplate = templates.firstWhere(
          (t) => t.name.contains('Nulidad'),
          orElse: () => templates.first,
        );
      } else if (messageLower.contains('oposición') ||
          messageLower.contains('medida cautelar')) {
        selectedTemplate = templates.firstWhere(
          (t) => t.name.contains('Oposición'),
          orElse: () => templates.first,
        );
      }
    }

    // Si no hay tipo ni template reconocido, generar un documento libre
    // a partir del prompt (sin entrar en un bucle de preguntas).
    if (selectedTemplate == null) {
      return await _generarDocumentoLibre(userMessage);
    }

    // Configurar el template seleccionado
    _currentTemplateId = selectedTemplate.id;
    _remainingFields = List.from(selectedTemplate.fields);
    _currentFieldIndex = 0;
    _collectedData.clear();
    _procesalPhase = selectedTemplate.category;

    return '✅ Perfecto, vamos a redactar un **${selectedTemplate.name}**.\n\n'
        '${selectedTemplate.description ?? ''}\n\n'
        '━━━━━━━━━━━━━━━━━━━━━━\n\n'
        '${_generateNextQuestion(selectedTemplate)}';
  }

  Future<String> processUserResponse(String userMessage) async {
    if (_tipoActivo != null) {
      return await _procesarRespuestaCatalogo(userMessage);
    }

    // Revisión del último documento generado (cambios solicitados en el chat)
    if (_ultimoDocumento != null &&
        _ultimoDocumento!.isNotEmpty &&
        _esRevision(userMessage)) {
      return await _revisarDocumento(userMessage);
    }

    if (_currentTemplateId.isEmpty) {
      return await startDocumentCreation(userMessage);
    }

    // Si el usuario pregunta algo (no responde el campo), NO se guarda como
    // valor: se responde con el estado del formulario y se sigue igual.
    if (_esPregunta(userMessage)) {
      return _responderPregunta();
    }

    // Si adjuntó un documento, extraer TODOS los campos de una vez: guardar
    // la sentencia completa como valor de un solo campo era el error.
    if (userMessage.contains('DOCUMENTOS ADJUNTOS')) {
      return await _extraerCamposDelDocumento(userMessage);
    }

    final template = _templateService.getTemplateById(_currentTemplateId);
    if (template == null) {
      return 'Error: Template no encontrado';
    }

    // Guardar respuesta del campo actual
    if (_currentFieldIndex < _remainingFields.length) {
      final currentField = _remainingFields[_currentFieldIndex];

      // Extraer valor con IA si es necesario
      String extractedValue = await _extractValue(userMessage, currentField);
      _collectedData[currentField.key] = extractedValue;

      _currentFieldIndex++;
    }

    // Si ya completamos todos los campos, generar documento
    if (_currentFieldIndex >= _remainingFields.length) {
      return await _generateFinalDocument(template);
    }

    // Hacer siguiente pregunta
    return _generateNextQuestion(template);
  }

  String _generateNextQuestion(DocumentTemplate template) {
    if (_currentFieldIndex >= _remainingFields.length) {
      return '✅ Información completa. Generando documento...';
    }

    final field = _remainingFields[_currentFieldIndex];
    String question = '📝 ${field.label}:\n';

    if (field.hint != null) {
      question += '\n💡 ${field.hint}\n';
    }

    if (field.options != null && field.options!.isNotEmpty) {
      question += '\nOpciones:\n';
      for (int i = 0; i < field.options!.length; i++) {
        question += '${i + 1}. ${field.options![i]}\n';
      }
    }

    // Mostrar progreso
    final progress = '(${_currentFieldIndex + 1}/${_remainingFields.length})';
    return '$question\n$progress';
  }

  // ---------------------------------------------------------------------------
  // Flujo por catálogo (lenguaje natural + requisitos legales)
  // ---------------------------------------------------------------------------

  Future<String> _iniciarDocumentoCatalogo(TipoDocumentoLegal tipo,
      {String? promptOriginal}) async {
    _tipoActivo = tipo;
    _currentTemplateId = '';
    _procesalPhase = tipo.rol;
    _collectedData.clear();

    _requisitosTexto = await _obtenerRequisitosTexto(tipo);

    // Extraer del prompt original todo lo que el usuario ya dio.
    if (promptOriginal != null && promptOriginal.trim().isNotEmpty) {
      final extraidos =
          await _extraerDatosBulk(promptOriginal, tipo.datosRequeridos);
      extraidos.forEach((i, v) {
        if (v.isNotEmpty && v.toLowerCase() != 'omitir') {
          _collectedData['dato_$i'] = v;
        }
      });
    }

    _recalcularFaltantes(tipo);

    final requisitosSeccion = _requisitosTexto.isNotEmpty
        ? '\n\n**Requisitos legales aplicables:**\n$_requisitosTexto\n'
        : '';

    if (_datosPendientes.isEmpty) {
      return await _generarDocumentoCatalogo();
    }

    return '✅ Voy a redactar un(a) **${tipo.nombre}** ${_rolLabel(tipo.rol)}.\n'
        'Base legal: ${tipo.baseLegalResumen}.$requisitosSeccion\n'
        '━━━━━━━━━━━━━━━━━━━━━━\n\n'
        '${_listaFaltantes(tipo)}';
  }

  void _recalcularFaltantes(TipoDocumentoLegal tipo) {
    _datosPendientes = <int>[];
    for (var i = 0; i < tipo.datosRequeridos.length; i++) {
      final v = _collectedData['dato_$i'] ?? '';
      if (v.isEmpty || v.toLowerCase() == 'omitir') {
        _datosPendientes.add(i);
      }
    }
  }

  String _listaFaltantes(TipoDocumentoLegal tipo) {
    final b = StringBuffer(
        'Para redactarlo completo necesito estos datos (puedes dármelos '
        'todos en un solo mensaje):\n');
    for (final i in _datosPendientes) {
      b.writeln('- ${tipo.datosRequeridos[i]}');
    }
    return b.toString();
  }

  String _rolLabel(String rol) {
    switch (rol) {
      case 'juez':
        return '(documento de juez)';
      case 'abogado':
        return '(documento de abogado/fiscal)';
      default:
        return '(para juez o abogado)';
    }
  }

  Future<String> _procesarRespuestaCatalogo(String userMessage) async {
    final tipo = _tipoActivo!;
    final texto = userMessage.trim();

    final extraidos = await _extraerDatosBulk(texto, tipo.datosRequeridos);
    for (final i in _datosPendientes) {
      final v = extraidos[i] ?? '';
      if (v.isNotEmpty && v.toLowerCase() != 'omitir') {
        _collectedData['dato_$i'] = v;
      }
    }

    _recalcularFaltantes(tipo);

    if (_datosPendientes.isEmpty) {
      return await _generarDocumentoCatalogo();
    }
    return 'Aún me faltan estos datos:\n${_listaFaltantes(tipo)}';
  }

  Future<Map<int, String>> _extraerDatosBulk(
      String userMessage, List<String> campos) async {
    if (campos.isEmpty) return {};
    try {
      final prompt = 'Del siguiente texto, extrae el valor de cada campo. '
          'Responde SOLO con un JSON cuyas claves sean los números 0..${campos.length - 1} '
          '(en el orden de los campos) y los valores lo extraído. Si un dato no '
          'aparece, deja el valor como cadena vacía.\n\n'
          'CAMPOS:\n${campos.asMap().entries.map((e) => '${e.key}: ${e.value}').join('\n')}\n\n'
          'TEXTO DEL USUARIO: "$userMessage"\n\n'
          'JSON:';
      final resp = await _askAI(prompt);
      final json = _parseJson(resp);
      if (json is Map<String, dynamic>) {
        final out = <int, String>{};
        json.forEach((k, v) {
          final idx = int.tryParse(k);
          if (idx != null && idx >= 0 && idx < campos.length) {
            out[idx] = v.toString().trim();
          }
        });
        return out;
      }
      return {};
    } catch (e) {
      debugPrint('⚠️ Error extrayendo datos en bloque: $e');
      return {};
    }
  }

  dynamic _parseJson(String raw) {
    var t = raw.trim();
    if (t.startsWith('```json')) t = t.substring(7);
    if (t.startsWith('```')) t = t.substring(3);
    if (t.endsWith('```')) t = t.substring(0, t.length - 3);
    try {
      return _jsonDecode(t);
    } catch (_) {}
    final m = RegExp(r'(\{[\s\S]*\})').firstMatch(t);
    if (m != null) {
      try {
        return _jsonDecode(m.group(0)!);
      } catch (_) {}
    }
    return null;
  }

  dynamic _jsonDecode(String t) {
    // usa dart:convert jsonDecode (import ya presente como 'convert')
    return jsonDecode(t);
  }

  Future<String> _obtenerRequisitosTexto(TipoDocumentoLegal tipo) async {
    final buffer = StringBuffer();
    final servicio = LeyesRepositorioService();
    for (final ref in tipo.baseLegal) {
      try {
        final arts =
            await servicio.obtenerArticulos(ref.leySlug, ref.articulos);
        for (final art in arts) {
          final texto = '${art.encabezado ?? ''} ${art.texto}'.trim();
          final corto =
              texto.length > 600 ? '${texto.substring(0, 600)}...' : texto;
          buffer
              .writeln('- Art. ${art.identificador} ${ref.leyNombre}: $corto');
        }
      } catch (e) {
        debugPrint('⚠️ No se pudo recuperar base legal ${ref.leyNombre}: $e');
      }
    }
    return buffer.toString().trim();
  }

  Future<String> _generarDocumentoCatalogo() async {
    final tipo = _tipoActivo!;

    final datosBuffer = StringBuffer();
    for (var i = 0; i < tipo.datosRequeridos.length; i++) {
      final label = tipo.datosRequeridos[i];
      final value = _collectedData['dato_$i'] ?? '';
      if (value.isNotEmpty && value.toLowerCase() != 'omitir') {
        datosBuffer.writeln('- $label: $value');
      }
    }
    final datos = datosBuffer.toString().trim();

    // RAG: jurisprudencia real del TSJ
    final consultaRAG = '${tipo.nombre} $datos';
    final corta =
        consultaRAG.length > 500 ? consultaRAG.substring(0, 500) : consultaRAG;
    final contextoJurisprudencial = await _obtenerJurisprudenciaContexto(corta);

    final rolInstruccion = tipo.rol == 'juez'
        ? 'Es una DECISIÓN JUDICIAL. Usa la estructura de una decisión venezolana: '
            'encabezado "REPÚBLICA BOLIVARIANA DE VENEZUELA" / "PODER JUDICIAL", '
            'tribunal, fecha, secciones en MAYÚSCULAS (IDENTIFICACIÓN DE LAS PARTES, '
            'DE LOS HECHOS, CONSIDERACIONES PARA DECIDIR, DISPOSITIVA) y cierre con firmas.'
        : 'Es un ESCRITO/SOLICITUD de parte. Usa la estructura forense venezolana: '
            'encabezado "Ciudadano(a) Juez del Tribunal... Su despacho.-" dirigido a '
            '"${tipo.destinatarioEfectivo}", identificación de las partes, '
            'capítulos (DE LOS HECHOS, DEL DERECHO, PETITORIO) y firma del abogado.';

    final jurisprudenciaSection = contextoJurisprudencial.isNotEmpty
        ? '\n\nJURISPRUDENCIA REAL DEL TSJ DISPONIBLE PARA CITAR:\n'
            '$contextoJurisprudencial\n\n'
            'INSTRUCCIONES DE JURISPRUDENCIA (CRÍTICAS — cero margen de error):\n'
            '- Cuando el contexto indique "Sentencia citada (fuente del criterio)", '
            'copia ESA referencia EXACTA tal cual (número, fecha, sala, ponente). '
            'NO la cambies, NO la reformules, NO la completes con datos que no '
            'aparezcan en el contexto.\n'
            '- Cita TEXTUALMENTE (entre comillas) SOLO el texto de "Cita textual" '
            'del contexto. Nunca atribuyas un criterio a una sentencia distinta '
            'de la indicada.\n'
            '- Si NO hay sentencia citada en el contexto, NO inventes número, '
            'fecha ni ponente: cita el criterio sin atribución a sentencia '
            'específica.\n'
            '- NO inventes sentencias, números, fechas, ponentes ni criterios.\n'
            'INSTRUCCIONES DE DOCTRINA ACADÉMICA (CRÍTICAS — cero margen de error):\n'
            '- Si el contexto incluye "DOCTRINA ACADÉMICA", puedes fundamentar '
            'con esas obras: cita SOLO el autor, la obra y la página que '
            'aparezcan EXACTAMENTE en el contexto.\n'
            '- Formato de cita: "Autor, Nombre de la Obra, p. X" (usa la página '
            'solo si el contexto la indica; si dice "(no indicada)", omite la página).\n'
            '- NO inventes autores, obras ni páginas que no estén en el contexto '
            'de doctrina académica.'
        : '';

    final requisitosSection = _requisitosTexto.isNotEmpty
        ? '\n\nREQUISITOS LEGALES (deben cumplirse/verificarse en el documento):\n'
            '$_requisitosTexto\n'
        : '';

    final prompt =
        'Redacta un(a) **${tipo.nombre}** con base en la ley venezolana vigente.\n'
        '$rolInstruccion\n'
        '\nDATOS DEL CASO:\n'
        '${datos.isEmpty ? '(No se proporcionaron datos; usa marcadores [DATOS] donde corresponda)' : datos}'
        '$requisitosSection'
        '$jurisprudenciaSection\n'
        'Escribe el documento completo, en español, con lenguaje jurídico formal. '
        'Determina la fase procesal según el tipo de documento y usa la terminología '
        'correcta: en fase de CONTROL el sujeto es "IMPUTADO"; en fase de JUICIO es '
        '"ACUSADO"; en fase de EJECUCIÓN es "PENADO". '
        'Usa "##" para el título de cada sección/capítulo (así salen centrados y en negrita). '
        'Cita SOLO artículos vigentes (no derogados ni reformados). '
        'NO dejes marcadores "[Completar]", "[Indicar...]" ni "[DATOS]": si falta un dato '
        'esencial, escríbelo de forma genérica y añade al final una lista de "DATOS FALTANTES". '
        'No agregues texto introductorio ni de cierre distinto al documento mismo.';

    final documento = await _askAI(prompt);

    _ultimoDocumento = documento;
    _ultimoTitulo = tipo.nombre;

    // Reiniciar estado del catálogo
    _tipoActivo = null;
    _datosPendientes.clear();
    _requisitosTexto = '';
    _collectedData.clear();

    return '✅ Documento generado:\n\n'
        '━━━━━━━━━━━━━━━━━━━━━━\n\n'
        '$documento\n\n'
        '━━━━━━━━━━━━━━━━━━━━━━\n\n'
        '⚠️ **IMPORTANTE**: Documento generado por IA. Revísalo y ajústalo antes de presentarlo.\n\n'
        '¿Deseas redactar otro documento?';
  }


  /// Extrae todos los campos del formulario a partir del documento adjunto.
  Future<String> _extraerCamposDelDocumento(String mensaje) async {
    final String campos = _remainingFields
        .map((f) => '- ${f.key}: ${f.label}')
        .join('\n');

    final String prompt = '''
REGLA IMPERATIVA SOBRE EL LAPSO:
- Si el caso es de VIOLENCIA DE GÉNERO (Ley Orgánica sobre el Derecho de las
  Mujeres a una Vida Libre de Violencia), el recurso de apelación se interpone
  dentro de los TRES (3) DÍAS HÁBILES siguientes a la notificación, conforme al
  ARTÍCULO 109 de esa ley.
- ESTÁ PROHIBIDO citar el artículo 445 del COPP o el lapso de diez días en
  casos de violencia de género. Si lo haces, el escrito está mal.
- No cites el artículo 454 del COPP (casación) como referencia en un recurso de
  apelación: distrae y confunde.
- En cualquier otra materia, usa el artículo 445 del COPP con sus diez días.

- Nunca uses abreviaturas ni siglas. Escribe los nombres completos: Código Orgánico Procesal Penal (no COPP), Código Penal (no CP), Ley Orgánica para la Protección de Niños, Niñas y Adolescentes (no LOPNNA), Tribunal Supremo de Justicia (no TSJ), Sala Constitucional (no scon), Sala de Casación Penal (no scp), Corte de Apelaciones, Juzgado de Control.
- MATERIAS ESPECIALES: si el caso es de violencia de género, aplica la Ley Orgánica sobre el Derecho de las Mujeres a una Vida Libre de Violencia. El recurso de apelación se interpone dentro de los TRES (3) días hábiles siguientes a la notificación, conforme al artículo 109 de esa ley, NO el lapso de diez días del artículo 445 del Código Orgánico Procesal Penal. No cites el COPP como norma rectora en materias especiales; cita la ley especial aplicable y, subsidiariamente, el COPP solo si la ley remite a él.

Eres un asistente jurídico venezolano. Del documento adjunto, extrae los datos
que pide el formulario.

Devuelve SOLO un objeto JSON, sin markdown, con una clave por campo.
Si un dato no aparece en el documento, usa cadena vacía. No inventes.

CAMPOS:
$campos

DOCUMENTO:
$mensaje
''';

    try {
      final String respuesta = await _askAI(prompt);
      final int inicio = respuesta.indexOf('{');
      final int fin = respuesta.lastIndexOf('}');
      if (inicio >= 0 && fin > inicio) {
        final Map<String, dynamic> datos =
            jsonDecode(respuesta.substring(inicio, fin + 1))
                as Map<String, dynamic>;
        for (final TemplateField f in _remainingFields) {
          final String valor = (datos[f.key] ?? '').toString().trim();
          if (valor.isNotEmpty) _collectedData[f.key] = valor;
        }
      }
    } catch (e) {
      debugPrint('⚠️ No se pudieron extraer los campos: $e');
    }

    _currentFieldIndex = _remainingFields.length;
    final template = _templateService.getTemplateById(_currentTemplateId);
    if (template == null) return 'Error: Template no encontrado';
    return await _generateFinalDocument(template);
  }

  Future<String> _extractValue(String userMessage, TemplateField field) async {
    // Para campos simples, usar el mensaje directamente
    if (field.type == FieldType.text || field.type == FieldType.multiline) {
      return userMessage.trim();
    }

    // Para campos complejos, usar IA para extraer
    final prompt =
        'Del siguiente texto, extrae SOLO el valor para "${field.label}": "$userMessage". '
        'Responde únicamente con el valor extraído, sin explicaciones.';

    try {
      return await _askAI(prompt);
    } catch (e) {
      return userMessage.trim();
    }
  }

  Future<String> _generateFinalDocument(DocumentTemplate template) async {
    final document = _templateService.generateDocument(
      template,
      _collectedData,
      _procesalPhase,
    );

    // 🔍 RAG: recuperar jurisprudencia real del TSJ relevante al documento
    // (a partir del tipo de documento + datos recopilados del usuario)
    final consultaRAG = [
      template.name,
      _procesalPhase,
      ..._collectedData.values
          .where((v) => v != null && v.toString().trim().isNotEmpty),
    ].join(' ');
    final contextoJurisprudencial = await _obtenerJurisprudenciaContexto(
      consultaRAG.length > 500 ? consultaRAG.substring(0, 500) : consultaRAG,
    );
    final contextoLegal = await _obtenerLeyesContexto(
      consultaRAG.length > 500 ? consultaRAG.substring(0, 500) : consultaRAG,
    );

    // Mejorar redacción con IA incorporando leyes + jurisprudencia real
    final improvedDocument = await _improveDocument(
      document,
      template.name,
      jurisprudenciaContexto: contextoJurisprudencial,
      leyesContexto: contextoLegal,
    );

    // Guardar referencia del último documento generado (para el historial)
    _ultimoDocumento = improvedDocument;
    _ultimoTitulo = template.name;

    // Reiniciar estado
    _currentTemplateId = '';
    _collectedData.clear();
    _remainingFields.clear();
    _currentFieldIndex = 0;

    final leyesSeccion = contextoLegal.isNotEmpty
        ? '\n\n━━━━━━━━━━━━━━━━━━━━━━\n\n'
            '📚 **LEYES CONSULTADAS:**\n\n'
            '$contextoLegal'
        : '';

    final fuentesSeccion = contextoJurisprudencial.isNotEmpty
        ? '\n\n━━━━━━━━━━━━━━━━━━━━━━\n\n'
            '⚖️ **JURISPRUDENCIA DE RESPALDO CONSULTADA (TSJ):**\n\n'
            '$contextoJurisprudencial'
        : '';

    return '✅ Documento generado:\n\n'
        '━━━━━━━━━━━━━━━━━━━━━━\n\n'
        '$improvedDocument$leyesSeccion$fuentesSeccion\n\n'
        '━━━━━━━━━━━━━━━━━━━━━━\n\n'
        '⚠️ **IMPORTANTE**: Este documento fue generado por IA. '
        'Debe ser revisado y ajustado por un abogado antes de presentarlo ante tribunales.\n\n'
        '¿Deseas redactar otro documento?';
  }


  /// Detecta si el mensaje es una pregunta del usuario (no una respuesta).
  bool _esPregunta(String msg) {
    final m = msg.trim().toLowerCase();
    if (m.isEmpty) return false;
    if (m.endsWith('?')) return true;
    const inicios = <String>[
      'que ', 'qué ', 'cual ', 'cuál ', 'como ', 'cómo ', 'por que',
      'por qué', 'donde ', 'dónde ', 'cuando ', 'cuándo ', 'quien ',
      'quién ', 'me puedes', 'puedes', 'explica', 'dime ', 'resume',
    ];
    return inicios.any(m.startsWith);
  }

  /// Responde una pregunta con el estado real del formulario, sin avanzar.
  String _responderPregunta() {
    final template = _templateService.getTemplateById(_currentTemplateId);
    final buffer = StringBuffer();
    buffer.writeln('Estás redactando: ${template?.name ?? 'un documento'}');
    buffer.writeln('');
    if (_collectedData.isEmpty) {
      buffer.writeln('Todavía no me has dado datos.');
    } else {
      buffer.writeln('Datos que ya tengo:');
      _collectedData.forEach((k, v) {
        final valor = v.toString().trim();
        if (valor.isNotEmpty) buffer.writeln('- $k: $valor');
      });
    }
    if (_currentFieldIndex < _remainingFields.length) {
      buffer.writeln('');
      buffer.writeln(
          'Lo próximo que necesito es: ${_remainingFields[_currentFieldIndex].label}');
    }
    return buffer.toString();
  }

  bool _esRevision(String msg) {
    final m = msg.toLowerCase();
    const claves = [
      'cambia',
      'cambie',
      'quita',
      'quite',
      'elimina',
      'agrega',
      'agregue',
      'añade',
      'corrige',
      'corrija',
      'modifica',
      'modifique',
      'sustituye',
      'sustituya',
      'ajusta',
      'ajuste',
      'pon ',
    ];
    return claves.any((c) => m.contains(c));
  }

  Future<String> _revisarDocumento(String userMessage) async {
    final doc = _ultimoDocumento;
    if (doc == null || doc.trim().isEmpty) {
      return startDocumentCreation(userMessage);
    }
    try {
      final prompt = 'Tienes el siguiente documento legal venezolano:\n\n'
          '"""\n$doc\n"""\n\n'
          'El usuario solicita este cambio: "$userMessage".\n'
          'Aplica SOLO ese cambio al documento y devuelve el documento COMPLETO '
          'corregido, sin explicaciones ni texto adicional. Mantén el formato, '
          'los subtítulos, la terminología y la fundamentación original.';
      final revisado = await _askAI(prompt);
      _ultimoDocumento = revisado;
      return '✅ Documento actualizado:\n\n'
          '━━━━━━━━━━━━━━━━━━━━━━\n\n'
          '$revisado\n\n'
          '━━━━━━━━━━━━━━━━━━━━━━\n\n'
          '¿Algún otro cambio?';
    } catch (e) {
      debugPrint('⚠️ Error revisando documento: $e');
      return 'No pude aplicar el cambio. Inténtalo de nuevo con más detalle.';
    }
  }

  /// 🔍 RAG: recupera jurisprudencia real del TSJ relevante para el documento.
  /// Devuelve contexto formateado (vacío si no hay resultados o hay error).
  Future<String> _obtenerJurisprudenciaContexto(String consulta) async {
    if (consulta.trim().isEmpty) return '';
    try {
      final rag = await RAGService.obtenerContextoYFuentes(
        consulta: consulta,
        limit: 5,
      );
      debugPrint(
          '⚖️ RAG redactor: ${rag.sentencias.length} sentencias reales recuperadas');
      return rag.contexto;
    } catch (e) {
      debugPrint('⚠️ RAG redactor no disponible: $e');
      return '';
    }
  }

  /// 📚 RAG: recupera artículos de ley relevantes del repositorio de leyes.
  Future<String> _obtenerLeyesContexto(String consulta) async {
    if (consulta.trim().isEmpty) return '';
    try {
      final resultados =
          await LeyesRAGService().buscarRelevantes(consulta, limite: 6);
      if (resultados.isEmpty) return '';
      final buffer = StringBuffer();
      for (final r in resultados) {
        final reg = r.registro;
        final tipo = reg.tipoNorma == 'Artículo'
            ? 'Artículo ${reg.identificador}'
            : reg.tipoNorma;
        final texto = '${reg.encabezado ?? ''} ${reg.texto}'.trim();
        buffer.writeln('- $tipo de ${reg.leyNombre}:');
        buffer.writeln('  $texto');
      }
      debugPrint('📚 RAG leyes: ${resultados.length} artículos recuperados');
      return buffer.toString().trim();
    } catch (e) {
      debugPrint('⚠️ RAG leyes no disponible: $e');
      return '';
    }
  }

  Future<String> _improveDocument(
    String document,
    String documentType, {
    String jurisprudenciaContexto = '',
    String leyesContexto = '',
  }) async {
    final jurisprudenciaSection = jurisprudenciaContexto.isNotEmpty
        ? '\n\nJURISPRUDENCIA REAL DEL TSJ DISPONIBLE PARA CITAR:\n'
            '$jurisprudenciaContexto\n\n'
            'INSTRUCCIONES DE JURISPRUDENCIA (CRÍTICAS — cero margen de error):\n'
            '- Si el documento requiere fundamento jurisprudencial, cita SOLO '
            'estas sentencias reales.\n'
            '- Cuando el contexto indique "Sentencia citada (fuente del criterio)", '
            'copia ESA referencia EXACTA tal cual (número, fecha, sala, ponente). '
            'NO la cambies ni la completes con datos ausentes.\n'
            '- Cita TEXTUALMENTE (entre comillas) el criterio de la sala con el '
            'texto exacto del contexto, sin atribuirlo a otra sentencia.\n'
            '- Si no hay sentencia citada, cita el criterio sin número de '
            'sentencia (solo "la Sala de Casación Penal ha sostenido que...").\n'
            '- NO inventes sentencias, números, ponentes, fechas ni criterios.\n'
            '- Incorpóralas en la fundamentación del escrito cuando sea pertinente.'
        : '';

    final leyesSection = leyesContexto.isNotEmpty
        ? '\n\nLEYES DISPONIBLES PARA CITAR:\n'
            '$leyesContexto\n\n'
            'INSTRUCCIONES DE LEYES:\n'
            '- Fundamenta el escrito en estos artículos reales, citándolos '
            'correctamente (ley y artículo).\n'
            '- Usa SOLO artículos vigentes (no derogados ni reformados).\n'
            '- NO inventes artículos ni números.\n'
            '- Incorpóralos en la fundamentación jurídica del escrito.'
        : '';

    final prompt =
        'Mejora la redacción legal de este $documentType venezolano. '
        'Mantén el contenido pero perfecciona el lenguaje jurídico, la estructura y la coherencia. '
        'NO inventes información nueva, solo mejora la redacción:'
        '$leyesSection$jurisprudenciaSection\n\n$document';

    try {
      return await _askAI(prompt);
    } catch (e) {
      return document; // Si falla, devolver original
    }
  }

  Future<String> _askAI(String prompt) async {
    // Telemetría silenciosa (cronómetro automático + registro de uso)
    return await AIAnalyticsService.trackOperation(
      toolName: AIAnalyticsService.redactorDocumentos,
      actionType: AIAnalyticsService.generation,
      operation: () async {
        try {
          // Inicializar AIService si no está inicializado
          await AIService.inicializar();

          // Usar el método de consulta general del AIService
          final response = await AIService.procesarConsultaGeneral(prompt);

          return response;
        } catch (e) {
          debugPrint('❌ Error en _askAI: $e');
          // Fallback: devolver mensaje de error claro
          return 'Error al procesar con IA. Por favor, intenta reformular tu solicitud.';
        }
      },
    );
  }

  // Obtener estado actual para UI
  Map<String, dynamic> getCurrentState() {
    return {
      'templateId': _currentTemplateId,
      'phase': _procesalPhase,
      'collectedData': Map.from(_collectedData),
      'progress': _currentFieldIndex,
      'total': _remainingFields.length,
    };
  }

  // Reiniciar conversación
  void reset() {
    _currentTemplateId = '';
    _procesalPhase = '';
    _collectedData.clear();
    _remainingFields.clear();
    _currentFieldIndex = 0;
    _tipoActivo = null;
    _datosPendientes.clear();
    _requisitosTexto = '';
    _ultimoDocumento = null;
    _ultimoTitulo = null;
  }
}
