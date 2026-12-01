import Foundation

// The English of every parameterised string, written as a template. It is
// the reference a translator works from and the oracle the tests check the
// functions in L10n.swift against. English itself is not read from here at
// run time: the functions keep writing it out, beside the Turkish.
//
// How a template is read:
//
//   {0}, {1}, …   the function's arguments, in the order it receives them.
//                 A number arrives already formatted for the language on
//                 screen ("1,234", "1.234", "1 234"), so a template never
//                 formats one. A translation may move a placeholder anywhere
//                 in the sentence, but must use exactly the ones the English
//                 does, in every form.
//   one | other   a phrase that varies with a count: the singular, then the
//                 plural, split by " | " with a space on each side. Which form
//                 is shown depends on the language: English, Spanish and
//                 German take the first form for 1 only, French for 0 and 1.
//                 Japanese and Chinese write a single form with no " | ". A
//                 translation may split a phrase only where the English does,
//                 because only those receive the count.

extension L10n {
    /// One case per sentence: a function that chooses between two sentences
    /// by a side or a flag has a case for each, so a translator never has to
    /// build either sentence from parts.
    enum P: String, CaseIterable {
        case usedOfTotal, freeOfTotal, finderClaim
        case itemCount, sharedItems, readsBytes, readSoFar
        case verifyDiffer, verifyPartial, legendHighlight, levelsShown
        case noTrashOnVolume, macOSDependsOn, wouldRemoveEveryCopy
        case someCouldNotBeTrashed, restoredCount, restoredSome, largestOfTotal
        case sinceWhen, grewBy, shrankBy, passProgress, couldFreeAbout
        case selectedForRemoval, keepingOf, moveCountToTrash, confirmBulkTitle
        case coveredBy, alsoCovered, alreadyGone, onNeverTouchList, syncedItemCount
        case copyCount, folderCount, scannedIn
        case unreadableWarning, unreadableProtected
        case unreadableExplanationWithAccess, unreadableExplanationWithoutAccess
        case snapshotsHold, partialBanner
        case rescanAddingFolder, rescanStartsOver, rescanLastTook
        case minutesSeconds, seconds
        case freedBytes, restored, couldNotRestore, confirmTrashTitle, confirmTrashBody
        case madeOn, confirmTrashFileBody, datalessNote, hardlinkNote, cloneNote
        case systemVolume, impossibleSum
        case differencesFound, stepCount, syncFinished, syncWillWrite, syncWrote, syncFailedSteps
        case compareVerifyRead, compareContentDiffers, compareUnresolvedCount
        case compareRightHoldsNothingExtra, compareLeftHoldsNothingExtra
        case compareTrashRightCopy, compareTrashLeftCopy
        case rowsShown, compareIgnoredCount, compareKeptDiffering, compareKeptUnreadable
        case compareNotSettled, compareLeftInCloud, compareRemovesIgnored
        case compareIncluded, compareSkipped, compareSideSummary
        case matchCount, showingOfMatches, exportedTo
        case locationCount, scanLocations
        case rejectedNote, rejectedMissing, rejectedNotAFolder, rejectedDuplicate, rejectedInside
        case moreItems, filesShownAll, filesShownSome, showMoreRows, kindsChosen, moreRows
        case compareRowsShown, compareIgnoreResetBody, exclusionsClearBody
    }

