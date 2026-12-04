"""The app's languages, besides English (the source language).

Kept in step with `AppLanguage` in the app (Settings › Language) and with the
String Catalogs. `--xcodebuild` prints the `-exportLanguage` flags for
`xcodebuild -exportLocalizations`.
"""
import sys

# Xcode language codes. Chinese is Simplified, Portuguese is Brazil's.
LANGUAGES = ["de", "es", "fr", "it", "pt-BR", "ru", "zh-Hans"]

if __name__ == "__main__":
    if "--xcodebuild" in sys.argv:
        print(" ".join(f"-exportLanguage {code}" for code in ["en", *LANGUAGES]))
    else:
        print("\n".join(LANGUAGES))
