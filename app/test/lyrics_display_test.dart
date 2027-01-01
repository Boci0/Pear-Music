import 'package:flutter_test/flutter_test.dart';
import 'package:peerm_app/services/lyrics_display.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('word glow defaults to word by word and remembers the choice',
      () async {
    SharedPreferences.setMockInitialValues({});
    await LyricsDisplay.init(await SharedPreferences.getInstance());
    expect(LyricsDisplay.wordGlow.value, WordGlowMode.estimated);

    await LyricsDisplay.setWordGlow(WordGlowMode.off);
    LyricsDisplay.wordGlow.value = WordGlowMode.estimated;
    await LyricsDisplay.init(await SharedPreferences.getInstance());
    expect(LyricsDisplay.wordGlow.value, WordGlowMode.off);
    await LyricsDisplay.setWordGlow(WordGlowMode.estimated);
  });

  test('the old "Exact only" setting loads as word by word', () async {
    SharedPreferences.setMockInitialValues({'peerm_lyrics_word_glow': 'exact'});
    await LyricsDisplay.init(await SharedPreferences.getInstance());
    expect(LyricsDisplay.wordGlow.value, WordGlowMode.estimated);
  });

  test('keep screen on defaults to on and remembers being turned off', () async {
    SharedPreferences.setMockInitialValues({});
    await LyricsDisplay.init(await SharedPreferences.getInstance());
    expect(LyricsDisplay.keepScreenOn.value, isTrue);

    await LyricsDisplay.setKeepScreenOn(false);
    await LyricsDisplay.init(await SharedPreferences.getInstance());
    expect(LyricsDisplay.keepScreenOn.value, isFalse);
  });
}
