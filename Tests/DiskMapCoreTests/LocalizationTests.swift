import XCTest
import DiskMapCore
@testable import DiskMapApp

@MainActor
final class LocalizationTests: XCTestCase {
    /// A missing entry falls back to the raw key, which ships as visible
    /// gibberish. Assert every key is translated in both languages.
    func testEveryKeyHasBothLanguages() {
        let loc = L10n.shared
        let original = loc.preference
        defer { loc.preference = original }

        let missing = L10n.K.allCases.filter { L10n.table[$0] == nil }
        XCTAssertEqual(missing, [], "keys with no table entry")

        for key in L10n.K.allCases {
            loc.preference = .en
            XCTAssertFalse(loc[key].isEmpty, "empty English for \(key)")
            loc.preference = .tr
            XCTAssertFalse(loc[key].isEmpty, "empty Turkish for \(key)")
        }
    }

    /// Byte sizes must follow the chosen language, not the system one.
    func testByteFormattingFollowsSelectedLanguage() {
        let loc = L10n.shared
        let original = loc.preference
        defer { loc.preference = original }

        loc.preference = .en
        let en = shortBytes(1_500_000_000)
        loc.preference = .tr
        let tr = shortBytes(1_500_000_000)

        XCTAssertTrue(en.contains("."), "English should use a decimal point: \(en)")
        XCTAssertTrue(tr.contains(","), "Turkish should use a decimal comma: \(tr)")
        XCTAssertTrue(en.hasSuffix("GB") && tr.hasSuffix("GB"))
    }

    /// The unit is chosen before rounding, so 999,600 bytes was 999.6 KB,
    /// shown with no decimals as "1,000 KB" — a figure that is never written
    /// that way anywhere else, beside a "1 MB" for 1,000,000 bytes.
    func testASizeThatRoundsUpToTheNextUnitIsShownInThatUnit() {
        let loc = L10n.shared
        let original = loc.preference
        defer { loc.preference = original }
        loc.preference = .en

        XCTAssertEqual(shortBytes(999_600), "1 MB")
        XCTAssertEqual(shortBytes(999_999_999), "1 GB")
        XCTAssertEqual(shortBytes(999), "999 B")
        XCTAssertEqual(shortBytes(999_400), "999 KB")
        XCTAssertEqual(shortBytes(9_996), "10 KB")
    }

    func testTurkishDiffersFromEnglishForTranslatedTerms() {
        let loc = L10n.shared
        let original = loc.preference
        defer { loc.preference = original }
        for key in [L10n.K.free, .purgeable, .inUse, .moveToTrash, .rescan, .emptyFolder] {
            loc.preference = .en
            let en = loc[key]
            loc.preference = .tr
            XCTAssertNotEqual(loc[key], en, "\(key) is not translated")
        }
    }

    // MARK: Languages after English and Turkish

    private let added = L10n.Language.allCases.filter { ![.system, .en, .tr].contains($0) }

