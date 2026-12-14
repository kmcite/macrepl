import 'dart:async';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:path/path.dart' as p;

// ─────────────────────────────────────────────
// ANSI helpers
// ─────────────────────────────────────────────
class _C {
  static const reset = '\x1B[0m';
  static const bold = '\x1B[1m';
  static const green = '\x1B[32m';
  static const red = '\x1B[31m';
  static const yellow = '\x1B[33m';
  static const cyan = '\x1B[36m';
  static const grey = '\x1B[90m';

  static String ok(String s) => '$green✅ $s$reset';
  static String err(String s) => '$red❌ $s$reset';
  static String warn(String s) => '$yellow⚠️  $s$reset';
  static String info(String s) => '$cyan$s$reset';
  static String dim(String s) => '$grey$s$reset';
}

// ─────────────────────────────────────────────
// TYPE SYSTEM: Semantic representation of Dart types
// ─────────────────────────────────────────────
enum TypeKind {
  primitive,
  model,
  datetime,
  list,
  set,
  map,
  enumType,
  dynamic,
  future,
  duration,
}

class FieldType {
  final TypeKind kind;
  final bool nullable;
  final String baseType; // e.g., "User", "String"
  final List<FieldType> typeArguments; // for List<T>, Map<K,V>, etc.

  const FieldType({
    required this.kind,
    required this.baseType,
    this.nullable = false,
    this.typeArguments = const [],
  });

  /// Parse "List<User?>?", "Map<String, int>", etc. into semantic FieldType
  factory FieldType.parse(String typeStr) {
    typeStr = typeStr.trim();

    // Strip trailing ?
    final nullable = typeStr.endsWith('?');
    if (nullable) typeStr = typeStr.substring(0, typeStr.length - 1).trim();

    // Built-in generics
    if (typeStr.startsWith('List<')) {
      final inner = _extractGeneric(typeStr, 'List');
      return FieldType(
        kind: TypeKind.list,
        baseType: 'List',
        nullable: nullable,
        typeArguments: [FieldType.parse(inner)],
      );
    }
    if (typeStr.startsWith('Set<')) {
      final inner = _extractGeneric(typeStr, 'Set');
      return FieldType(
        kind: TypeKind.set,
        baseType: 'Set',
        nullable: nullable,
        typeArguments: [FieldType.parse(inner)],
      );
    }
    if (typeStr.startsWith('Map<')) {
      final args = _extractMapArgs(typeStr);
      return FieldType(
        kind: TypeKind.map,
        baseType: 'Map',
        nullable: nullable,
        typeArguments: args.map(FieldType.parse).toList(),
      );
    }
    if (typeStr.startsWith('Future<')) {
      final inner = _extractGeneric(typeStr, 'Future');
      return FieldType(
        kind: TypeKind.future,
        baseType: 'Future',
        nullable: nullable,
        typeArguments: [FieldType.parse(inner)],
      );
    }
    if (typeStr == 'DateTime') {
      return FieldType(
        kind: TypeKind.datetime,
        baseType: 'DateTime',
        nullable: nullable,
      );
    }
    if (typeStr == 'Duration') {
      return FieldType(
        kind: TypeKind.duration,
        baseType: 'Duration',
        nullable: nullable,
      );
    }
    if (typeStr == 'dynamic') {
      return FieldType(
        kind: TypeKind.dynamic,
        baseType: 'dynamic',
        nullable: nullable,
      );
    }

    // Primitives
    const prims = {'String', 'int', 'double', 'bool', 'num'};
    if (prims.contains(typeStr)) {
      return FieldType(
        kind: TypeKind.primitive,
        baseType: typeStr,
        nullable: nullable,
      );
    }

    // Assume model
    return FieldType(
      kind: TypeKind.model,
      baseType: typeStr,
      nullable: nullable,
    );
  }

  static String _extractGeneric(String typeStr, String prefix) {
    final start = typeStr.indexOf('<') + 1;
    final end = typeStr.lastIndexOf('>');
    return typeStr.substring(start, end).trim();
  }

