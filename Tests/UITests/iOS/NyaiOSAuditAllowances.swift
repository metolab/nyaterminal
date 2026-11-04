import XCTest

/// What the accessibility audit may report without failing, element by element, each with why. Everything is still written to the
/// audit log. An element is named by its identifier, or by its label where it has none, such as a section header the system draws.
struct AuditAllowance {
    enum Match {
        case identifier(String)
        case identifierPrefix(String)
        case label(String)
        case labelPrefix(String)
        /// For a label made of numbers that change from run to run, such as a time or a count.
        case labelMatching(String)
        /// A finding with no element: the audit could not resolve the SwiftUI node it measured, so there is nothing to name but the
        /// screen it was on.
        case unnamed(onScreen: String)
    }

    let type: XCUIAccessibilityAuditType
    let match: Match
    let reason: String

    init(_ type: XCUIAccessibilityAuditType, _ match: Match, _ reason: String) {
        self.type = type
        self.match = match
        self.reason = reason
    }

    func covers(type: XCUIAccessibilityAuditType, identifier: String, label: String, screen: String) -> Bool {
        guard self.type == type else { return false }
        switch match {
        case .unnamed(let onScreen): return identifier.isEmpty && label.isEmpty && screen == onScreen
        case .identifier(let value): return identifier == value
        case .identifierPrefix(let value): return identifier.hasPrefix(value)
        case .label(let value): return identifier.isEmpty && label == value
        case .labelPrefix(let value): return identifier.isEmpty && label.hasPrefix(value)
        case .labelMatching(let pattern):
            return identifier.isEmpty && label.range(of: pattern, options: .regularExpression) != nil
        }
    }
}

/// Why each kind of allowance is one. Every entry in the table below names its element and one of these.
enum AuditReason {
    static let barButton = """
        A navigation bar or toolbar button. The system draws it, holds it at the bar's size whatever the type size, as in every app, \
        and measures its contrast against whatever scrolls under the glass bar.
        """
    static let secondaryText = """
        Text in the system's secondary label colour, Apple's colour for a row's detail, which follows the appearance and Increase \
        Contrast by itself. "Nearly passed" is the audit's own margin above 4.5:1's guess for it.
        """
    static let titleMenu = """
        The navigation bar's title on a phone's terminal, which the system turns into the button for the title's menu \
        (`toolbarTitleMenu`). The system sizes it to the title's text; the whole title area answers a tap. Named by the fixture's tab, \
        whose title is its directory.
        """
    static let formLabel = """
        A form row's label or value in the system's body style. It grows with the type size, which the largest-type walk shows in its \
        screenshots; at the default size the audit reports it as a guess.
        """
    static let selectedRow = """
        A row the list draws as selected, in the system's selection colour, with the text colours the system gives a selected row.
        """
    static let textField = "A text field, which scrolls its text sideways by design. The audit calls a field that can scroll clipped."
    static let valueText = """
        A short value in a row, such as "Yes" or "None". It is not a control: the row is what is pressed, and the audit measured the \
        word's own frame.
        """
    static let notWords = "A host, an address, a fingerprint or a version is not a word, and is what the element has to say."
    static let debugOnly = "The Debug build's warning about its unencrypted secrets. Release builds have no such label."
    static let dimmedOrSelected = """
        Behind something the system dims, or drawn as selected: under a sheet or Settings, under the Files panel that an iPad in \
        portrait lays over the detail, or in a list's selected row. On its own screen, in front, the same element is not reported.
        """
    static let unnamed = """
        The audit could not say which element it measured ("SwiftUI.AccessibilityNode", no element), so it is named by its screen. \
        These were hidden by the old category-wide ignores. Each screen's screenshot was looked at.
        """
    static let primaryOnSheet = """
        Primary text on a preview sheet's own background. Reported only on an iPad on its side, whose screenshot shows black on near \
        white; in the light, dark, Chinese and largest-type walks the same element is not reported.
        """
    static let pathBar = """
        A button in the Files panel's path bar, a slim line of small text as the Files app's path is: 32 points high rather than 44, \
        so that the bar is not taller than the rows under it. Each is as wide as its folder's name, and at least 32 points.
        """
    static let clippedGuess = """
        The audit's estimate that the text may be clipped at a larger size. The largest-type walk screenshots every one of these \
        screens, and they were looked at for clipping.
        """
}

