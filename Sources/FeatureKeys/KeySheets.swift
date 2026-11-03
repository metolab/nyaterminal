import DesignSystem
import SwiftUI
import UniformTypeIdentifiers

/// A small sheet with a title, Cancel and a confirming action.
struct KeySheetScaffold<Content: View>: View {
    let title: String
    let confirmLabel: String
    let confirmIdentifier: String
    let cancelIdentifier: String
    let isWorking: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            // A tap beside the sheet must not throw away what was typed.
            Form { content }
                .interactiveDismissDisabled()
                .nyaForm()
                .navigationTitle(title)
                .nyaDetailTitle()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(L10n.text("common.cancel"), action: onCancel)
                            .accessibilityIdentifier(cancelIdentifier)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(confirmLabel, action: onConfirm)
                            .disabled(isWorking)
                            .accessibilityIdentifier(confirmIdentifier)
                    }
                }
        }
    }
}

struct KeyNameField: View {
    @Binding var name: String
    let issue: KeyNameIssue?
    let identifier: String

    var body: some View {
        TextField(text: $name, prompt: Text(verbatim: L10n.text("form.name.prompt"))) {
            Text(verbatim: L10n.text("form.name"))
        }
        .accessibilityIdentifier(identifier)
        if let issue {
            Text(verbatim: issue.message)
                .font(Typeface.caption)
                .foregroundStyle(Palette.failure)
                .accessibilityIdentifier("\(identifier).issue")
        }
    }
}

struct KeyGenerateSheet: View {
    @Bindable var model: KeyGenerateModel

    var body: some View {
        KeySheetScaffold(
            title: L10n.text("generate.title"), confirmLabel: L10n.text("generate.confirm"),
            confirmIdentifier: "keyGenerate.confirm", cancelIdentifier: "keyGenerate.cancel",
            isWorking: model.isWorking, onCancel: { model.cancel() },
            onConfirm: { Task { await model.generate() } },
            content: {
                Section {
                    KeyNameField(name: $model.name, issue: model.issue, identifier: "keyGenerate.name")
                } footer: {
                    Text(verbatim: L10n.text("generate.footer"))
                }
                if let failure = model.failure {
                    InlineNotice(severity: .failure, title: L10n.text("generate.failed"), message: failure)
                }
            }
        )
        .nyaSheetSize(width: 440, height: 240)
    }
}

struct KeyRenameSheet: View {
    @Bindable var model: KeyRenameModel

    var body: some View {
        KeySheetScaffold(
            title: L10n.text("rename.title"), confirmLabel: L10n.text("common.save"),
            confirmIdentifier: "keyRename.confirm", cancelIdentifier: "keyRename.cancel",
            isWorking: false, onCancel: { model.cancel() },
            onConfirm: { Task { await model.save() } },
            content: {
                KeyNameField(name: $model.name, issue: model.issue, identifier: "keyRename.name")
                if let failure = model.failure {
                    InlineNotice(severity: .failure, title: L10n.text("rename.failed"), message: failure)
                }
            }
        )
        .nyaSheetSize(width: 440, height: 200)
    }
}

struct KeyImportSheet: View {
    @Bindable var model: KeyImportModel
    @State private var isPickingFile = false

    var body: some View {
        KeySheetScaffold(
            title: L10n.text("import.title"), confirmLabel: L10n.text("import.confirm"),
            confirmIdentifier: "keyImport.confirm", cancelIdentifier: "keyImport.cancel",
            isWorking: model.isWorking, onCancel: { model.cancel() },
            onConfirm: { Task { await model.importKey() } },
            content: {
                Section {
                    KeyNameField(name: $model.name, issue: model.nameIssue, identifier: "keyImport.name")
                }
                keySection
                if model.needsPassphrase { passphraseSection }
                problemSection
            }
        )
        .nyaSheetSize(width: 560, height: 540)
        .fileImporter(isPresented: $isPickingFile, allowedContentTypes: [.item]) { result in
            if case .success(let url) = result { model.load(from: url) }
        }
    }

    private var keySection: some View {
        Section {
            Button(L10n.text("import.chooseFile")) { isPickingFile = true }
                .accessibilityIdentifier("keyImport.chooseFile")
            TextEditor(text: $model.keyText)
                .font(Typeface.code)
                .frame(minHeight: 120)
                .nyaPlainEntry()
                .accessibilityLabel(Text(verbatim: L10n.text("import.pasteLabel")))
                .accessibilityIdentifier("keyImport.text")
        } header: {
            Text(verbatim: L10n.text("import.section.key"))
        } footer: {
            Text(verbatim: L10n.text("import.footer"))
        }
    }

    private var passphraseSection: some View {
        Section(L10n.text("import.section.passphrase")) {
            SecureField(text: $model.passphrase) {
                Text(verbatim: L10n.text("import.passphrase"))
            }
            .accessibilityIdentifier("keyImport.passphrase")
        }
    }

    @ViewBuilder private var problemSection: some View {
        if let text = model.problem?.text {
            InlineNotice(severity: .failure, title: text.summary, message: text.detail)
                .accessibilityIdentifier("keyImport.problem")
        }
    }
}