  static List<String> _extractMapArgs(String typeStr) {
    final start = typeStr.indexOf('<') + 1;
    final end = typeStr.lastIndexOf('>');
    final inner = typeStr.substring(start, end).trim();

    // Simple split by comma (assumes no nested <> in keys/values)
    final parts = <String>[];
    var depth = 0;
    var current = '';
    for (final c in inner.split('')) {
      if (c == '<') depth++;
      if (c == '>') depth--;
      if (c == ',' && depth == 0) {
        parts.add(current.trim());
        current = '';
      } else {
        current += c;
      }
    }
    if (current.isNotEmpty) parts.add(current.trim());
    return parts;
  }

  String toTypeString() {
    final base = _toBaseTypeString();
    return nullable ? '$base?' : base;
  }

  String _toBaseTypeString() {
    if (typeArguments.isEmpty) return baseType;
    final args = typeArguments.map((t) => t.toTypeString()).join(', ');
    return '$baseType<$args>';
  }

  bool get isPrimitive => kind == TypeKind.primitive;
  bool get isModel => kind == TypeKind.model;
  bool get isList => kind == TypeKind.list;
  bool get isSet => kind == TypeKind.set;
  bool get isMap => kind == TypeKind.map;
  bool get isDateTime => kind == TypeKind.datetime;
  bool get isDuration => kind == TypeKind.duration;

  FieldType? get listElement => isList ? typeArguments.firstOrNull : null;
  FieldType? get setElement => isSet ? typeArguments.firstOrNull : null;
}

// ─────────────────────────────────────────────
// DIAGNOSTICS: Better error reporting
// ─────────────────────────────────────────────
class Diagnostic {
  final String file;
  final int? line;
  final int? column;
  final String message;
  final String? hint;
  final String level; // 'error', 'warning', 'info'

  const Diagnostic({
    required this.file,
    this.line,
    this.column,
    required this.message,
    this.hint,
    this.level = 'error',
  });

  String format() {
    final loc = line != null ? ':$line${column != null ? ':$column' : ''}' : '';
    final prefix = level == 'error'
        ? _C.err('error')
        : level == 'warning'
        ? _C.warn('warning')
        : _C.info('info');
    final msg = '$prefix  $file$loc\n           $message';
    return hint != null ? '$msg\n           ${_C.dim('💡 $hint')}' : msg;
  }
}

// ─────────────────────────────────────────────
// SEMANTIC MODEL: From parsing to type-aware representation
// ─────────────────────────────────────────────
class SemanticModel {
  final String name;
  final List<SemanticField> fields;
  final List<String> supertypes; // for inheritance tracking

  const SemanticModel({
    required this.name,
    required this.fields,
    this.supertypes = const [],
  });

  /// Check for duplicate fields
  List<Diagnostic> validate() {
    final seen = <String>{};
    final diagnostics = <Diagnostic>[];

    for (final f in fields) {
      if (seen.contains(f.name)) {
        diagnostics.add(
          Diagnostic(
            file: 'model',
            message: 'Duplicate field "$name.${f.name}"',
            hint: 'Remove the duplicate getter',
          ),
        );
      }
      seen.add(f.name);
    }

    return diagnostics;
  }
}

class SemanticField {
  final String name;
  final FieldType type;
  final int lineNumber;

  const SemanticField({
    required this.name,
    required this.type,
    required this.lineNumber,
  });

  bool get isNullable => type.nullable;
  bool get isPrimitive => type.isPrimitive;
  bool get isModel => type.isModel;
}

// ─────────────────────────────────────────────
// PARSER: Extract semantic models from AST
// ─────────────────────────────────────────────
class Parser {
  final String path;
  final String content;
  final diagnostics = <Diagnostic>[];

  Parser(this.path, this.content);

  List<SemanticModel> parse() {
    try {
      final unit = parseString(content: content, path: path).unit;
      final models = <SemanticModel>[];

      for (final decl in unit.declarations) {
        if (decl is! ClassDeclaration) continue;
        if (decl.abstractKeyword == null) continue;

        if (!_referencesMacRepl(decl)) continue;

        final fields = <SemanticField>[];
        for (final member in decl.members) {
          if (member is MethodDeclaration &&
              member.isGetter &&
              member.body is EmptyFunctionBody) {
            final typeStr = member.returnType?.toSource() ?? 'dynamic';
            fields.add(
              SemanticField(
                name: member.name.lexeme,
                type: FieldType.parse(typeStr),
                lineNumber: member.offset,
              ),
            );
          }
        }

        if (fields.isEmpty) continue;
        final model = SemanticModel(
          name: decl.name.lexeme,
          fields: fields,
          supertypes: _extractSupertypes(decl),
        );

        // Validate model
        diagnostics.addAll(model.validate());
        models.add(model);
      }

      return models;
    } catch (e) {
      diagnostics.add(Diagnostic(file: path, message: 'Parse failed: $e'));
      return [];
    }
  }

