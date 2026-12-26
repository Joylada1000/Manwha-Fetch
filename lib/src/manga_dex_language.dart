/// MangaDex chapter languages offered in Settings.
enum MangaDexLanguage {
  english('en', 'English'),
  spanish('es', 'Spanish'),
  spanishLatam('es-la', 'Spanish (LatAm)'),
  french('fr', 'French'),
  portugueseBrazil('pt-br', 'Portuguese (BR)'),
  japanese('ja', 'Japanese'),
  korean('ko', 'Korean'),
  chinese('zh', 'Chinese');

  const MangaDexLanguage(this.code, this.label);

  final String code;
  final String label;

  static MangaDexLanguage? tryParse(String? code) {
    for (final language in values) {
      if (language.code == code) return language;
    }
    return null;
  }
}

String mangaDexLanguageLabel(String code) => MangaDexLanguage.tryParse(code)?.label ?? code;
