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
// CLI entry
// ─────────────────────────────────────────────
class MacReplCli {
  static const _version = '1.1.0';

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
''');
  }
}

// ─────────────────────────────────────────────
// Options
// ─────────────────────────────────────────────
class CliOptions {
  final bool dryRun;
  final bool verbose;
  const CliOptions({this.dryRun = false, this.verbose = false});
}

// ─────────────────────────────────────────────
// Runner
// ─────────────────────────────────────────────
enum _Result { generated, unchanged, skipped, error }

class MacReplRunner {
  final CliOptions opts;
  final String _root;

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

      // Quick pre-check: skip files with no MacRepl reference at all
      if (!content.contains('MacRepl')) {
        if (opts.verbose) print(_C.dim('  skip  ${_rel(file.path)}'));
        return _Result.skipped;
      }

      final models = ModelParser.parse(file.path, content);
      if (models.isEmpty) {
        if (opts.verbose) {
          print(_C.dim('  skip  ${_rel(file.path)} (no MacRepl subclasses)'));
        }
        return _Result.skipped;
      }

      final outPath = p.setExtension(file.path, '.g.dart');
      final generated = CodeGenerator.generateFile(file.path, outPath, models);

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
      stderr.writeln(_C.err('File error ${_rel(file.path)}: ${e.message}'));
      return _Result.error;
    } catch (e) {
      stderr.writeln(_C.err('Error in ${_rel(file.path)}: $e'));
      return _Result.error;
    }
  }

  String _rel(String path) => p.relative(path, from: _root);
}

// ─────────────────────────────────────────────
// Parser — detects classes that extend/implement MacRepl
// ─────────────────────────────────────────────
class ModelParser {
  static List<Model> parse(String path, String content) {
    final unit = parseString(content: content, path: path).unit;
    final models = <Model>[];

    for (final decl in unit.declarations) {
      if (decl is! ClassDeclaration) continue;
      if (decl.abstractKeyword == null) continue;

      // Accept: extends MacRepl  OR  implements MacRepl  OR  with MacRepl
      final extendsMacRepl = _referencesMacRepl(decl);
      if (!extendsMacRepl) continue;

      final fields = <Field>[];
      for (final member in decl.members) {
        if (member is MethodDeclaration &&
            member.isGetter &&
            member.body is EmptyFunctionBody) {
          fields.add(
            Field(
              type: member.returnType?.toSource() ?? 'dynamic',
              name: member.name.lexeme,
            ),
          );
        }
      }

      if (fields.isEmpty) continue;
      models.add(Model(decl.name.lexeme, fields));
    }

    return models;
  }

  static bool _referencesMacRepl(ClassDeclaration decl) {
    // extends
    if (decl.extendsClause?.superclass.name2.lexeme == 'MacRepl') return true;
    // implements
    final imp = decl.implementsClause;
    if (imp != null) {
      for (final t in imp.interfaces) {
        if (t.name2.lexeme == 'MacRepl') return true;
      }
    }
    // with (mixin)
    final mix = decl.withClause;
    if (mix != null) {
      for (final t in mix.mixinTypes) {
        if (t.name2.lexeme == 'MacRepl') return true;
      }
    }
    return false;
  }
}

// ─────────────────────────────────────────────
// Code generator
// ─────────────────────────────────────────────
class CodeGenerator {
  static String generateFile(
    String sourcePath,
    String outputPath,
    List<Model> models,
  ) {
    final importPath = p
        .relative(sourcePath, from: p.dirname(outputPath))
        .replaceAll('\\', '/');

    final b = StringBuffer()
      ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND')
      ..writeln('// Generated by macrepl')
      ..writeln('// ignore_for_file: type=lint\n')
      ..writeln("import '$importPath';\n");

    for (final m in models) {
      b.write(_ModelWriter(m).generate());
    }
    return b.toString();
  }
}

// ─────────────────────────────────────────────
// Per-model writer
// ─────────────────────────────────────────────
class _ModelWriter {
  final Model model;
  late final String _cls; // e.g. UserModel

  _ModelWriter(this.model) : _cls = '${model.name}Model';

  String generate() {
    final b = StringBuffer()
      ..writeln('class $_cls implements ${model.name} {')
      ..write(_genFields())
      ..write(_genConstructor())
      ..write(_genFromJson())
      ..write(_genToJson())
      ..write(_genCopyWith())
      ..write(_genToString())
      ..write(_genEquality());
    if (_hasListField) b.write(_genListHelpers());
    b.writeln('}\n');
    return b.toString();
  }

  // ── fields ───────────────────────────────────

  String _genFields() {
    final b = StringBuffer('\n');
    for (final f in model.fields) {
      b.writeln('  @override');
      b.writeln('  final ${f.type} ${f.name};');
    }
    return b.toString();
  }

  // ── constructor ──────────────────────────────
  // required for non-nullable, optional (no default) for nullable

  String _genConstructor() {
    final b = StringBuffer('\n  const $_cls({\n');
    for (final f in model.fields) {
      if (f.nullable) {
        b.writeln('    this.${f.name},');
      } else {
        b.writeln('    required this.${f.name},');
      }
    }
    b.writeln('  });\n');
    return b.toString();
  }

  // ── fromJson ─────────────────────────────────

  String _genFromJson() {
    final b = StringBuffer(
      '  factory $_cls.fromJson(Map<String, dynamic> json) =>\n'
      '      $_cls(\n',
    );
    for (final f in model.fields) {
      b.writeln('        ${f.name}: ${_fromJsonExpr(f)},');
    }
    b.writeln('      );\n');
    return b.toString();
  }

  String _fromJsonExpr(Field f) {
    final k = "'${f.name}'";

    // ── List<X> ──────────────────────────────────
    if (f.isList) {
      final elem = f.listElementType!;

      // The raw value from json — always cast as nullable first
      const raw = 'json[\$k] as List<dynamic>?';

      if (f.nullable) {
        // nullable List<X>? → use ?. chain, result can be null
        if (elem == 'DateTime') {
          return "(json[$k] as List<dynamic>?)"
              "?.map((e) => DateTime.parse(e as String)).toList()";
        }
        if (_Utils.isModel(elem)) {
          return "(json[$k] as List<dynamic>?)"
              "?.map((e) => ${elem}Model.fromJson(e as Map<String, dynamic>)).toList()";
        }
        return "(json[$k] as List<dynamic>?)?.cast<$elem>()";
      } else {
        // non-nullable List<X> → coalesce to empty, then map/cast
        if (elem == 'DateTime') {
          return "((json[$k] as List<dynamic>?) ?? const [])"
              ".map((e) => DateTime.parse(e as String)).toList()";
        }
        if (_Utils.isModel(elem)) {
          return "((json[$k] as List<dynamic>?) ?? const [])"
              ".map((e) => ${elem}Model.fromJson(e as Map<String, dynamic>)).toList()";
        }
        return "((json[$k] as List<dynamic>?) ?? const []).cast<$elem>()";
      }
    }

    // ── DateTime ─────────────────────────────────
    if (f.baseType == 'DateTime') {
      if (f.nullable) {
        return "json[$k] == null ? null : DateTime.tryParse(json[$k] as String)";
      }
      return "DateTime.parse(json[$k] as String)";
    }

    // ── nested model ─────────────────────────────
    if (_Utils.isModel(f.baseType)) {
      final mt = '${f.baseType}Model';
      if (f.nullable) {
        return "json[$k] == null ? null"
            " : $mt.fromJson(json[$k] as Map<String, dynamic>)";
      }
      return "$mt.fromJson(json[$k] as Map<String, dynamic>)";
    }

    // ── primitive ────────────────────────────────
    // non-nullable primitive: still read as nullable cast, throw if absent
    if (f.nullable) {
      return "json[$k] as ${f.type}";
    }
    // non-nullable: cast to nullable first; if null throw a clear error
    return "json[$k] as ${f.type}? ?? "
        "(throw ArgumentError.notNull('${f.name}'))";
  }

  // ── toJson ───────────────────────────────────
  // Always cast nested model fields to their concrete XxxModel type
  // because the abstract interface doesn't declare toJson().

  String _genToJson() {
    final b = StringBuffer('  Map<String, dynamic> toJson() => {\n');
    for (final f in model.fields) {
      b.writeln("    '${f.name}': ${_toJsonExpr(f)},");
    }
    b.writeln('  };\n');
    return b.toString();
  }

  String _toJsonExpr(Field f) {
    // DateTime
    if (f.baseType == 'DateTime') {
      return f.nullable
          ? '${f.name}?.toIso8601String()'
          : '${f.name}.toIso8601String()';
    }

    // List<DateTime>
    if (f.isList && f.listElementType == 'DateTime') {
      return f.nullable
          ? '${f.name}?.map((e) => e.toIso8601String()).toList()'
          : '${f.name}.map((e) => e.toIso8601String()).toList()';
    }

    // List<ModelType>
    if (f.isList && _Utils.isModel(f.listElementType!)) {
      final mt = '${f.listElementType}Model';
      return f.nullable
          ? '${f.name}?.map((e) => (e as $mt).toJson()).toList()'
          : '${f.name}.map((e) => (e as $mt).toJson()).toList()';
    }

    // Nested model — cast to concrete type since interface has no toJson()
    if (_Utils.isModel(f.baseType)) {
      final mt = '${f.baseType}Model';
      return f.nullable
          ? '${f.name} == null ? null : (${f.name}! as $mt).toJson()'
          : '(${f.name} as $mt).toJson()';
    }

    return f.name;
  }

  // ── copyWith ─────────────────────────────────
  // nullable fields use ValueGetter sentinel so callers can explicitly pass null

  String _genCopyWith() {
    final b = StringBuffer('  $_cls copyWith({\n');
    for (final f in model.fields) {
      if (f.nullable) {
        b.writeln('    ${f.type} Function()? ${f.name},');
      } else {
        b.writeln('    ${f.type}? ${f.name},');
      }
    }
    b.writeln('  }) =>');
    b.writeln('      $_cls(');
    for (final f in model.fields) {
      if (f.nullable) {
        b.writeln(
          '        ${f.name}: ${f.name} != null ? ${f.name}() : this.${f.name},',
        );
      } else {
        b.writeln('        ${f.name}: ${f.name} ?? this.${f.name},');
      }
    }
    b.writeln('      );\n');
    return b.toString();
  }

  // ── toString ─────────────────────────────────

  String _genToString() {
    final parts = model.fields.map((f) => '${f.name}: \$${f.name}').join(', ');
    return '  @override\n'
        "  String toString() => '$_cls($parts)';\n\n";
  }

  // ── == and hashCode ───────────────────────────

  String _genEquality() {
    final b = StringBuffer(
      '  @override\n'
      '  bool operator ==(Object other) {\n'
      '    if (identical(this, other)) return true;\n'
      '    return other is $_cls &&\n',
    );
    for (int i = 0; i < model.fields.length; i++) {
      final f = model.fields[i];
      final last = i == model.fields.length - 1;
      final sep = last ? ';' : ' &&';
      if (f.isList) {
        b.writeln('        _listEquals(other.${f.name}, ${f.name})$sep');
      } else {
        b.writeln('        other.${f.name} == ${f.name}$sep');
      }
    }
    b.writeln('  }\n');

    b.writeln('  @override');
    if (model.fields.isEmpty) {
      b.writeln('  int get hashCode => 0;\n');
    } else {
      b.writeln('  int get hashCode =>');
      for (int i = 0; i < model.fields.length; i++) {
        final f = model.fields[i];
        final last = i == model.fields.length - 1;
        final sep = last ? ';' : ' ^';
        if (f.isList) {
          b.writeln('      _listHashCode(${f.name})$sep');
        } else {
          b.writeln('      ${f.name}.hashCode$sep');
        }
      }
      b.writeln();
    }
    return b.toString();
  }

  // ── list helpers ─────────────────────────────

  String _genListHelpers() => '''
  static bool _listEquals<T>(List<T>? a, List<T>? b) {
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static int _listHashCode<T>(List<T>? list) {
    if (list == null) return 0;
    return list.fold(0, (prev, e) => prev ^ e.hashCode);
  }

''';

  bool get _hasListField => model.fields.any((f) => f.isList);
}

// ─────────────────────────────────────────────
// Utilities
// ─────────────────────────────────────────────
class _Utils {
  static const _primitives = {
    'String',
    'int',
    'double',
    'bool',
    'num',
    'DateTime',
    'dynamic',
    'Object',
    'void',
  };

  static bool isModel(String type) {
    final base = type.replaceAll('?', '');
    if (base.startsWith('List')) return false;
    if (base.startsWith('Map')) return false;
    return !_primitives.contains(base);
  }
}

// ─────────────────────────────────────────────
// Domain models
// ─────────────────────────────────────────────
class Model {
  final String name;
  final List<Field> fields;
  const Model(this.name, this.fields);
}

class Field {
  final String type;
  final String name;
  const Field({required this.type, required this.name});

  bool get nullable => type.endsWith('?');
  String get baseType => type.replaceAll('?', '');
  bool get isList => baseType.startsWith('List<');

  String? get listElementType {
    if (!isList) return null;
    return baseType.substring(5, baseType.length - 1);
  }
}

// ─────────────────────────────────────────────
// MacRepl base class (user imports this)
// ─────────────────────────────────────────────
abstract class MacRepl {
  const MacRepl();
}