  bool _referencesMacRepl(ClassDeclaration decl) {
    if (decl.extendsClause?.superclass.name2.lexeme == 'MacRepl') return true;
    final imp = decl.implementsClause;
    if (imp != null) {
      for (final t in imp.interfaces) {
        if (t.name2.lexeme == 'MacRepl') return true;
      }
    }
    final mix = decl.withClause;
    if (mix != null) {
      for (final t in mix.mixinTypes) {
        if (t.name2.lexeme == 'MacRepl') return true;
      }
    }
    return false;
  }

  List<String> _extractSupertypes(ClassDeclaration decl) {
    final result = <String>[];
    if (decl.extendsClause != null) {
      result.add(decl.extendsClause!.superclass.name2.lexeme);
    }
    final imp = decl.implementsClause;
    if (imp != null) {
      for (final t in imp.interfaces) {
        result.add(t.name2.lexeme);
      }
    }
    return result;
  }
}

// ─────────────────────────────────────────────
// CODE WRITER: Builder with indentation & structure
// ─────────────────────────────────────────────
class CodeWriter {
  final buffer = StringBuffer();
  var _indent = 0;

  void writeln([String text = '']) {
    if (text.isEmpty) {
      buffer.writeln();
    } else {
      buffer.write('  ' * _indent);
      buffer.writeln(text);
    }
  }

  void write(String text) {
    buffer.write(text);
  }

  void indent(void Function() fn) {
    _indent++;
    fn();
    _indent--;
  }

  void block(String header, void Function() fn) {
    writeln(header);
    indent(fn);
  }

  String build() => buffer.toString();
}

// ─────────────────────────────────────────────
// FEATURE GENERATORS: Plugin-based, composable
// ─────────────────────────────────────────────
abstract class FeatureGenerator {
  String get name;
  void generate(CodeWriter w, SemanticModel m);
}

class FieldsGenerator implements FeatureGenerator {
  @override
  String get name => 'fields';

  @override
  void generate(CodeWriter w, SemanticModel m) {
    w.writeln();
    for (final f in m.fields) {
      w.writeln('@override');
      w.writeln('final ${f.type.toTypeString()} ${f.name};');
    }
  }
}

class ConstructorGenerator implements FeatureGenerator {
  final String modelName;

  ConstructorGenerator(this.modelName);

  @override
  String get name => 'constructor';

  @override
  void generate(CodeWriter w, SemanticModel m) {
    w.writeln();
    w.writeln('const ${modelName}Model({');
    w.indent(() {
      for (final f in m.fields) {
        if (f.isNullable) {
          w.writeln('this.${f.name},');
        } else {
          w.writeln('required this.${f.name},');
        }
      }
    });
    w.writeln('});');
  }
}

class JsonGenerator implements FeatureGenerator {
  final String modelName;

  JsonGenerator(this.modelName);

  @override
  String get name => 'json';

  @override
  void generate(CodeWriter w, SemanticModel m) {
    _genFromJson(w, m);
    _genToJson(w, m);
  }

  void _genFromJson(CodeWriter w, SemanticModel m) {
    w.writeln();
    w.writeln(
      'factory ${modelName}Model.fromJson(Map<String, dynamic> json) =>',
    );
    w.indent(() {
      w.writeln('${modelName}Model(');
      w.indent(() {
        for (final f in m.fields) {
          final expr = _encodeFromJson(f);
          w.writeln('${f.name}: $expr,');
        }
      });
      w.writeln(');');
    });
  }

  void _genToJson(CodeWriter w, SemanticModel m) {
    w.writeln();
    w.writeln('Map<String, dynamic> toJson() => {');
    w.indent(() {
      for (final f in m.fields) {
        final expr = _encodeToJson(f);
        w.writeln("'${f.name}': $expr,");
      }
    });
    w.writeln('};');
  }