/// Every allowance, found by running the walks in each appearance, language, orientation and the largest type, on an iPhone and an
/// iPad (`NYA_UI_AUDIT_COLLECT`). Grouped by reason.
enum AuditAllowances {
    static let all: [AuditAllowance] = [
        // barButton
        AuditAllowance(.contrast, .identifier("files.name.cancel"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("files.name.confirm"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("files.preview.done"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("host.delete"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("host.edit"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("hostForm.cancel"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("hostForm.save"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("hostKey.accept"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("hostKey.reject"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("key.delete"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("key.rename"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("keyGenerate.cancel"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("keyGenerate.confirm"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("keyImport.cancel"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("keyImport.confirm"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("keyInstall.close"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("keyInstall.confirm"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("name.cancel"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("name.confirm"), AuditReason.barButton),
        AuditAllowance(.contrast, .identifier("settings.done"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("files.name.cancel"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("files.name.confirm"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("files.preview.done"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("host.delete"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("host.edit"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("hostForm.cancel"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("hostForm.save"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("hostKey.accept"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("hostKey.reject"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("key.delete"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("key.rename"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("keyGenerate.cancel"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("keyGenerate.confirm"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("keyImport.cancel"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("keyImport.confirm"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("keyInstall.close"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("keyInstall.confirm"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("name.cancel"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("name.confirm"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("settings.done"), AuditReason.barButton),
        AuditAllowance(.dynamicType, .identifier("workspace.newTab"), AuditReason.barButton),
        AuditAllowance(.textClipped, .identifier("workspace.newTab"), AuditReason.barButton),
        // clippedGuess
        AuditAllowance(.textClipped, .identifier("transfers.clear"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .identifierPrefix("files.crumb."), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .identifierPrefix("transfer.status."), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("Confirm Host Key"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("Do the same for the rest"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("General"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("The host’s settings"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("Transfers"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("fixture"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("home"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("polish-untrusted"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .label("其余项目同样处理"), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .labelPrefix("rw-"), AuditReason.clippedGuess),
        // dimmedOrSelected
        AuditAllowance(.contrast, .identifier("dev.secrets.label"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("files.edit"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("host.user"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.mouse"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.openSettings"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.reload"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.restartServer"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.updateHerdr"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.serverBehind.restart"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.session"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.state"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("machine.version"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifier("transfers.clear"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifierPrefix("files.crumb."), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifierPrefix("key.usedBy."), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .identifierPrefix("transfer.conflict."), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("An OpenSSH private key. It stays on this device and is kept decrypted under the app’s protection, so the passphrase is needed only once."), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("Connection Test"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("General"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("Keys"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("Machines"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("Optional. Without a name, herdr numbers it."), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("Public Key"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("Session"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("Target"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("This machine"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("This machine's key is not trusted yet"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("This machine’s key is not trusted yet"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("User"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("Workspaces"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("fixture"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("home"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("notes.txt"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("polish"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("polish-untrusted"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("ui-key"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("upload me.txt"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("公钥"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("此机器的密钥尚未受信任"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("目标"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("连接测试"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .label("通用"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .labelMatching("^\\d+$"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .labelPrefix("Ed25519 · SHA256:"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .labelPrefix("lyn@"), AuditReason.dimmedOrSelected),
        AuditAllowance(.contrast, .labelPrefix("rw-"), AuditReason.dimmedOrSelected),
        // formLabel
        AuditAllowance(.dynamicType, .identifier("dev.secrets.label"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("files.edit"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("host.address"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("host.auth"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("host.enabled"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("host.keepalive"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("host.port"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("host.proxy"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("host.session"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("host.user"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("hostForm.key.generate"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("machine.mouse"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("machine.noWorkspaces"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("machine.openSettings"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("machine.reload"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("machine.restartServer"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("machine.updateHerdr"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("machine.serverBehind.restart"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifier("machine.session"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifierPrefix("key.usedBy."), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .identifierPrefix("transfer.status."), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Address"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Authentication"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Compare this with the output of ssh-keygen -lf on the server."), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Copy Public Key"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Connect on this device"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Only on this device"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Sync with iCloud"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("General"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Host Key"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Keepalive"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Key presented now"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Key"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Mouse input"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Mute machines"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Port"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Proxy"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Session"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("This machine"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("This machine's key is not trusted yet"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("This machine’s key is not trusted yet"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Used By"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("User"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("Workspaces"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("cursor"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("fixture"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("polish"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("polish-untrusted"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("ssh-ed25519"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("ui-key"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("upload me.txt"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("主机密钥"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("代理"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("会话"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("使用者"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("保活"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("在此设备上连接"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("仅限本机"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("通过 iCloud 同步"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("地址"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("密钥"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("工作区"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("当前提供的密钥"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("拷贝公钥"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("此机器的密钥尚未受信任"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("用户名"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("端口"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("请与服务器上 ssh-keygen -lf 的输出进行比对。"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("身份验证"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("通用"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .label("静音机器"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .labelMatching("^\\d+$"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .labelMatching("^\\d{1,2}:\\d{2}(.[AP]M)?$"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .labelPrefix("Ed25519 · SHA256:"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .labelPrefix("Needs input · "), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .labelPrefix("SHA256:"), AuditReason.formLabel),
        AuditAllowance(.dynamicType, .labelPrefix("需要输入 · "), AuditReason.formLabel),
        // notWords
        AuditAllowance(.sufficientElementDescription, .identifier("host.address"), AuditReason.notWords),
        AuditAllowance(.sufficientElementDescription, .identifier("machine.version"), AuditReason.notWords),
        AuditAllowance(.sufficientElementDescription, .identifierPrefix("files.row."), AuditReason.notWords),
        AuditAllowance(.sufficientElementDescription, .label("notes.txt"), AuditReason.notWords),
        // primaryOnSheet
        AuditAllowance(.contrast, .identifier("files.preview.text"), AuditReason.primaryOnSheet),
        // secondaryText
        AuditAllowance(.contrast, .identifier("detail.empty"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("host.address"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("host.auth"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("host.enabled"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("host.keepalive"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("host.port"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("host.proxy"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("host.session"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("hostForm.key.generate"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("info.dataDirectory"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("info.secrets"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("settings.cloud.status"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("key.created"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("key.fingerprint"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("key.install"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("key.type"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("keyImport.chooseFile"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("machine.noWorkspaces"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifier("test.start"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .identifierPrefix("transfer.status."), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("About"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Authentication"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Check host key"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Compare this with the output of ssh-keygen -lf on the server."), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Connection"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Copy Public Key"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Creates a new Ed25519 key. Its private half never leaves this device."), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Find herdr"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Host Key"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Log In"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Log in"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Mute machines"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("OpenSSH 私钥。它保留在此设备上，并在应用保护下以解密形式保存，因此密码短语只需输入一次。"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Private Key"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Reach the address"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Run a command"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("SSH handshake"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("SSH 握手"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Settings"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Storage"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Terminal"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Sidebar"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("iCloud"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .labelPrefix("Each machine can choose its own second line"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .labelPrefix("Machines, accepted host keys and these settings"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .labelPrefix("The font size is kept on this device only"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("The named herdr session on this machine. Leave empty for the default session."), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("This list works without them. Turn them on to hear about agents while the app is in the background on a Mac, or shortly after leaving it on iOS."), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("Used By"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("ssh-ed25519"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("主机密钥"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("使用者"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("创建新的 Ed25519 密钥。其私钥不会离开此设备。"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("可选。不填写时由 herdr 自动编号。"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("密钥"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("工作区"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("拷贝公钥"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("机器"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("查找 herdr"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("检查主机密钥"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("此列表无需系统通知也能使用。开启后，Mac 上应用在后台时、iOS 上刚离开应用后不久，都能收到智能体的通知。"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("此机器上指定名称的 herdr 会话。留空则使用默认会话。"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("登录"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("私钥"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("请与服务器上 ssh-keygen -lf 的输出进行比对。"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("身份验证"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("运行命令"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("连接到地址"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .label("静音机器"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .labelMatching("^\\d{1,2}:\\d{2}(.[AP]M)?$"), AuditReason.secondaryText),
        // A file's date and size under its name in the Files panel, which change from run to run.
        AuditAllowance(.contrast, .labelMatching("^[A-Z][a-z]{2} \\d{1,2}, \\d{4} at "), AuditReason.secondaryText),
        AuditAllowance(.contrast, .labelMatching("^\\d{4}年\\d{1,2}月\\d{1,2}日"), AuditReason.secondaryText),
        AuditAllowance(.textClipped, .labelMatching("^[A-Z][a-z]{2} \\d{1,2}, \\d{4} at "), AuditReason.clippedGuess),
        AuditAllowance(.textClipped, .labelMatching("^\\d{4}年\\d{1,2}月\\d{1,2}日"), AuditReason.clippedGuess),
        AuditAllowance(.contrast, .labelPrefix("/private/tmp/nya-ui-"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .labelPrefix("Needs input · "), AuditReason.secondaryText),
        AuditAllowance(.contrast, .labelPrefix("SHA256:"), AuditReason.secondaryText),
        AuditAllowance(.contrast, .labelPrefix("需要输入 · "), AuditReason.secondaryText),
        // textField
        AuditAllowance(.textClipped, .identifier("hostForm.name"), AuditReason.textField),
        AuditAllowance(.textClipped, .identifier("keyGenerate.name"), AuditReason.textField),
        AuditAllowance(.textClipped, .identifier("keyImport.name"), AuditReason.textField),
        // unnamed
        AuditAllowance(.contrast, .unnamed(onScreen: "files-conflict"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "files-transfers"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "host-detail"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "host-form-edit"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "host-form-new"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "key-detail"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "key-import"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "key-install"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "settings"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "settings-machines"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "settings-keys"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "settings-terminal"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "settings-sidebar"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "settings-cloud"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "settings-about"), AuditReason.unnamed),
        AuditAllowance(.contrast, .unnamed(onScreen: "sidebar"), AuditReason.unnamed),
        AuditAllowance(.dynamicType, .unnamed(onScreen: "host-detail"), AuditReason.unnamed),
        AuditAllowance(.dynamicType, .unnamed(onScreen: "host-form-edit"), AuditReason.unnamed),
        AuditAllowance(.dynamicType, .unnamed(onScreen: "hostkey-decision"), AuditReason.unnamed),
        AuditAllowance(.textClipped, .unnamed(onScreen: "files-conflict"), AuditReason.unnamed),
        AuditAllowance(.textClipped, .unnamed(onScreen: "files-transfers"), AuditReason.unnamed),
        AuditAllowance(.textClipped, .unnamed(onScreen: "sidebar"), AuditReason.unnamed),
        // valueText
        AuditAllowance(.hitRegion, .identifier("files.edit"), AuditReason.valueText),
        AuditAllowance(.hitRegion, .identifier("files.up"), AuditReason.pathBar),
        AuditAllowance(.hitRegion, .identifier("files.home"), AuditReason.pathBar),
        AuditAllowance(.hitRegion, .identifierPrefix("files.crumb."), AuditReason.pathBar),
        AuditAllowance(.hitRegion, .label("home"), AuditReason.titleMenu),
        AuditAllowance(.hitRegion, .identifier("host.enabled"), AuditReason.valueText),
        AuditAllowance(.hitRegion, .identifier("host.proxy"), AuditReason.valueText),
        AuditAllowance(.hitRegion, .identifier("transfers.clear"), AuditReason.valueText),
    ]

    static func covers(type: XCUIAccessibilityAuditType, identifier: String, label: String, screen: String) -> Bool {
        all.contains { $0.covers(type: type, identifier: identifier, label: label, screen: screen) }
    }
}

