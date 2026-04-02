class ModelInfo {
  final String className;
  ModelInfo(this.className);
}

void main() {
  var m = ModelInfo('Hello');
  print('// Auto-generated code for ${m.className}');

  // Test regex
  var line = 'abstract class Hello {';
  var match = RegExp(r'(?:abstract\s+)?class\s+(\w+)').firstMatch(line);
  print('Match: ${match?.group(1)}');
}