    /// `{0}`, `{1}`… in a template, as numbers.
    private func placeholders(_ s: String) -> Set<Int> {
        Set(s.matches(of: try! Regex(#"\{(\d+)\}"#))
            .compactMap { $0.output[1].substring.flatMap { Int($0) } })
    }

    /// The English template rendered here rather than by `L10n.render`, so a
    /// mistake in one is not repeated by the other: the first form for a
    /// count of 1, the last form otherwise.
    private func en(_ p: L10n.P, count: Int? = nil, _ args: String...) -> String {
        guard let template = L10n.phrasesEN[p] else { return "<no English template for \(p)>" }
        let forms = template.components(separatedBy: " | ")
        var s = count == 1 ? forms[0] : forms[forms.count - 1]
        for (i, a) in args.enumerated() { s = s.replacingOccurrences(of: "{\(i)}", with: a) }
        return s
    }

    /// The order is the order of the language picker, and the raw value is
    /// what `@AppStorage` has already saved on someone's Mac.
    func testLanguageOrderAndStoredValues() {
        XCTAssertEqual(L10n.Language.allCases, [.system, .en, .tr, .es, .de, .fr, .ja, .zhHans])
        XCTAssertEqual(L10n.Language.allCases.map(\.rawValue),
                       ["system", "en", "tr", "es", "de", "fr", "ja", "zh-Hans"])
    }

    func testSystemLanguageMapsToAShippedOne() {
        let cases: [(String?, L10n.Language)] = [
            ("tr-TR", .tr), ("es-419", .es), ("de-AT", .de), ("fr-CA", .fr), ("ja-JP", .ja),
            ("zh-Hans-CN", .zhHans), ("zh-CN", .zhHans), ("zh-SG", .zhHans), ("zh", .zhHans),
            ("zh-Hans-HK", .zhHans),
            // Traditional Chinese is not shipped, whether said by script or by region.
            ("zh-Hant-TW", .en), ("zh-Hant", .en), ("zh-TW", .en), ("zh-HK", .en), ("zh-MO", .en),
            ("en-GB", .en), ("pt-BR", .en), (nil, .en), ("", .en),
            // Matched by the language part, not by its first letters.
            ("trv", .en), ("dev", .en),
        ]
        for (tag, expected) in cases {
            XCTAssertEqual(L10n.Language.matching(systemTag: tag), expected, "\(tag ?? "nil")")
        }
    }

    /// The reference a translator works from: complete, and shaped so that
    /// every form of a phrase takes the same arguments and none is skipped.
    func testEnglishTemplatesCoverEveryPhrase() {
        let missing = L10n.P.allCases.filter { L10n.phrasesEN[$0]?.isEmpty ?? true }
        XCTAssertEqual(missing, [], "phrases with no English template")
        for (key, template) in L10n.phrasesEN {
            let forms = template.components(separatedBy: " | ")
            XCTAssertLessThanOrEqual(forms.count, 2, "\(key)")
            let all = placeholders(template)
            XCTAssertEqual(all, Set(0..<all.count), "\(key) skips an argument")
            for form in forms {
                XCTAssertEqual(placeholders(form), all, "\(key): \"\(form)\"")
            }
        }
    }

    func testAddedLanguagesAreCompleteOnceStarted() {
        XCTAssertEqual(Set(L10n.translations.keys), Set(added), "a language with no strings dictionary")
        XCTAssertEqual(Set(L10n.phraseTranslations.keys), Set(added), "a language with no phrases dictionary")
        for lang in added {
            let strings = L10n.translations[lang] ?? [:]
            let phrases = L10n.phraseTranslations[lang] ?? [:]
            // A language whose file is still empty shows English throughout,
            // and is skipped here. The skip stops applying the moment either
            // dictionary has an entry; from then on everything must be there.
            if strings.isEmpty && phrases.isEmpty { continue }

            let missingStrings = L10n.K.allCases.filter { strings[$0]?.isEmpty ?? true }
            XCTAssertEqual(missingStrings, [], "\(lang): keys missing or empty")
            let missingPhrases = L10n.P.allCases.filter { phrases[$0]?.isEmpty ?? true }
            XCTAssertEqual(missingPhrases, [], "\(lang): phrases missing or empty")

            for (key, template) in phrases {
                guard let english = L10n.phrasesEN[key] else { continue }
                let englishForms = english.components(separatedBy: " | ").count
                let forms = template.components(separatedBy: " | ")
                // One form is always allowed (Japanese, Chinese); two only
                // where the English has two, because only those get a count.
                XCTAssertTrue(forms.count == 1 || forms.count == englishForms,
                              "\(lang).\(key): \(forms.count) forms where English has \(englishForms)")
                let expected = placeholders(english)
                for form in forms {
                    XCTAssertEqual(placeholders(form), expected, "\(lang).\(key): \"\(form)\"")
                }
            }
        }
    }

    /// The templates are copies of what the functions write out, and nothing
    /// else keeps them honest. Every phrase is rendered here from its English
    /// template and compared with what the function returns in English, for a
    /// count of 1 and of 3.
    func testEnglishTemplatesSayWhatTheAppSays() {
        let loc = L10n.shared
        let original = loc.preference
        defer { loc.preference = original }
        loc.preference = .en

        var covered: [L10n.P] = []
        func check(_ p: L10n.P, line: UInt = #line, _ pair: (Int) -> (String, String)) {
            covered.append(p)
            for n in [1, 3] {
                let (actual, expected) = pair(n)
                XCTAssertEqual(actual, expected, "\(p) at \(n)", line: line)
            }
        }
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        check(.usedOfTotal) { n in (loc.usedOfTotal("\(n) GB", "8 GB"), self.en(.usedOfTotal, "\(n) GB", "8 GB")) }
        check(.freeOfTotal) { n in (loc.freeOfTotal("\(n) GB", "8 GB"), self.en(.freeOfTotal, "\(n) GB", "8 GB")) }
        check(.finderClaim) { n in (loc.finderClaim("\(n) GB", "2 GB"), self.en(.finderClaim, "\(n) GB", "2 GB")) }
        check(.itemCount) { n in (loc.itemCount(n), self.en(.itemCount, count: n, "\(n)")) }
        check(.sharedItems) { n in (loc.sharedItems(n, 7), self.en(.sharedItems, "\(n)", "7")) }
        check(.readsBytes) { n in (loc.readsBytes("\(n) MB"), self.en(.readsBytes, "\(n) MB")) }
        check(.readSoFar) { n in (loc.readSoFar("\(n) MB", "9 MB"), self.en(.readSoFar, "\(n) MB", "9 MB")) }
        check(.verifyDiffer) { n in (loc.verifyDiffer(n), self.en(.verifyDiffer, "\(n)")) }
        check(.verifyPartial) { n in (loc.verifyPartial(n), self.en(.verifyPartial, count: n, "\(n)")) }
        check(.legendHighlight) { n in (loc.legendHighlight("Video\(n)"), self.en(.legendHighlight, "Video\(n)")) }
        check(.levelsShown) { n in (loc.levelsShown(n), self.en(.levelsShown, "\(n)")) }
        check(.noTrashOnVolume) { n in (loc.noTrashOnVolume("Disk\(n)"), self.en(.noTrashOnVolume, "Disk\(n)")) }
        check(.macOSDependsOn) { n in (loc.macOSDependsOn("Library\(n)"), self.en(.macOSDependsOn, "Library\(n)")) }
        check(.wouldRemoveEveryCopy) { n in (loc.wouldRemoveEveryCopy("a\(n).txt"), self.en(.wouldRemoveEveryCopy, "a\(n).txt")) }
        check(.someCouldNotBeTrashed) { n in (loc.someCouldNotBeTrashed(n, 8), self.en(.someCouldNotBeTrashed, "\(n)", "8")) }
        check(.restoredCount) { n in (loc.restoredCount(n), self.en(.restoredCount, count: n, "\(n)")) }
        check(.restoredSome) { n in (loc.restoredSome(n, 8), self.en(.restoredSome, "\(n)", "8")) }
        check(.largestOfTotal) { n in (loc.largestOfTotal(n, 9, "4 GB"), self.en(.largestOfTotal, "\(n)", "9", "4 GB")) }
        check(.sinceWhen) { n in (loc.sinceWhen("day \(n)"), self.en(.sinceWhen, "day \(n)")) }
        check(.grewBy) { n in (loc.grewBy("\(n) GB"), self.en(.grewBy, "\(n) GB")) }
        check(.shrankBy) { n in (loc.shrankBy("\(n) GB"), self.en(.shrankBy, "\(n) GB")) }
        check(.passProgress) { n in (loc.passProgress(n, 9), self.en(.passProgress, "\(n)", "9")) }
        check(.couldFreeAbout) { n in (loc.couldFreeAbout("\(n) GB"), self.en(.couldFreeAbout, "\(n) GB")) }
        check(.selectedForRemoval) { n in (loc.selectedForRemoval(n, "2 GB"), self.en(.selectedForRemoval, "\(n)", "2 GB")) }
        check(.keepingOf) { n in (loc.keepingOf(n, 4), self.en(.keepingOf, "\(n)", "4")) }
        check(.moveCountToTrash) { n in (loc.moveCountToTrash(n, "2 GB"), self.en(.moveCountToTrash, count: n, "\(n)", "2 GB")) }
        check(.confirmBulkTitle) { n in (loc.confirmBulkTitle(n, "2 GB"), self.en(.confirmBulkTitle, "\(n)", "2 GB")) }
        check(.coveredBy) { n in (loc.coveredBy("/Users/\(n)"), self.en(.coveredBy, "/Users/\(n)")) }
        check(.alsoCovered) { n in (loc.alsoCovered(n), self.en(.alsoCovered, count: n, "\(n)")) }
        check(.alreadyGone) { n in (loc.alreadyGone(n), self.en(.alreadyGone, count: n, "\(n)")) }
        check(.onNeverTouchList) { n in (loc.onNeverTouchList(n), self.en(.onNeverTouchList, count: n, "\(n)")) }
        check(.syncedItemCount) { n in (loc.syncedItemCount(n, "iCloud Drive"), self.en(.syncedItemCount, count: n, "\(n)", "iCloud Drive")) }
        check(.copyCount) { n in (loc.copyCount(n), self.en(.copyCount, count: n, "\(n)")) }
        check(.folderCount) { n in (loc.folderCount(n), self.en(.folderCount, count: n, "\(n)")) }
        check(.scannedIn) { n in (loc.scannedIn(Double(n) + 0.5), self.en(.scannedIn, "\(n).5")) }
        check(.unreadableWarning) { n in (loc.unreadableWarning(n), self.en(.unreadableWarning, count: n, "\(n)")) }
        check(.unreadableProtected) { n in (loc.unreadableProtected(n), self.en(.unreadableProtected, count: n, "\(n)")) }
        check(.unreadableExplanationWithAccess) { n in
            (loc.unreadableExplanation(n, hasAccess: true), self.en(.unreadableExplanationWithAccess, count: n, "\(n)"))
        }
        check(.unreadableExplanationWithoutAccess) { n in
            (loc.unreadableExplanation(n, hasAccess: false), self.en(.unreadableExplanationWithoutAccess, count: n, "\(n)"))
        }
        check(.snapshotsHold) { n in (loc.snapshotsHold(n), self.en(.snapshotsHold, count: n, "\(n)")) }
        check(.partialBanner) { n in (loc.partialBanner(n), self.en(.partialBanner, count: n, "\(n)")) }
        check(.rescanAddingFolder) { n in
            (loc.rescanBody(lastScanSeconds: nil, adding: n),
             self.en(.rescanAddingFolder) + " " + self.en(.rescanStartsOver))
        }
        check(.rescanStartsOver) { _ in (loc.rescanBody(lastScanSeconds: nil, adding: 0), self.en(.rescanStartsOver)) }
        check(.rescanLastTook) { n in
            (loc.rescanBody(lastScanSeconds: Double(n * 60 + 10), adding: 0),
             self.en(.rescanStartsOver) + " " + self.en(.rescanLastTook, self.en(.minutesSeconds, "\(n)", "10")))
        }
        check(.minutesSeconds) { n in (loc.spokenDuration(Double(n * 60 + 7)), self.en(.minutesSeconds, "\(n)", "7")) }
        check(.seconds) { n in (loc.spokenDuration(Double(n)), self.en(.seconds, "\(n)")) }
        check(.freedBytes) { n in (loc.freedBytes("\(n) GB"), self.en(.freedBytes, "\(n) GB")) }
        check(.restored) { n in (loc.restored("a\(n).mov"), self.en(.restored, "a\(n).mov")) }
        check(.couldNotRestore) { n in (loc.couldNotRestore("error \(n)"), self.en(.couldNotRestore, "error \(n)")) }
        check(.confirmTrashTitle) { n in (loc.confirmTrashTitle("a\(n)"), self.en(.confirmTrashTitle, "a\(n)")) }
        check(.confirmTrashBody) { n in (loc.confirmTrashBody(n, "2 GB"), self.en(.confirmTrashBody, count: n, "\(n)", "2 GB")) }
        check(.madeOn) { _ in
            var p = ContentProperties()
            p.created = date
            return (loc.contentSummary(p), self.en(.madeOn, loc.dateTime(date)))
        }
        check(.confirmTrashFileBody) { n in (loc.confirmTrashFileBody("\(n) GB"), self.en(.confirmTrashFileBody, "\(n) GB")) }
        check(.datalessNote) { n in (loc.datalessNote(n, "2 GB"), self.en(.datalessNote, "\(n)", "2 GB")) }
        check(.hardlinkNote) { n in (loc.hardlinkNote(n, "2 GB"), self.en(.hardlinkNote, "\(n)", "2 GB")) }
        check(.cloneNote) { n in (loc.cloneNote(n, "2 GB"), self.en(.cloneNote, count: n, "\(n)", "2 GB")) }
        check(.systemVolume) { n in (loc.systemVolume("Disk\(n)"), self.en(.systemVolume, "Disk\(n)")) }
        check(.impossibleSum) { n in
            (loc.impossibleSum("\(n) GB", "2 GB", "3 GB", "4 GB"), self.en(.impossibleSum, "\(n) GB", "2 GB", "3 GB", "4 GB"))
        }
        check(.differencesFound) { n in (loc.differencesFound(n), self.en(.differencesFound, count: n, "\(n)")) }
        check(.stepCount) { n in (loc.stepCount(n), self.en(.stepCount, count: n, "\(n)")) }
        check(.syncFinished) { n in (loc.syncFinished(n, 9), self.en(.syncFinished, "\(n)", "9")) }
        check(.syncWillWrite) { n in (loc.syncWillWrite("\(n) GB", "2 GB"), self.en(.syncWillWrite, "\(n) GB", "2 GB")) }
        check(.syncWrote) { n in (loc.syncWrote("\(n) GB", "2 GB"), self.en(.syncWrote, "\(n) GB", "2 GB")) }
        check(.syncFailedSteps) { n in (loc.syncFailedSteps(n), self.en(.syncFailedSteps, count: n, "\(n)")) }
        check(.compareVerifyRead) { n in (loc.compareVerifyRead(n, "2 GB"), self.en(.compareVerifyRead, "\(n)", "2 GB")) }
        check(.compareContentDiffers) { n in (loc.compareContentDiffers(n), self.en(.compareContentDiffers, count: n, "\(n)")) }
        check(.compareUnresolvedCount) { n in (loc.compareUnresolvedCount(n), self.en(.compareUnresolvedCount, count: n, "\(n)")) }
        check(.compareRightHoldsNothingExtra) { _ in (loc.compareHoldsNothingExtra(.right), self.en(.compareRightHoldsNothingExtra)) }
        check(.compareLeftHoldsNothingExtra) { _ in (loc.compareHoldsNothingExtra(.left), self.en(.compareLeftHoldsNothingExtra)) }
        check(.compareTrashRightCopy) { _ in (loc.compareTrashThisCopy(.right), self.en(.compareTrashRightCopy)) }
        check(.compareTrashLeftCopy) { _ in (loc.compareTrashThisCopy(.left), self.en(.compareTrashLeftCopy)) }
        check(.rowsShown) { n in (loc.rowsShown(n), self.en(.rowsShown, count: n, "\(n)")) }
        check(.compareIgnoredCount) { n in (loc.compareIgnoredCount(n), self.en(.compareIgnoredCount, count: n, "\(n)")) }
        check(.compareKeptDiffering) { n in (loc.compareKeptDiffering(n), self.en(.compareKeptDiffering, count: n, "\(n)")) }
        check(.compareKeptUnreadable) { n in (loc.compareKeptUnreadable(n), self.en(.compareKeptUnreadable, count: n, "\(n)")) }
        check(.compareNotSettled) { n in (loc.compareNotSettled(n), self.en(.compareNotSettled, count: n, "\(n)")) }
        check(.compareLeftInCloud) { n in (loc.compareLeftInCloud(n), self.en(.compareLeftInCloud, count: n, "\(n)")) }
        check(.compareRemovesIgnored) { n in (loc.compareRemovesIgnored(n), self.en(.compareRemovesIgnored, count: n, "\(n)")) }
        check(.compareIncluded) { n in (loc.compareIncluded(n, 9), self.en(.compareIncluded, "\(n)", "9")) }
        check(.compareSkipped) { n in (loc.compareSkipped(n), self.en(.compareSkipped, count: n, "\(n)")) }
        check(.compareSideSummary) { n in (loc.compareSideSummary("2 GB", n), self.en(.compareSideSummary, "2 GB", "\(n)")) }
        check(.matchCount) { n in (loc.matchCount(n), self.en(.matchCount, count: n, "\(n)")) }
        check(.showingOfMatches) { n in (loc.showingOfMatches(n, 9), self.en(.showingOfMatches, "\(n)", "9")) }
        check(.exportedTo) { n in (loc.exportedTo("scan\(n).json", "2 MB"), self.en(.exportedTo, "scan\(n).json", "2 MB")) }
        check(.locationCount) { n in (loc.locationCount(n), self.en(.locationCount, count: n, "\(n)")) }
        check(.scanLocations) { n in (loc.scanLocations(n), self.en(.scanLocations, count: n, "\(n)")) }
        check(.rejectedNote) { n in
            (loc.rejectedNote("/Users/me/Folder\(n)", "is not a folder"), self.en(.rejectedNote, "Folder\(n)", "is not a folder"))
        }
        // The English of a rejection is the scan's own `explanation`, so
        // these also hold the template to what the command line prints.
        check(.rejectedMissing) { _ in (loc.rejectionReason(.missing), self.en(.rejectedMissing)) }
        check(.rejectedNotAFolder) { _ in (loc.rejectionReason(.notADirectory), self.en(.rejectedNotAFolder)) }
        check(.rejectedDuplicate) { n in (loc.rejectionReason(.duplicate(of: "/a/\(n)")), self.en(.rejectedDuplicate, "/a/\(n)")) }
        check(.rejectedInside) { n in (loc.rejectionReason(.containedIn("/b/\(n)")), self.en(.rejectedInside, "/b/\(n)")) }
        check(.moreItems) { n in (loc.moreItems(n), self.en(.moreItems, "\(n)")) }
        check(.filesShownAll) { n in (loc.filesShown(n, n, "2 GB"), self.en(.filesShownAll, "\(n)", "2 GB")) }
        check(.filesShownSome) { n in (loc.filesShown(n, n + 5, "2 GB"), self.en(.filesShownSome, "\(n)", "\(n + 5)", "2 GB")) }
        check(.showMoreRows) { n in (loc.showMoreRows(n), self.en(.showMoreRows, "\(n)")) }
        check(.kindsChosen) { n in (loc.kindsChosen(n), self.en(.kindsChosen, count: n, "\(n)")) }
        check(.moreRows) { n in (loc.moreRows(n), self.en(.moreRows, "\(n)")) }
        check(.compareRowsShown) { n in (loc.compareRowsShown(n, 9), self.en(.compareRowsShown, "\(n)", "9")) }
        check(.compareIgnoreResetBody) { n in (loc.compareIgnoreResetBody(n), self.en(.compareIgnoreResetBody, count: n, "\(n)")) }
        check(.exclusionsClearBody) { n in (loc.exclusionsClearBody(n), self.en(.exclusionsClearBody, count: n, "\(n)")) }

        XCTAssertEqual(covered.count, Set(covered).count, "a phrase checked twice")
        XCTAssertEqual(Set(L10n.P.allCases).subtracting(covered), [], "phrases with no check here")
    }

    /// `phrase` hands its template to `render`, which is where the plural is
    /// picked; a made-up template stands in for a translator's.
    func testPluralFormFollowsTheLanguage() {
        let template = "{0} fichier | {0} fichiers"
        func form(_ n: Int, _ lang: L10n.Language) -> String {
            L10n.render(template, count: n, args: ["\(n)"], in: lang)
        }
        XCTAssertEqual(form(0, .fr), "0 fichier")
        XCTAssertEqual(form(1, .fr), "1 fichier")
        XCTAssertEqual(form(2, .fr), "2 fichiers")
        for lang in [L10n.Language.es, .de] {
            XCTAssertEqual(form(0, lang), "0 fichiers", "\(lang)")
            XCTAssertEqual(form(1, lang), "1 fichier", "\(lang)")
            XCTAssertEqual(form(2, lang), "2 fichiers", "\(lang)")
        }
        // One form, as Japanese and Chinese write it, is used whatever the count.
        for n in [0, 1, 2] {
            XCTAssertEqual(L10n.render("{0} 個のファイル", count: n, args: ["\(n)"], in: .ja), "\(n) 個のファイル")
        }
        // A phrase the code passes no count to gets its last form.
        XCTAssertEqual(L10n.render(template, count: nil, args: ["1"], in: .fr), "1 fichiers")
    }

    /// A file name is printed as it is, even when it looks like a template.
    func testArgumentsAreNotReadAsTemplate() {
        XCTAssertEqual(L10n.render("{1} ← {0}", count: nil, args: ["a {1} | b", "c"], in: .de), "c ← a {1} | b")
        XCTAssertEqual(L10n.render("{0} {2} {x} {", count: nil, args: ["a"], in: .de), "a {2} {x} {")
    }

    func testEnglishAndTurkishNeverUsePhrases() {
        let loc = L10n.shared
        let original = loc.preference
        defer { loc.preference = original }
        for lang in [L10n.Language.en, .tr] {
            loc.preference = lang
            XCTAssertNil(loc.phrase(.itemCount, count: 3, "3"), "\(lang) is written out in the functions")
        }
    }

    /// Until its file has a key, a language shows that key in English rather
    /// than the raw key name or nothing.
    func testUnfilledKeysFallBackToEnglish() {
        let loc = L10n.shared
        let original = loc.preference
        defer { loc.preference = original }
        loc.preference = .en
        let english = (loc[.free], loc.compareSkipped(3))
        for lang in added where L10n.translations[lang]?[.free] == nil
                             && L10n.phraseTranslations[lang]?[.compareSkipped] == nil {
            loc.preference = lang
            XCTAssertNil(loc.phrase(.compareSkipped, count: 3, "3"), "\(lang)")
            XCTAssertEqual(loc[.free], english.0, "\(lang)")
            XCTAssertEqual(loc.compareSkipped(3), english.1, "\(lang)")
        }
    }

    /// Numbers and dates come from the locale of the language on screen, for
    /// the added languages as much as for the first two.
    func testNumbersAndDatesFollowEveryLanguage() {
        let loc = L10n.shared
        let original = loc.preference
        defer { loc.preference = original }

        let floor: [L10n.Language: String] = [
            .en: "<0.1%", .tr: "<0,1%", .es: "<0,1%", .de: "<0,1%",
            .fr: "<0,1%", .ja: "<0.1%", .zhHans: "<0.1%",
        ]
        for (lang, expected) in floor {
            loc.preference = lang
            XCTAssertEqual(percentString(0.0005), expected, "\(lang)")
        }

        loc.preference = .en
        let englishDate = loc.shortDate(1_700_000_000)
        XCTAssertTrue(loc.folderCount(1234).hasPrefix("1,234"), loc.folderCount(1234))
        loc.preference = .de
        XCTAssertNotEqual(loc.shortDate(1_700_000_000), englishDate, "German reused the English date formatter")
        XCTAssertTrue(loc.folderCount(1234).hasPrefix("1.234"), loc.folderCount(1234))
        loc.preference = .en
        XCTAssertEqual(loc.shortDate(1_700_000_000), englishDate)
    }
}
