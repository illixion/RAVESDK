import RAVEMediaCore
import Testing

@Test func languageCodesMatchAcrossSpellings() {
    #expect(LibraryLanguage.matches("ger", "deu"))
    #expect(LibraryLanguage.matches("DE", "ger"))
    #expect(LibraryLanguage.matches("fre", "fra"))
    #expect(!LibraryLanguage.matches("eng", "deu"))
    #expect(!LibraryLanguage.matches("", "eng"))
}