  String _encodeFromJson(SemanticField f) {
    final k = "'${f.name}'";

    if (f.type.isList) {
      final elem = f.type.listElement!;
      const _ = 'json[\$k] as List<dynamic>?';

      if (elem.isDateTime) {
        return f.isNullable
            ? "(json[$k] as List<dynamic>?)?.map((e) => DateTime.parse(e as String)).toList()"
            : "((json[$k] as List<dynamic>?) ?? const []).map((e) => DateTime.parse(e as String)).toList()";
      }
      if (elem.isModel) {
        return f.isNullable
            ? "(json[$k] as List<dynamic>?)?.map((e) => ${elem.baseType}Model.fromJson(e as Map<String, dynamic>)).toList()"
            : "((json[$k] as List<dynamic>?) ?? const []).map((e) => ${elem.baseType}Model.fromJson(e as Map<String, dynamic>)).toList()";
      }
      return f.isNullable
          ? "(json[$k] as List<dynamic>?)?.cast<${elem.toTypeString()}>()"
          : "((json[$k] as List<dynamic>?) ?? const []).cast<${elem.toTypeString()}>()";
    }

    if (f.type.isDateTime) {
      return f.isNullable
          ? "json[$k] == null ? null : DateTime.tryParse(json[$k] as String)"
          : "DateTime.parse(json[$k] as String)";
    }

    if (f.type.isDuration) {
      return f.isNullable
          ? "json[$k] == null ? null : Duration(milliseconds: json[$k] as int)"
          : "Duration(milliseconds: json[$k] as int)";
    }

    if (f.type.isModel) {
      final mt = '${f.type.baseType}Model';
      return f.isNullable
          ? "json[$k] == null ? null : $mt.fromJson(json[$k] as Map<String, dynamic>)"
          : "$mt.fromJson(json[$k] as Map<String, dynamic>)";
    }

    return f.isNullable
        ? "json[$k] as ${f.type.toTypeString()}"
        : "json[$k] as ${f.type.toTypeString()}? ?? (throw ArgumentError.notNull('${f.name}'))";
  }

  String _encodeToJson(SemanticField f) {
    if (f.type.isDateTime) {
      return f.isNullable
          ? "${f.name}?.toIso8601String()"
          : "${f.name}.toIso8601String()";
    }

    if (f.type.isDuration) {
      return f.isNullable
          ? "${f.name}?.inMilliseconds"
          : "${f.name}.inMilliseconds";
    }

    if (f.type.isList) {
      final elem = f.type.listElement!;
      if (elem.isDateTime) {
        return f.isNullable
            ? "${f.name}?.map((e) => e.toIso8601String()).toList()"
            : "${f.name}.map((e) => e.toIso8601String()).toList()";
      }
      if (elem.isModel) {
        return f.isNullable
            ? "${f.name}?.map((e) => (e as ${elem.baseType}Model).toJson()).toList()"
            : "${f.name}.map((e) => (e as ${elem.baseType}Model).toJson()).toList()";
      }
    }

    if (f.type.isModel) {
      final mt = '${f.type.baseType}Model';
      return f.isNullable
          ? "${f.name} == null ? null : (${f.name}! as $mt).toJson()"
          : "(${f.name} as $mt).toJson()";
    }

    return f.name;
  }
}

class CopyWithGenerator implements FeatureGenerator {
  final String modelName;

  CopyWithGenerator(this.modelName);

  @override
  String get name => 'copyWith';

  @override
  void generate(CodeWriter w, SemanticModel m) {
    w.writeln();
    w.writeln('${modelName}Model copyWith({');
    w.indent(() {
      for (final f in m.fields) {
        if (f.isNullable) {
          w.writeln('${f.type.toTypeString()} Function()? ${f.name},');
        } else {
          w.writeln('${f.type.toTypeString()}? ${f.name},');
        }
      }
    });
    w.writeln('}) =>');
    w.indent(() {
      w.writeln('${modelName}Model(');
      w.indent(() {
        for (final f in m.fields) {
          if (f.isNullable) {
            w.writeln(
              '${f.name}: ${f.name} != null ? ${f.name}() : this.${f.name},',
            );
          } else {
            w.writeln('${f.name}: ${f.name} ?? this.${f.name},');
          }
        }
      });
      w.writeln(');');
    });
  }
}

