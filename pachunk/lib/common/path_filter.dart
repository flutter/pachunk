/// Gitignore-style path filter supporting both glob and regular expression rules.
///
/// Rules are evaluated in order (last matching rule wins):
/// - Unprefixed patterns **exclude (ignore)** matching paths (e.g. `.git/**`, `dev/**`, `^(\.git|dev)/`).
/// - Patterns prefixed with `!` **re-include (unignore)** matching paths (e.g. `!dev/.dartignore`).
///
/// Pattern syntax:
/// - **Explicit Regex**: `re:<pattern>`, `regex:<pattern>`, or `/<pattern>/`.
/// - **Explicit Glob**: `glob:<pattern>`.
/// - **Auto-detected**: Patterns containing explicit regex anchors (`^`, `$`) or regex character class
///   escapes (`\d`, `\D`, `\w`, `\W`, `\s`, `\S`, `\b`, `\B`) are compiled as [RegExp];
///   all other patterns are compiled as globs (`*`, `**`, `?`, `[abc]`, `[!abc]`, `{a,{b,c}}`).
class PathFilter {
  final List<PathFilterRule> rules;

  const PathFilter(this.rules);

  /// An empty filter that allows all paths.
  static const PathFilter empty = PathFilter([]);

  bool get isEmpty => rules.isEmpty;
  bool get isNotEmpty => rules.isNotEmpty;

  /// Parses CLI `--filter` option values, splitting top-level comma-separated
  /// patterns while preserving commas inside `{a,b}`, `[...]`, or `(...)`.
  static List<String> parseCliPatterns(Iterable<String> rawOptions) {
    final result = <String>[];
    for (final raw in rawOptions) {
      final trimmed = raw.trim();
      if (trimmed.isNotEmpty) {
        _splitTopLevelCommas(trimmed, result, trackParens: true);
      }
    }
    return result;
  }

  static void _splitTopLevelCommas(
    String input,
    List<String> out, {
    required bool trackParens,
    bool trimParts = true,
  }) {
    int depth = 0;
    int start = 0;
    for (int i = 0; i < input.length; i++) {
      final ch = input.codeUnitAt(i);
      if (ch == 0x5C /* \ */ ) {
        i++;
        continue;
      }
      if (_isOpeningGroupDelimiter(ch, trackParens: trackParens)) {
        depth++;
      } else if (_isClosingGroupDelimiter(ch, trackParens: trackParens)) {
        if (depth > 0) depth--;
      } else if (ch == 0x2C /* , */ && depth == 0) {
        _addSplitPart(input.substring(start, i), out, trimParts: trimParts);
        start = i + 1;
      }
    }
    _addSplitPart(input.substring(start), out, trimParts: trimParts);
  }

  static bool _isOpeningGroupDelimiter(int ch, {required bool trackParens}) =>
      ch == 0x7B /* { */ ||
      ch == 0x5B /* [ */ ||
      (trackParens && ch == 0x28 /* ( */ );

  static bool _isClosingGroupDelimiter(int ch, {required bool trackParens}) =>
      ch == 0x7D /* } */ ||
      ch == 0x5D /* ] */ ||
      (trackParens && ch == 0x29 /* ) */ );

  static void _addSplitPart(
    String rawPart,
    List<String> out, {
    required bool trimParts,
  }) {
    if (!trimParts) {
      out.add(rawPart);
      return;
    }
    final part = rawPart.trim();
    if (part.isNotEmpty) out.add(part);
  }

  /// Constructs a [PathFilter] from an ordered list of glob or regex pattern strings.
  factory PathFilter.fromPatterns(Iterable<String> patterns) {
    final expanded = parseCliPatterns(patterns);
    if (expanded.isEmpty) return empty;
    final parsedRules = <PathFilterRule>[
      for (final pat in expanded) ?PathFilterRule.parse(pat),
    ];
    return parsedRules.isEmpty ? empty : PathFilter(parsedRules);
  }

  /// Alias for [PathFilter.fromPatterns] when parsing `--filter` CLI options.
  factory PathFilter.fromCliPatterns(Iterable<String> patterns) =
      PathFilter.fromPatterns;