    static let phrasesEN: [P: String] = [
        // Sizes such as "120 GB".
        .usedOfTotal: "{0} of {1} used",
        .freeOfTotal: "{0} free · {1} total",
        .finderClaim: "Finder says {0} free. Only {1} really is.",

        .itemCount: "{0} item | {0} items",
        .sharedItems: "{0} of {1} items shared",
        // {0} is a size; a duplicate's Verify button.
        .readsBytes: "reads {0}",
        // Sizes: bytes read so far, of the total.
        .readSoFar: "{0} of {1}",
        // {0} is how many distinct versions the copies turned out to be.
        .verifyDiffer: "contents differ ({0} different)",
        .verifyPartial: "matched, but {0} file was not read | matched, but {0} files were not read",
        // {0} is a kind of file from the legend, such as "Video".
        .legendHighlight: "Grey out everything but {0}; no size changes",
        .levelsShown: "Levels shown: {0}",
        // {0} is a disk's name.
        .noTrashOnVolume: "{0} has no Trash. Disk Map only ever moves things to the Trash, so nothing there can be removed.",
        .macOSDependsOn: "macOS depends on the {0} folder, so it stays. What is inside it can go to the Trash.",
        .wouldRemoveEveryCopy: "That would leave no copy of {0}. Untick at least one.",
        // {0} could not be moved, {1} were.
        .someCouldNotBeTrashed: "Moved {1}, could not move {0}",
        .restoredCount: "Restored {0} item | Restored {0} items",
        .restoredSome: "Restored {0} of {1}",
        // {2} is a size.
        .largestOfTotal: "the largest {0} of {1} · {2} more not shown",
        // {0} is a date.
        .sinceWhen: "since {0}",
        .grewBy: "Grew by {0}",
        .shrankBy: "Shrank by {0}",
        // Items done so far, of the total.
        .passProgress: "{0} of {1}",
        .couldFreeAbout: "About {0} could be freed",
        // {1} is a size.
        .selectedForRemoval: "{0} ticked · {1}",
        // Copies of one file: how many stay, of how many there are.
        .keepingOf: "keeping {0} of {1}",
        .moveCountToTrash: "Move {0} item to the Trash · {1} | Move {0} items to the Trash · {1}",
        .confirmBulkTitle: "Move {0} items to the Trash? ({1})",
        // {0} is a folder already in the list.
        .coveredBy: "Already measured as part of {0}",
        .alsoCovered: "{0} more is inside a folder already listed, so not shown separately | {0} more are inside a folder already listed, so not shown separately",
        .alreadyGone: "{0} item is no longer there, so not listed | {0} items are no longer there, so not listed",
        .onNeverTouchList: "{0} item is on the never-touch list, so not listed | {0} items are on the never-touch list, so not listed",
        // {1} names sync services, such as "iCloud Drive, Dropbox".
        .syncedItemCount: "{0} item is in {1} | {0} items are in {1}",
        .copyCount: "{0} copy | {0} copies",
        .folderCount: "{0} folder | {0} folders",
        // {0} is seconds with one decimal, such as "4.2".
        .scannedIn: "scanned in {0}s",
        .unreadableWarning: "{0} folder unreadable — grant Full Disk Access | {0} folders unreadable — grant Full Disk Access",
        .unreadableProtected: "{0} protected folder not counted | {0} protected folders not counted",
        .unreadableExplanationWithAccess: "{0} folder is open only to the system or to another user, so what is inside was not counted. | {0} folders are open only to the system or to another user, so what is inside was not counted.",
        .unreadableExplanationWithoutAccess: "{0} folder could not be read. Grant Full Disk Access to see them. | {0} folders could not be read. Grant Full Disk Access to see them.",
        .snapshotsHold: "{0} APFS local snapshot holds blocks from deleted files. | {0} APFS local snapshots hold blocks from deleted files.",
        .partialBanner: "The scan was stopped early: {0} folder was not scanned. The sizes here cover only what was scanned; nothing is known about the rest. | The scan was stopped early: {0} folders were not scanned. The sizes here cover only what was scanned; nothing is known about the rest.",
        // The three sentences of the "scan again?" question, joined with a
        // space. The first is said only when a folder is being added.
        .rescanAddingFolder: "Adding a folder means measuring everything again.",
        .rescanStartsOver: "The results on screen are thrown away and the scan starts from the beginning. No tool has anything to show until it finishes.",
        // {0} is a duration written by .minutesSeconds or .seconds.
        .rescanLastTook: "The last scan took {0}.",
        .minutesSeconds: "{0} min {1} s",
        .seconds: "{0} s",
        .freedBytes: "Moved to Trash · freed {0}",
        // {0} is a file or folder name.
        .restored: "Restored {0}",
        // {0} is the system's own error text.
        .couldNotRestore: "Could not restore: {0}",
        .confirmTrashTitle: "Move {0} to Trash?",
        .confirmTrashBody: "This folder holds {0} item totalling {1}. You can put it back from the Trash or with Undo. | This folder holds {0} items totalling {1}. You can put it back from the Trash or with Undo.",
        // {0} is a date and time: when a photo was taken or a recording made.
        .madeOn: "made {0}",
        // {0} is a size; the sentence follows it.
        .confirmTrashFileBody: "{0}. You can put it back from the Trash or with Undo.",
        .datalessNote: "{0} files are iCloud placeholders: {1} of apparent size, 0 bytes on this disk. Deleting them frees nothing.",
        .hardlinkNote: "{0} hard links point at files already counted: {1} that exists only once.",
        .cloneNote: "{0} file shares blocks with another (APFS clone): {1} that only exists once is not counted again. | {0} files share blocks with others (APFS clones): {1} that only exists once is not counted again.",
        // {0} is a disk's name.
        .systemVolume: "{0} (System)",
        // Sizes: Finder's free space, used space, their sum, the disk's size.
        .impossibleSum: "{0} free + {1} used = {2}, on a {3} disk.",
        .differencesFound: "{0} difference | {0} differences",
        .stepCount: "{0} step | {0} steps",
        .syncFinished: "{0} of {1} done",
        // Sizes. A plan, before anything has happened.
        .syncWillWrite: "Writes {0}, moves {1} to the Trash",
        // Sizes. What happened, afterwards.
        .syncWrote: "Wrote {0}, moved {1} to the Trash",
        .syncFailedSteps: "{0} step failed | {0} steps failed",
        // {1} is a size.
        .compareVerifyRead: "Read {0} items ({1})",
        .compareContentDiffers: "{0} item matches by name and size but not by content | {0} items match by name and size but not by content",
        .compareUnresolvedCount: "{0} conflict left alone | {0} conflicts left alone",
        .compareRightHoldsNothingExtra: "The right folder holds nothing the left one does not",
        .compareLeftHoldsNothingExtra: "The left folder holds nothing the right one does not",
        .compareTrashRightCopy: "Move the right copy to the Trash",
        .compareTrashLeftCopy: "Move the left copy to the Trash",
        .rowsShown: "showing {0} row | showing {0} rows",
        .compareIgnoredCount: "{0} item ignored | {0} items ignored",
        .compareKeptDiffering: "{0} item turned out to differ and was left alone | {0} items turned out to differ and were left alone",
        .compareKeptUnreadable: "{0} item was not settled by the check and was left alone | {0} items were not settled by the check and were left alone",
        .compareNotSettled: "Not settled: {0} item was not read | Not settled: {0} items were not read",
        .compareLeftInCloud: "{0} item is still in iCloud — reading it would download it | {0} items are still in iCloud — reading them would download them",
        .compareRemovesIgnored: "{0} item goes to the Trash with ignored names still inside it | {0} items go to the Trash with ignored names still inside them",
        .compareIncluded: "{0} of {1} decisions included",
        .compareSkipped: "{0} decision left out | {0} decisions left out",
        // {0} is a size.
        .compareSideSummary: "{0} · {1} items",
        .matchCount: "{0} match | {0} matches",
        .showingOfMatches: "Largest {0} of {1} matches",
        // {0} is a file name, {1} its size.
        .exportedTo: "Wrote {0} ({1})",
        .locationCount: "{0} location | {0} locations",
        // A button.
        .scanLocations: "Scan {0} Location | Scan {0} Locations",
        // {0} is a folder's name and {1} is one of the four reasons below,
        // which finish this sentence rather than standing alone.
        .rejectedNote: "Skipped {0}: {1}",
        .rejectedMissing: "does not exist",
        .rejectedNotAFolder: "is not a folder",
        // {0} is a path.
        .rejectedDuplicate: "is the same folder as {0}",
        // {0} is a path.
        .rejectedInside: "is already inside {0}",
        .moreItems: "{0} smaller items",
        // {1} is a size.
        .filesShownAll: "{0} rows · {1}",
        // {2} is a size.
        .filesShownSome: "{0} of {1} rows · {2} in all",
        .showMoreRows: "{0} more",
        .kindsChosen: "{0} kind | {0} kinds",
        .moreRows: "{0} more items, not listed",
        // Rows listed, of all the rows the comparison has to show.
        .compareRowsShown: "{0} of {1} rows shown",
        // {0} is how many ignore patterns are not among the defaults.
        .compareIgnoreResetBody: "{0} pattern you added is dropped and the default list comes back. | {0} patterns you added are dropped and the default list comes back.",
        .exclusionsClearBody: "{0} folder leaves the list and can be proposed for the Trash again. | {0} folders leave the list and can be proposed for the Trash again.",
    ]
}
