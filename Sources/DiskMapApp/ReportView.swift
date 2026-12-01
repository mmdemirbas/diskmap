import AppKit
import DiskMapCore
import SwiftUI
import UniformTypeIdentifiers

/// The app's side of feedback: the crash offered at launch, and the facts the
/// report window shows. One for the app, because a crash belongs to the app
/// rather than to a window, and the report window outlives the one it was
/// opened from.
@MainActor
final class FeedbackCenter: ObservableObject {
    static let shared = FeedbackCenter()

    /// A crash not yet offered. Every window shows the banner while it is set,
    /// and dismissing it in one dismisses it in all.
    @Published var pendingCrash: CrashWatch.Crash?
    /// What the user typed into the report window. Kept while the window is
    /// closed and opened again, so nothing typed is lost.
    @Published var description = ""
    @Published var crash: CrashWatch.Crash?
    @Published private(set) var scan: ProblemReport.Scan?
    @Published private(set) var history: [Telemetry.Record] = []
    @Published private(set) var system = ProblemReport.System.current(language: "", fullDiskAccess: false)
    /// One line under the report: what the last action did.
    @Published var notice: String?

    private var watch: CrashWatch?
    private var diagnostics: CrashDiagnostics?
    private var terminateObserver: NSObjectProtocol?

    /// Once per process, from the first window. Never from the offscreen
    /// renderer or from tests, which do not create a window.
    func startWatching(_ watch: CrashWatch = .live()) {
        guard self.watch == nil else { return }
        self.watch = watch
        pendingCrash = watch.launch()
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            watch.terminate()
        }
        let subscriber = CrashDiagnostics { found in
            Task { @MainActor in FeedbackCenter.shared.receive(found) }
        }
        subscriber.start()
        diagnostics = subscriber
    }

    private func receive(_ found: [CrashWatch.Diagnostic]) {
        guard let watch else { return }
        if let offered = watch.receive(found), pendingCrash == nil { pendingCrash = offered }
        crash = watch.lastCrash()
    }

    /// Fresh facts each time the window is opened. The scan is taken from the
    /// window in front when there is one; the report window itself has none,
    /// so opening it again from there keeps the scan it already had.
    func prepare(model: AppModel?, history: [Telemetry.Record]? = nil) {
        if let model, let stats = model.stats {
            scan = ProblemReport.Scan(roots: model.tree?.withStore { $0.roots.count } ?? 1, stats: stats)
        }
        let loc = L10n.shared
        system = .current(language: "\(loc.active.rawValue) (setting: \(loc.preference.rawValue))",
                          fullDiskAccess: model?.hasFullDiskAccess ?? FileActions.hasFullDiskAccess())
        crash = watch?.lastCrash() ?? crash
        notice = nil
        if let history {
            self.history = history
        } else {
            // Up to two 8 MB files: read off the main thread.
            Task.detached(priority: .userInitiated) {
                let records = Telemetry.history()
                await MainActor.run { FeedbackCenter.shared.history = records }
            }
        }
    }

    var report: ProblemReport {
        ProblemReport(system: system, scan: scan, history: history, crash: crash,
                      description: description)
    }
}

/// The report window: what the user wants to say, then the whole report as it
/// will leave, then the ways it can leave. Nothing goes anywhere until one of
/// the buttons is pressed, and each of them hands the text to something the
/// user drives — the browser, Mail, a file, the clipboard.
struct ReportView: View {
    static let windowID = "report"

    @ObservedObject private var center = FeedbackCenter.shared
    @ObservedObject private var loc = L10n.shared
    var renderMode = false
    var supportEmail = ProblemReport.supportEmail(Bundle.main.infoDictionary)

    var body: some View {
        let report = center.report
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text(loc[.reportTitle]).font(.system(size: 15, weight: .semibold))
                Text(loc[.reportIntro])
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 18).padding(.top, 18).padding(.bottom, 12)
            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text(loc[.reportWhatLabel]).font(.system(size: 12, weight: .medium))
                TextEditor(text: $center.description)
                    .font(.system(size: 12))
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .frame(height: 84)
                    .background(Color(nsColor: .textBackgroundColor))
                    .overlay(alignment: .topLeading) {
                        if center.description.isEmpty {
                            Text(loc[.reportWhatPlaceholder])
                                .font(.system(size: 12)).foregroundStyle(.tertiary)
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(RoundedRectangle(cornerRadius: 4)
                        .stroke(Color(nsColor: .separatorColor)))

                Text(loc[.reportContents]).font(.system(size: 12, weight: .medium)).padding(.top, 10)
                // Scrolls rather than truncates: the point of the window is
                // that every line of it can be read before it leaves.
                viewportScroller(renderMode: renderMode) {
                    Text(report.text)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .stroke(Color(nsColor: .separatorColor)))
            }
            .padding(.horizontal, 18).padding(.vertical, 14)

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let notice = center.notice {
                    Label(notice, systemImage: "info.circle")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    Button(loc[.reportCopy]) { copy(report.text); center.notice = loc[.reportCopied] }
                    Button(loc[.reportSave]) { save(report) }
                    Spacer()
                    if let supportEmail {
                        Button(loc[.reportEmail]) { email(report, to: supportEmail) }
                            .tip(loc[.reportEmail], loc[.reportEmailTip])
                    }
                    Button(loc[.reportOpenIssue]) { openIssue(report) }
                        .keyboardShortcut(.defaultAction)
                        .tip(loc[.reportOpenIssue], loc[.reportOpenIssueTip])
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
        }
        .frame(minWidth: 640, idealWidth: 720, minHeight: 600, idealHeight: 780)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Ways out, each one the user's

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func openIssue(_ report: ProblemReport) {
        let issue = report.githubIssue()
        if let overflow = issue.clipboard {
            copy(overflow)
            center.notice = loc[.reportOnClipboard]
        } else {
            center.notice = nil
        }
        NSWorkspace.shared.open(issue.url)
    }

    /// A draft in the user's mail app, through the system's sharing service so
    /// the whole report fits; a `mailto:` link where no such service exists.
    private func email(_ report: ProblemReport, to address: String) {
        let text = report.text
        if let service = NSSharingService(named: .composeEmail), service.canPerform(withItems: [text]) {
            service.recipients = [address]
            service.subject = report.emailSubject
            service.perform(withItems: [text])
            return
        }
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let subject = report.emailSubject.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let body = text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        if let url = URL(string: "mailto:\(address)?subject=\(subject)&body=\(body)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func save(_ report: ProblemReport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Disk Map report.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try report.text.write(to: url, atomically: true, encoding: .utf8)
            center.notice = nil
        } catch {
            center.notice = error.localizedDescription
        }
    }
}

/// Over the top of a window on the launch after a crash. Quiet on purpose: it
/// asks, once, and goes away with either answer.
struct CrashBanner: View {
    @ObservedObject private var loc = L10n.shared
    let send: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.bubble")
                .font(.system(size: 14)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(loc[.crashBannerTitle]).font(.system(size: 12, weight: .semibold))
                Text(loc[.crashBannerBody]).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button(loc[.crashNotNow], action: dismiss).controlSize(.small)
            Button(loc[.crashSendReport], action: send).controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
    }
}
