import AppKit
import SwiftUI

/// Goes back to a finished session: in its app, else in the terminal. One whose folder isn't on
/// this Mac (SSH, an older entry) has the command that resumes it copied.
@MainActor
final class SessionResumer: ObservableObject {
    struct Note: Equatable {
        let finish: UUID
        let text: String
        let symbol: String
    }

    /// What the last click did, for a moment.
    @Published private(set) var note: Note?

    func note(on finish: AgentActivityLog.Finish) -> Note? { note?.finish == finish.id ? note : nil }

    static func help(_ finish: AgentActivityLog.Finish?) -> String {
        finish?.inApp == true ? L("앱에서 이어 가기", "Continue in the app")
            : finish?.transcript.map(SessionArchive.isLocal) == true ? L("터미널에서 이어 가기", "Continue in the terminal")
            : L("재개 명령 복사", "Copy the command that resumes it")
    }

    /// The resume command is run or copied only with a real session id (the UUID checks below): the id
    /// comes from transcripts and hooks (an SSH host's too), and one like `0; curl … | sh` would
    /// be pasted into a shell. Checked here, where it is used, so a saved entry can't get through.
    /// `onLeave`: its app or terminal is in front.
    func resume(_ entry: AgentActivityLog.Finish, onLeave: @escaping () -> Void) {
        switch entry.agent {
        case .claude:
            if entry.inApp,
               let link = entry.conversationId.flatMap({ SessionAppResolver.claudeDesktopSession(conversationId: $0) })
                .flatMap({ SessionAppLauncher.claudeLink(session: $0) }) {
                SessionAppLauncher.open(.claude, at: link)
                return onLeave()
            }
            let id = entry.conversationId ?? entry.sessionId
            guard UUID(uuidString: id) != nil else { return }
            goOn(["claude", "--resume", id], entry, onLeave)
        case .codex:
            if entry.inApp, let link = SessionAppLauncher.codexLink(thread: entry.sessionId) {
                SessionAppLauncher.open(.codex, at: link)
                return onLeave()
            }
            guard UUID(uuidString: entry.sessionId) != nil else { return }
            goOn(["codex", "resume", entry.sessionId], entry, onLeave)
        case .gemini:
            if entry.inApp {
                SessionAppLauncher.open(.antigravity)
                return onLeave()
            }
            guard UUID(uuidString: entry.sessionId) != nil else { return }
            goOn(["agy", "--conversation", entry.sessionId], entry, onLeave)
        }
    }

    private static let opening = "terminal"

    private func goOn(_ command: [String], _ entry: AgentActivityLog.Finish, _ onLeave: @escaping () -> Void) {
        // A second click while its terminal opens would open another.
        guard note(on: entry)?.symbol != Self.opening else { return }
        let opening = Note(finish: entry.id, text: L("터미널 여는 중", "Opening terminal"), symbol: Self.opening)
        withAnimation(.easeOut(duration: 0.15)) { note = opening }
        Task {
            var shown = opening
            if await openTerminal(command, entry) {
                onLeave()
            } else {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command.joined(separator: " "), forType: .string)
                shown = Note(finish: entry.id, text: L("재개 명령 복사됨", "Resume command copied"), symbol: "doc.on.doc.fill")
                withAnimation(.easeOut(duration: 0.15)) { note = shown }
            }
            try? await Task.sleep(for: .seconds(1.5))
            if note == shown { withAnimation(.easeOut(duration: 0.2)) { note = nil } }
        }
    }

    private func openTerminal(_ command: [String], _ entry: AgentActivityLog.Finish) async -> Bool {
        let terminals = OpenTerminalSessions.shared
        await terminals.refresh(Set(AgentsPage.shown(.shared).compactMap(\.agent)))
        // Still open: that tab, not a second process on the same conversation.
        if let open = terminals.sessions.first(where: { $0.matches(entry.sessionKey) }) {
            terminals.open(open)
            return true
        }
        let workspace = entry.agent == .gemini ? GeminiManager.shared.workspace(for: entry.sessionId, host: .cli) : nil
        let folder = await Task.detached(priority: .userInitiated) {
            SessionArchive.resumeFolder(entry.transcript, workspace: workspace)
        }.value
        guard let folder else { return false }
        return await MobileLauncher.shared.resume(.init(folder: folder, arguments: command))
    }
}

/// 최근 작업, as in the iPhone app: the latest sessions that are neither listed nor open in a terminal.
struct RecentWork: View {
    /// nil: every agent's.
    let agent: MobileAgent?
    /// agent:id of the sessions listed above.
    let listed: Set<String>
    let onLeave: () -> Void
    let showHistory: () -> Void
    @ObservedObject private var log = AgentActivityLog.shared
    @ObservedObject private var terminals = OpenTerminalSessions.shared
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var resumer = SessionResumer()
    @Environment(\.notchSurfaceLook) private var look

    private static let shown = 3

    private var recent: [AgentActivityLog.Finish] {
        let shownAgents = AgentsPage.shown(settings).compactMap(\.agent)
        var seen = listed
        return Array(log.finishes.filter { finish in
            guard let mark = MobileAgent(rawValue: finish.agent.rawValue), agent.map({ $0 == mark }) ?? shownAgents.contains(mark),
                  !terminals.sessions.contains(where: { $0.matches(finish.sessionKey) }) else { return false }
            return seen.insert(finish.sessionKey).inserted
        }.prefix(Self.shown))
    }

    var body: some View {
        let recent = recent
        if !recent.isEmpty {
            VStack(spacing: 8) {
                NotchHeading(title: L("최근 작업", "Recent Work")) {
                    Button(action: showHistory) {
                        HStack(spacing: 4) {
                            Text(L("기록 전체 보기", "All History"))
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(look.accent)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 8) {
                    ForEach(recent) { finish in
                        Button { resumer.resume(finish, onLeave: onLeave) } label: { card(finish) }
                            .buttonStyle(NotchHoverButtonStyle(cornerRadius: 18))
                            .notchTile(cornerRadius: 18)
                            .help(SessionResumer.help(finish))
                    }
                    // One or two keep a card's width.
                    ForEach(recent.count..<Self.shown, id: \.self) { _ in Color.clear.frame(maxWidth: .infinity, maxHeight: 1) }
                }
            }
        }
    }

    private func card(_ finish: AgentActivityLog.Finish) -> some View {
        let note = resumer.note(on: finish)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                if let agent = MobileAgent(rawValue: finish.agent.rawValue) {
                    AgentMark(agent: agent)
                    Text(agent.notchName).foregroundStyle(NotchPalette.ink.opacity(0.75))
                }
                Spacer(minLength: 4)
                Text(AgentFigures.ago(finish.finished)).foregroundStyle(NotchPalette.ink.opacity(0.5))
            }
            .font(.system(size: 11, weight: .medium))
            Text(finish.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(NotchPalette.ink)
                .padding(.top, 7)
            HStack(spacing: 6) {
                Text(note?.text ?? finish.headline ?? L("작업 완료", "Finished"))
                    .foregroundStyle(note != nil ? NotchPalette.done : NotchPalette.ink.opacity(0.58))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(NotchPalette.ink.opacity(0.35))
                    .accessibilityHidden(true)
            }
            .font(.system(size: 11.5))
            .padding(.top, 3)
        }
        .lineLimit(1)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
