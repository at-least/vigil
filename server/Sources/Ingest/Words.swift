import Domain

// The words of the wire's closed sets as a batch brings them: each is read here, and compared by nothing else. Swift compares two
// texts by what Unicode calls the same, for which it sorts a run of combining marks, so one of 64 KiB takes a second, and a batch
// holds many. A text is held to its length first, and one longer than any word is none.

/// Whether the wire's `sent` is one of `words`.
func isOne(_ sent: String, of words: some Sequence<String>) -> Bool {
  let bytes = sent.utf8.count
  // the words of one length alone, so what is compared is no longer than a word of ours
  return words.contains { $0.utf8.count == bytes && $0 == sent }
}

/// The server's own value of the word `sent`, nil where the server does not know it.
func known<Word: RawRepresentable<String> & CaseIterable>(_ sent: String) -> Word? {
  isOne(sent, of: Word.allCases.lazy.map(\.rawValue)) ? Word(rawValue: sent) : nil
}

/// The same of a word that its batch or its record is refused without, and that is one of the `words` which its field may have:
/// vigil's own type may have more of them than the field.
func word<Known: RawRepresentable<String> & CaseIterable>(
  _ sent: String, of words: [String], parameter: String
) throws(IngestRefusal) -> Known {
  guard isOne(sent, of: words), let word: Known = known(sent) else {
    throw unknownWord(sent, of: words, parameter: parameter)
  }
  return word
}

/// The refusal of a word, which repeats of a long one its beginning.
func unknownWord(_ sent: String, of words: [String], parameter: String) -> IngestRefusal {
  .unknownWord(parameter: parameter, value: bounded(sent, to: maxNameBytes), known: words)
}

/// What a batch says of the build that sent it: a debug build's counts nothing, and neither does one of a word that is not known.
func isProduction(_ sent: String) -> Bool {
  isOne(sent, of: CollectionOfOne("production"))
}
