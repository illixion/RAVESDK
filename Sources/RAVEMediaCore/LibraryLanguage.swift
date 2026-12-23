/// Compares the language codes files, servers and settings use for one
/// language: ISO 639-2 has two codes for some ("ger" and "deu"), and a
/// preference may be the two-letter one ("de").
public enum LibraryLanguage {
    public static func matches(_ a: String, _ b: String) -> Bool {
        key(a) == key(b)
    }

    /// The terminology three-letter code where the language has two spellings
    /// or a common two-letter one; else the code itself, lowercased.
    public static func key(_ code: String) -> String {
        let code = code.lowercased()
        return aliases[code] ?? code
    }

    private static let aliases: [String: String] = [
        "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya", "chi": "zho", "cze": "ces", "dut": "nld",
        "fre": "fra", "geo": "kat", "ger": "deu", "gre": "ell", "ice": "isl", "mac": "mkd", "mao": "mri",
        "may": "msa", "per": "fas", "rum": "ron", "slo": "slk", "tib": "bod", "wel": "cym",
        "ar": "ara", "bg": "bul", "cs": "ces", "da": "dan", "de": "deu", "el": "ell", "en": "eng", "es": "spa",
        "et": "est", "fa": "fas", "fi": "fin", "fr": "fra", "he": "heb", "hi": "hin", "hr": "hrv", "hu": "hun",
        "id": "ind", "is": "isl", "it": "ita", "ja": "jpn", "ko": "kor", "lt": "lit", "lv": "lav", "ms": "msa",
        "nb": "nob", "nl": "nld", "no": "nor", "pl": "pol", "pt": "por", "ro": "ron", "ru": "rus", "sk": "slk",
        "sl": "slv", "sr": "srp", "sv": "swe", "th": "tha", "tr": "tur", "uk": "ukr", "vi": "vie", "zh": "zho",
    ]
}