class ToStringGenerator implements FeatureGenerator {
  final String modelName;

  ToStringGenerator(this.modelName);

  @override
  String get name => 'toString';

  @override
  void generate(CodeWriter w, SemanticModel m) {
    final parts = m.fields.map((f) => '${f.name}: \$${f.name}').join(', ');
    w.writeln();
    w.writeln('@override');
    w.writeln("String toString() => '${modelName}Model($parts)';");
  }
}

class EqualityGenerator implements FeatureGenerator {
  final String modelName;
  final bool hasListFields;

  EqualityGenerator(this.modelName, this.hasListFields);

  @override
  String get name => 'equality';

  @override
  void generate(CodeWriter w, SemanticModel m) {
    _genOperatorEq(w, m);
    _genHashCode(w, m);
    if (hasListFields) _genListHelpers(w);
  }

  void _genOperatorEq(CodeWriter w, SemanticModel m) {
    w.writeln();
    w.writeln('@override');
    w.writeln('bool operator ==(Object other) {');
    w.indent(() {
      w.writeln('if (identical(this, other)) return true;');
      w.writeln('return other is ${modelName}Model &&');
      w.indent(() {
        for (int i = 0; i < m.fields.length; i++) {
          final f = m.fields[i];
          final last = i == m.fields.length - 1;
          final sep = last ? ';' : ' &&';
          if (f.type.isList) {
            w.writeln('_listEquals(other.${f.name}, ${f.name})$sep');
          } else {
            w.writeln('other.${f.name} == ${f.name}$sep');
          }
        }
      });
    });
    w.writeln('}');
  }

  void _genHashCode(CodeWriter w, SemanticModel m) {
    w.writeln();
    w.writeln('@override');
    if (m.fields.isEmpty) {
      w.writeln('int get hashCode => 0;');
    } else {
      w.writeln('int get hashCode =>');
      w.indent(() {
        for (int i = 0; i < m.fields.length; i++) {
          final f = m.fields[i];
          final last = i == m.fields.length - 1;
          final sep = last ? ';' : ' ^';
          if (f.type.isList) {
            w.writeln('_listHashCode(${f.name})$sep');
          } else {
            w.writeln('${f.name}.hashCode$sep');
          }
        }
      });
    }
  }

  void _genListHelpers(CodeWriter w) {
    w.writeln();
    w.writeln('static bool _listEquals<T>(List<T>? a, List<T>? b) {');
    w.indent(() {
      w.writeln('if (a == null || b == null) return a == b;');
      w.writeln('if (a.length != b.length) return false;');
      w.writeln('for (int i = 0; i < a.length; i++) {');
      w.indent(() {
        w.writeln('if (a[i] != b[i]) return false;');
      });
      w.writeln('}');
      w.writeln('return true;');
    });
    w.writeln('}');
    w.writeln();
    w.writeln('static int _listHashCode<T>(List<T>? list) {');
    w.indent(() {
      w.writeln('if (list == null) return 0;');
      w.writeln('return list.fold(0, (prev, e) => prev ^ e.hashCode);');
    });
    w.writeln('}');
  }
}

// ─────────────────────────────────────────────
// GENERATOR PIPELINE: Orchestrates features
// ─────────────────────────────────────────────
class GeneratorPipeline {
  final String sourcePath;
  final String outputPath;
  final List<FeatureGenerator> features;

  GeneratorPipeline({
    required this.sourcePath,
    required this.outputPath,
    List<FeatureGenerator>? features,
  }) : features = features ?? _defaultFeatures(sourcePath, outputPath, '');

  static List<FeatureGenerator> _defaultFeatures(
    String src,
    String out,
    String modelName,
  ) => [
    FieldsGenerator(),
    ConstructorGenerator(modelName),
    JsonGenerator(modelName),
    CopyWithGenerator(modelName),
    ToStringGenerator(modelName),
  ];