  /// Returns a new [PathFilter] combining `this` with [other] (rules in [other] are evaluated after `this`).
  PathFilter merge(PathFilter? other) {
    if (other == null || other.isEmpty) return this;
    if (isEmpty) return other;
    return PathFilter([...rules, ...other.rules]);
  }

  /// Returns a new [PathFilter] with additional [patterns] appended.
  PathFilter addPatterns(Iterable<String> patterns) =>
      merge(PathFilter.fromPatterns(patterns));

  /// Evaluates whether [relativePath] is ignored (excluded) by this filter.
  ///
  /// Returns `false` if no rule matches, `true` if the last matching rule is an
  /// ignore rule, or `false` if the last matching rule is a negated (`!`) rule.
  bool isIgnored(String relativePath, {bool isDirectory = false}) {
    if (rules.isEmpty) return false;
    final norm = _normalizeCandidatePath(relativePath);
    if (norm.isEmpty) return false;

    bool ignored = false;
    for (final rule in rules) {
      if (rule.matches(norm, isDirectory: isDirectory)) {
        ignored = !rule.isNegated;
      }
    }
    return ignored;
  }

  static String _normalizeCandidatePath(String relativePath) {
    var norm = relativePath.replaceAll('\\', '/');
    while (norm.startsWith('./')) {
      norm = norm.substring(2);
    }
    while (norm.startsWith('/')) {
      norm = norm.substring(1);
    }
    return norm;
  }

  /// Evaluates whether [relativePath] is allowed (not ignored) by this filter.
  bool isAllowed(String relativePath, {bool isDirectory = false}) =>
      !isIgnored(relativePath, isDirectory: isDirectory);
}

/// A single compiled glob or regular expression rule within a [PathFilter].
class PathFilterRule {
  final String rawPattern;
  final bool isNegated;
  final bool isRegex;
  final RegExp regex;

  const PathFilterRule({
    required this.rawPattern,
    required this.isNegated,
    required this.isRegex,
    required this.regex,
  });

  static PathFilterRule _buildRegexRule(
    String raw,
    String body, {
    required bool isNegated,
    bool caseSensitive = true,
  }) => PathFilterRule(
    rawPattern: raw,
    isNegated: isNegated,
    isRegex: true,
    regex: RegExp(body, caseSensitive: caseSensitive),
  );

  static PathFilterRule _buildGlobRule(
    String raw,
    String body, {
    required bool isNegated,
  }) => PathFilterRule(
    rawPattern: raw,
    isNegated: isNegated,
    isRegex: false,
    regex: _compileGlobToRegExp(body, isNegated: isNegated),
  );

