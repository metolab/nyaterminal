import DesignSystem
import Foundation
import HostLink
import TerminalBackend
import Transfers

/// What a pane's session can be asked to send. Everything here goes nowhere unless the pane is live.
extension TerminalPaneSession {
    func send(_ command: TerminalCommand) {
        router.sendInput(command)
    }

    func syncInput() {
        router.setAcceptsInput(isLive && status.acceptsInput)
    }

    func forward(_ event: TerminalPointerEvent) {
        guard mouse.admit(event) else { return }
        send(.mouse(event.action, button: event.button, cell: event.cell, modifiers: event.modifiers))
    }

    /// Whether a left drag with no Shift or Command is the program's alone, with no selection of the surface's own, as in Ghostty
    /// over a program that tracks the mouse. Only for Claude Code: its fullscreen view selects text itself and copies it unwrapped,
    /// which a selection of the screen cannot be, with `pbcopy` on this Mac and with OSC 52 always. herdr gives OSC 52 to its
    /// endpoint's client in front and to no control stream, so over SSH this holds only on the endpoint; elsewhere a drag stays the
    /// surface's, or nothing would be copied at all.
    ///
    /// herdr's frames do not say whether the program tracks the mouse, so its name stands in. Claude Code's classic view does
    /// not track it, and there a plain drag selects nothing: Shift-drag still does. See "Selection over Claude Code on this Mac" in docs/ARCHITECTURE.md.
    var programTakesPlainDrags: Bool {
        (machineIsLocal || mouse.deliversProgramCopies) && mouse.reachedProgramLastAttach
            && pane?.agent == Self.selectingAgent
    }

    /// herdr's name for Claude Code, in `pane.agent`.
    static let selectingAgent = "claude"

    /// Whether a paste would get anywhere now: keys and pastes go only to a live pane.
    var acceptsPaste: Bool { isLive && status.acceptsInput }

    /// **The seam for pasting**: one `terminal.input` holding one complete bracketed paste. Not libghostty's paste, which
    /// never saw `?2004` and would send unbracketed text. Throws if it is too long for one message, or if the pane is not live,
    /// where it would go nowhere.
    public func pasteText(_ text: String) throws {
        let command = try TerminalPaste.command(for: text)
        guard router.sendInput(command) else { throw PasteRefusal.notLive }
    }

    /// Text from the system's paste: one paste, after asking if it could run as a command. A program that has not asked for
    /// bracketed paste gets every line as if typed, and only the server knows which programs have.
    func paste(_ text: String) {
        guard acceptsPaste else { return refused(PasteRefusal.notLive) }
        if TerminalPasteRules.needsConfirmation(text), dependenciesWantPasteWarnings {
            pendingPaste = PendingPaste(text: text)
        } else {
            send(pasted: text)
        }
    }

    public func confirmPendingPaste(_ pending: PendingPaste) {
        pendingPaste = nil
        send(pasted: pending.text)
    }

    public func cancelPendingPaste() {
        pendingPaste = nil
    }

    private func send(pasted text: String) {
        do {
            try pasteText(text)
        } catch {
            refused(error)
        }
    }

    /// Nothing is pasted without saying so.
    private func refused(_ error: any Error) {
        attachmentActivity = .failed(TerminalPasteRules.describe(error))
    }

    // MARK: Files and images

    /// Uploads them, then pastes their paths, quoted, through the one seam for pasting. A newer paste replaces an older one still
    /// uploading, and only the newest one's progress and outcome show. Nothing is uploaded for a pane that could not take the
    /// paths, and files a drop staged on this device go when the paste is done, however it went.
    func pasteAttachments(_ items: [PasteAttachment]) {
        guard let uploader = pasteUploader, acceptsPaste else {
            LocalStaging.drop.discard(items)
            if pasteUploader != nil { refused(PasteRefusal.notLive) }
            return
        }
        attachmentTask?.cancel()
        let token = UUID()
        attachmentToken = token
        attachmentActivity = .uploading(fraction: 0)
        let machine = key.machine
        attachmentTask = Task { [weak self] in
            defer { LocalStaging.drop.discard(items) }
            do {
                let paths = try await uploader.upload(items, to: machine) { fraction in
                    Task { @MainActor in self?.attachmentProgress(fraction, token: token) }
                }
                try Task.checkCancellation()
                try self?.pasteText(try ShellWord.insertion(for: paths))
                self?.attachmentFinished(nil, token: token)
            } catch where error is CancellationError || (error as? HostLinkError) == .cancelled {
                self?.attachmentFinished(nil, token: token)
            } catch {
                self?.attachmentFinished(.failed(TerminalPasteRules.describe(error)), token: token)
            }
        }
    }

    /// Pastes what a pasteboard holds, as the system's paste would. Automation gives it a private pasteboard's, so that it
    /// never touches what a person has copied.
    public func paste(_ content: ClipboardContent) {
        switch content {
        case .empty: break
        case .text(let text): paste(text)
        case .files(let urls): pasteAttachments(urls.map(PasteAttachment.file))
        case .image(let data, let name): pasteAttachments([.data(data, suggestedName: name)])
        }
    }

    public func pasteAttachmentsForTesting(_ items: [PasteAttachment]) {
        pasteAttachments(items)
    }

    private func attachmentProgress(_ fraction: Double, token: UUID) {
        guard attachmentToken == token, case .uploading = attachmentActivity else { return }
        attachmentActivity = .uploading(fraction: fraction)
    }

    /// Only the newest paste says how it went: a cancelled older one must not clear a newer one's progress.
    private func attachmentFinished(_ activity: PasteAttachmentActivity?, token: UUID) {
        guard attachmentToken == token else { return }
        attachmentActivity = activity
        attachmentTask = nil
        attachmentToken = nil
    }

    public func cancelAttachments() {
        attachmentTask?.cancel()
        attachmentTask = nil
        attachmentToken = nil
        attachmentActivity = nil
    }

    /// Bytes as if typed, from something other than the keyboard. Nothing is sent unless the pane is live.
    public func sendInput(_ data: Data) {
        send(.input(data))
    }

    /// Moves the server's scrollback by lines, with the same effect as the wheel.
    public func scroll(_ direction: TerminalScrollDirection, lines: UInt16) {
        send(.scroll(direction, lines: lines, cell: nil))
    }

    /// Back to the live end of the output.
    public func jumpToBottom() {
        guard let offset = scroll?.offsetFromBottom, offset > 0 else { return }
        send(.scroll(.newer, lines: UInt16(min(offset, UInt64(UInt16.max))), cell: nil))
    }
}