  String generate(SemanticModel model) {
    final importPath = p
        .relative(sourcePath, from: p.dirname(outputPath))
        .replaceAll('\\', '/');

    final w = CodeWriter();
    w.writeln('// GENERATED CODE - DO NOT MODIFY BY HAND');
    w.writeln('// Generated by macrepl');
    w.writeln('// ignore_for_file: type=lint\n');
    w.writeln("import '$importPath';\n");

    w.writeln('class ${model.name}Model implements ${model.name} {');
    w.indent(() {
      for (final gen in features) {
        if (gen is FieldsGenerator) gen.generate(w, model);
        if (gen is ConstructorGenerator) gen.generate(w, model);
        if (gen is JsonGenerator) gen.generate(w, model);
        if (gen is CopyWithGenerator) gen.generate(w, model);
        if (gen is ToStringGenerator) gen.generate(w, model);
      }

      final hasListFields = model.fields.any((f) => f.type.isList);
      if (hasListFields) {
        (EqualityGenerator(model.name, true)).generate(w, model);
      } else {
        (EqualityGenerator(model.name, false)).generate(w, model);
      }
    });
    w.writeln('}');
    w.writeln();

    return w.build();
  }
}

// ─────────────────────────────────────────────
// RUNNER: File processing & watch mode
// ─────────────────────────────────────────────
enum _Result { generated, unchanged, skipped, error }

class MacReplRunner {
  final CliOptions opts;
  final String _root;
  final diagnostics = <Diagnostic>[];

  MacReplRunner(this.opts) : _root = Directory.current.path;

  Future<void> buildAll() async {
    final sw = Stopwatch()..start();
    int generated = 0, errors = 0, skipped = 0;

    for (final file in _dartFiles()) {
      switch (await _processFile(file)) {
        case _Result.generated:
          generated++;
        case _Result.error:
          errors++;
        case _Result.skipped:
          skipped++;
        case _Result.unchanged:
          break;
      }
    }

    sw.stop();
    final errPart = errors > 0 ? ', ${_C.red}$errors error(s)${_C.reset}' : '';
    final skipPart = opts.verbose && skipped > 0 ? ', $skipped skipped' : '';
    print(
      '\nGenerated ${_C.bold}$generated${_C.reset} file(s)'
      '$errPart$skipPart  ${_C.dim('(${sw.elapsedMilliseconds}ms)')}',
    );

    if (diagnostics.isNotEmpty) {
      print('\n${_C.warn('Diagnostics:')}');
      for (final d in diagnostics) {
        print(d.format());
      }
    }
  }

  Future<void> watch() async {
    print(_C.info('👀  Watching $_root …\n'));
    await buildAll();

    final debounce = <String, Timer>{};

    final sub = Directory(_root).watch(recursive: true).listen((event) {
      final path = p.normalize(event.path);
      if (!_isTargetFile(path)) return;
      debounce[path]?.cancel();
      debounce[path] = Timer(const Duration(milliseconds: 300), () async {
        final ts = DateTime.now().toString().substring(11, 19);
        print('\n${_C.dim('[$ts]')} ${_C.info('Changed:')} ${_rel(path)}');
        await _processFile(File(path));
      });
    });

    ProcessSignal.sigint.watch().first.then((_) {
      print('\n${_C.dim('Shutting down…')}');
      sub.cancel();
      exit(0);
    });

    await Completer<void>().future;
  }

  Iterable<File> _dartFiles() sync* {
    for (final e in Directory(_root).listSync(recursive: true)) {
      if (e is File && _isTargetFile(e.path)) yield e;
    }
  }

  bool _isTargetFile(String path) {
    if (!path.endsWith('.dart')) return false;
    if (path.endsWith('.g.dart')) return false;
    final n = path.replaceAll('\\', '/');
    if (n.contains('/.dart_tool/')) return false;
    if (n.contains('/build/')) return false;
    return true;
  }