  static PathFilterRule? parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.startsWith('#')) return null;

    bool isNegated = false;
    String expr = trimmed;
    if (expr.startsWith(r'\!')) {
      expr = expr.substring(1);
    } else if (expr.startsWith('!')) {
      isNegated = true;
      expr = expr.substring(1).trim();
    }
    if (expr.isEmpty) return null;

    final explicit = _tryParseExplicitPrefix(raw, expr, isNegated: isNegated);
    if (explicit != null) return explicit;

    if (_looksLikeRawRegex(expr)) {
      return _buildRegexRule(raw, expr, isNegated: isNegated);
    }
    return _buildGlobRule(raw, expr, isNegated: isNegated);
  }

  static PathFilterRule? _tryParseExplicitPrefix(
    String raw,
    String expr, {
    required bool isNegated,
  }) {
    if (expr.startsWith('glob:')) {
      return _buildGlobRule(raw, expr.substring(5), isNegated: isNegated);
    }
    final parsedRegex = _extractExplicitRegexBody(expr);
    if (parsedRegex == null) return null;
    return _buildRegexRule(
      raw,
      parsedRegex.body,
      isNegated: isNegated,
      caseSensitive: parsedRegex.caseSensitive,
    );
  }

  static ({String body, bool caseSensitive})? _extractExplicitRegexBody(
    String expr,
  ) {
    if (expr.startsWith('re-i:') || expr.startsWith('regex-i:')) {
      final prefixLen = expr.startsWith('re-i:') ? 5 : 8;
      return (body: expr.substring(prefixLen), caseSensitive: false);
    }
    if (expr.startsWith('re:') || expr.startsWith('regex:')) {
      final rawBody = expr.substring(expr.startsWith('re:') ? 3 : 6);
      if (rawBody.startsWith('(?i)')) {
        return (body: rawBody.substring(4), caseSensitive: false);
      }
      return (body: rawBody, caseSensitive: true);
    }
    if (expr.length >= 3 && expr.startsWith('/') && expr.endsWith('/i')) {
      return (body: expr.substring(1, expr.length - 2), caseSensitive: false);
    }
    if (expr.length >= 2 && expr.startsWith('/') && expr.endsWith('/')) {
      return (body: expr.substring(1, expr.length - 1), caseSensitive: true);
    }
    return null;
  }

  bool matches(String normalizedPath, {bool isDirectory = false}) {
    if (regex.hasMatch(normalizedPath)) return true;
    if (isDirectory && !normalizedPath.endsWith('/')) {
      return regex.hasMatch('$normalizedPath/');
    }
    return false;
  }

  static final RegExp _kRegexEscapeIndicator = RegExp(r'\\[dDwWsSbB]');

  static bool _looksLikeRawRegex(String expr) {
    if (expr.startsWith('^') || expr.endsWith(r'$')) return true;
    return _kRegexEscapeIndicator.hasMatch(expr);
  }

  static bool _isGlobEscapableChar(String ch) =>
      ch == '*' ||
      ch == '?' ||
      ch == '[' ||
      ch == ']' ||
      ch == '{' ||
      ch == '}' ||
      ch == '!' ||
      ch == ',' ||
      ch == '(' ||
      ch == ')';

  /// Normalizes unescaped Windows path separators (`\`) to `/` while preserving
  /// backslash escapes before glob metacharacters (`\*`, `\?`, `\[`, `\]`, `\{`, `\}`, etc.).
  static String _normalizeGlobSlashes(String glob) {
    if (!glob.contains(r'\')) return glob;
    if (_looksLikeWindowsPathGlob(glob)) {
      return glob.replaceAll(r'\', '/');
    }
    final sb = StringBuffer();
    for (int i = 0; i < glob.length; i++) {
      final ch = glob[i];
      if (ch == r'\' &&
          i + 1 < glob.length &&
          _isGlobEscapableChar(glob[i + 1])) {
        sb.write(r'\');
        sb.write(glob[i + 1]);
        i++;
      } else if (ch == r'\') {
        sb.write('/');
      } else {
        sb.write(ch);
      }
    }
    return sb.toString();
  }

  static bool _looksLikeWindowsPathGlob(String glob) {
    if (glob.contains('/')) return false;
    for (int i = 0; i < glob.length - 1; i++) {
      if (glob[i] == r'\' && !_isGlobEscapableChar(glob[i + 1])) {
        return true;
      }
    }
    return false;
  }

  static RegExp _compileGlobToRegExp(String glob, {required bool isNegated}) {
    var clean = _normalizeGlobSlashes(glob).trim();
    while (clean.startsWith('./')) {
      clean = clean.substring(2);
    }
    final hasLeadingSlash = clean.startsWith('/');
    while (clean.startsWith('/')) {
      clean = clean.substring(1);
    }
    final hasTrailingSlash = clean.endsWith('/');
    while (clean.endsWith('/')) {
      clean = clean.substring(0, clean.length - 1);
    }

    if (clean.isEmpty) {
      return RegExp(r'^$');
    }

    bool matchSubtree = hasTrailingSlash;
    if (clean.endsWith('/**')) {
      clean = clean.substring(0, clean.length - 3);
      matchSubtree = true;
    }

    final hasInternalSlash = clean.contains('/');
    final bool matchAnyDepth =
        !hasLeadingSlash &&
        !hasInternalSlash &&
        (clean.startsWith('.') || clean.startsWith('*'));

    final bool hasWildcardExt =
        clean.startsWith('*.') && !clean.endsWith('.dSYM');
    if (!isNegated && !hasWildcardExt && !hasInternalSlash) {
      matchSubtree = true;
    }

    final bodyRegex = _translateGlobBody(clean);
    final prefix = matchAnyDepth ? r'^(?:.+/)?' : r'^';
    final suffix = matchSubtree ? r'(?:/.*)?$' : r'$';
    return RegExp('$prefix$bodyRegex$suffix');
  }

  static String _translateGlobBody(String pattern) {
    final sb = StringBuffer();
    int i = 0;
    while (i < pattern.length) {
      final starStep = _tryTranslateDoubleStar(pattern, i, sb);
      if (starStep > 0) {
        i += starStep;
        continue;
      }
      final ch = pattern[i];
      if (ch == r'\' && i + 1 < pattern.length) {
        sb.write(RegExp.escape(pattern[i + 1]));
        i += 2;
      } else if (ch == '{') {
        i = _translateBraceGroup(pattern, i, sb);
      } else if (ch == '[') {
        i = _translateBracketClass(pattern, i, sb);
      } else {
        _translateSingleGlobChar(ch, sb);
        i++;
      }
    }
    return sb.toString();
  }

  static int _tryTranslateDoubleStar(String pattern, int i, StringBuffer sb) {
    if (pattern.startsWith('/**/', i)) {
      sb.write('(?:/|/.+/)');
      return 4;
    }
    if (i == 0 && pattern.startsWith('**/')) {
      sb.write('(?:.+/)?');
      return 3;
    }
    if (pattern.startsWith('**', i)) {
      sb.write('.*');
      return 2;
    }
    return 0;
  }

  static void _translateSingleGlobChar(String ch, StringBuffer sb) {
    switch (ch) {
      case '*':
        sb.write('[^/]*');
      case '?':
        sb.write('[^/]');
      case '.':
      case '+':
      case '^':
      case r'$':
      case '(':
      case ')':
      case '}':
      case ']':
      case '|':
      case r'\':
        sb.write('\\$ch');
      default:
        sb.write(ch);
    }
  }

  static int _translateBraceGroup(
    String pattern,
    int openIdx,
    StringBuffer sb,
  ) {
    final closeIdx = _findClosingBrace(pattern, openIdx);
    if (closeIdx == -1) {
      sb.write(r'\{');
      return openIdx + 1;
    }
    final inner = pattern.substring(openIdx + 1, closeIdx);
    final rawAlts = <String>[];
    PathFilter._splitTopLevelCommas(
      inner,
      rawAlts,
      trackParens: false,
      trimParts: false,
    );
    final alts = rawAlts.map(_translateGlobBody).join('|');
    sb.write('(?:$alts)');
    return closeIdx + 1;
  }

  static int _translateBracketClass(
    String pattern,
    int openIdx,
    StringBuffer sb,
  ) {
    final closeIdx = _findClosingBracket(pattern, openIdx);
    if (closeIdx == -1) {
      sb.write(r'\[');
      return openIdx + 1;
    }
    var inner = pattern.substring(openIdx + 1, closeIdx);
    if (inner.startsWith('!') || inner.startsWith('^')) {
      inner = '^${inner.substring(1)}';
    }
    sb.write('[$inner]');
    return closeIdx + 1;
  }

  static int _findClosingBracket(String s, int openIdx) {
    int i = openIdx + 1;
    if (i < s.length && (s[i] == '!' || s[i] == '^')) i++;
    if (i < s.length && s[i] == ']') i++;
    while (i < s.length) {
      if (s[i] == r'\') {
        i += 2;
        continue;
      }
      if (s[i] == ']') return i;
      i++;
    }
    return -1;
  }

  static int _findClosingBrace(String s, int openIdx) {
    int depth = 0;
    for (int i = openIdx; i < s.length; i++) {
      if (s[i] == r'\') {
        i++;
        continue;
      }
      if (s[i] == '{') {
        depth++;
      } else if (s[i] == '}') {
        depth--;
        if (depth == 0) return i;
      }
    }
    return -1;
  }
}
