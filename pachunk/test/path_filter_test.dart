import 'package:pachunk/common/path_filter.dart';
import 'package:test/test.dart';

void main() {
  group('PathFilter & PathFilterRule', () {
    test('Globs with parentheses do not crash and match literal parentheses [HIGH-3]', () {
      final filter = PathFilter.fromCliPatterns([
        'Program Files (x86)/**',
        'docs/report (final).pdf',
      ]);

      expect(filter.isAllowed('Program Files (x86)/App/bin/tool.exe'), isFalse);
      expect(filter.isAllowed('Program Files/App/bin/tool.exe'), isTrue);
      expect(filter.isAllowed('docs/report (final).pdf'), isFalse);
      expect(filter.isAllowed('docs/report final.pdf'), isTrue);
    });

    test('Character class negation [!...] and [^...] in globs [HIGH-3]', () {
      final filter = PathFilter.fromCliPatterns([
        'logs/shard_[!0-9].log',
        'tmp/cache_[^a-z].bin',
      ]);

      expect(filter.isAllowed('logs/shard_a.log'), isFalse);
      expect(filter.isAllowed('logs/shard_5.log'), isTrue);

      expect(filter.isAllowed('tmp/cache_1.bin'), isFalse);
      expect(filter.isAllowed('tmp/cache_x.bin'), isTrue);
    });

    test('Nested brace expansion {a,{b,c}} in globs [HIGH-3]', () {
      final filter = PathFilter.fromCliPatterns([
        'packages/{core,{android,ios}}/build/**',
        '!**/*.{dart,{yaml,json}}',
      ]);

      expect(filter.isAllowed('packages/core/build/out.dex'), isFalse);
      expect(filter.isAllowed('packages/android/build/out.dex'), isFalse);
      expect(filter.isAllowed('packages/ios/build/out.dex'), isFalse);
      expect(filter.isAllowed('packages/web/build/out.dex'), isTrue);

      // Negated nested brace re-includes .dart, .yaml, and .json inside excluded build/
      expect(filter.isAllowed('packages/android/build/config.yaml'), isTrue);
      expect(filter.isAllowed('packages/ios/build/meta.json'), isTrue);
      expect(filter.isAllowed('packages/core/build/gen.dart'), isTrue);
    });

    test('Backslash escapes in globs preserve literal metacharacters while normalizing path separators [HIGH-3]', () {
      final escapedStarRule = PathFilterRule.parse(
        r'glob:notes/\*important\*.txt',
      )!;
      expect(escapedStarRule.matches('notes/*important*.txt'), isTrue);
      expect(escapedStarRule.matches('notes/very_important_file.txt'), isFalse);

      final escapedQuestionAndBracket = PathFilterRule.parse(
        r'glob:items/file\?\[1\].dat',
      )!;
      expect(escapedQuestionAndBracket.matches('items/file?[1].dat'), isTrue);
      expect(escapedQuestionAndBracket.matches('items/fileA1.dat'), isFalse);

      // Unescaped backslashes normalize as directory separators
      final windowsSepRule = PathFilterRule.parse(r'bin\cache\**\*.stamp')!;
      expect(windowsSepRule.matches('bin/cache/engine/version.stamp'), isTrue);
    });

    test('Auto-detects raw regex anchors and regex character class escapes without misclassifying globs', () {
      final filter = PathFilter.fromCliPatterns([
        r'^secret_.*\d+\.key$',
        r'logs/\d+/debug\.log',
      ]);

      expect(filter.isAllowed('secret_token42.key'), isFalse);
      expect(filter.isAllowed('secret_token.key'), isTrue);
      expect(filter.isAllowed('logs/2026/debug.log'), isFalse);
      expect(filter.isAllowed('logs/latest/debug.log'), isTrue);
    });

    test('parseCliPatterns splits top-level commas without splitting braces, brackets, or parenthesized groups', () {
      final patterns = PathFilter.parseCliPatterns([
        r'build/**,packages/{a,b}/**,re:^foo_(a,b)_\d{1,3}$',
      ]);

      expect(
        patterns,
        equals(['build/**', 'packages/{a,b}/**', r're:^foo_(a,b)_\d{1,3}$']),
      );
    });
  });
}