  Future<_Result> _processFile(File file) async {
    try {
      final content = await file.readAsString();

      if (!content.contains('MacRepl')) {
        if (opts.verbose) print(_C.dim('  skip  ${_rel(file.path)}'));
        return _Result.skipped;
      }

      final parser = Parser(file.path, content);
      final models = parser.parse();
      diagnostics.addAll(parser.diagnostics);

      if (models.isEmpty) {
        if (opts.verbose) {
          print(_C.dim('  skip  ${_rel(file.path)} (no MacRepl subclasses)'));
        }
        return _Result.skipped;
      }

      final outPath = p.setExtension(file.path, '.g.dart');
      final pipeline = GeneratorPipeline(
        sourcePath: file.path,
        outputPath: outPath,
      );

      final generated = models.map((m) => pipeline.generate(m)).join('\n');

      if (opts.dryRun) {
        print(_C.warn('[dry-run] Would write: ${_rel(outPath)}'));
        if (opts.verbose) print(_C.dim(generated));
        return _Result.generated;
      }

      final outFile = File(outPath);
      if (outFile.existsSync() && await outFile.readAsString() == generated) {
        return _Result.unchanged;
      }

      await outFile.writeAsString(generated);
      print(_C.ok('Generated: ${_rel(outPath)}'));
      return _Result.generated;
    } on FileSystemException catch (e) {
      diagnostics.add(
        Diagnostic(file: file.path, message: 'File error: ${e.message}'),
      );
      return _Result.error;
    } catch (e) {
      diagnostics.add(
        Diagnostic(file: file.path, message: 'Generation failed: $e'),
      );
      return _Result.error;
    }
  }

  String _rel(String path) => p.relative(path, from: _root);
}

// ─────────────────────────────────────────────
// CLI: Command-line interface
// ─────────────────────────────────────────────
class CliOptions {
  final bool dryRun;
  final bool verbose;
  const CliOptions({this.dryRun = false, this.verbose = false});
}

class MacReplCli {
  static const _version = '2.0.0';

  static void run(List<String> args) {
    final flags = <String>{};
    final positional = <String>[];

    for (final a in args) {
      if (a.startsWith('--')) {
        flags.add(a.substring(2));
      } else {
        positional.add(a);
      }
    }

    if (flags.contains('help') || flags.contains('h')) {
      _printHelp();
      return;
    }
    if (flags.contains('version') || flags.contains('v')) {
      print('macrepl $_version');
      return;
    }

    final cmd = positional.isEmpty ? 'build' : positional.first;
    final opts = CliOptions(
      dryRun: flags.contains('dry-run'),
      verbose: flags.contains('verbose'),
    );

    switch (cmd) {
      case 'build':
        _runAsync(() => MacReplRunner(opts).buildAll());
      case 'watch':
        _runAsync(() => MacReplRunner(opts).watch());
      default:
        stderr.writeln(_C.err('Unknown command: "$cmd"'));
        _printHelp();
        exitCode = 1;
    }
  }

  static void _runAsync(Future<void> Function() fn) async {
    try {
      await fn();
    } catch (e, st) {
      stderr.writeln(_C.err('Fatal: $e'));
      stderr.writeln(_C.dim(st.toString()));
      exitCode = 1;
    }
  }

  static void _printHelp() {
    print('''
${_C.bold}macrepl${_C.reset} – Dart model code generator  v$_version

${_C.bold}How it works:${_C.reset}
  Any abstract class that extends/implements MacRepl is picked up
  automatically — no annotation needed.

  abstract class User extends MacRepl {
    String get name;
    int get age;
    Address? get address;
  }

${_C.bold}Usage:${_C.reset}
  macrepl [command] [options]

${_C.bold}Commands:${_C.reset}
  build    Generate .g.dart files  ${_C.dim('(default)')}
  watch    Re-generate on file change

${_C.bold}Options:${_C.reset}
  --dry-run    Print what would be generated without writing
  --verbose    Show skipped files and extra detail
  --version    Print version
  --help       Show this help

${_C.bold}Examples:${_C.reset}
  macrepl
  macrepl build --dry-run
  macrepl watch --verbose

${_C.bold}Architecture:${_C.reset}
  CLI → Runner → Parser → Semantic Model → Generator Pipeline
       ↓              ↓         ↓              ↓
      File         AST      Type System    Feature Generators
    watching      analysis   checking       (composable)
''');
  }
}

// ─────────────────────────────────────────────
// MAIN
// ─────────────────────────────────────────────
abstract class MacRepl {
  const MacRepl();
}

void main(List<String> args) {
  MacReplCli.run(args);
}
