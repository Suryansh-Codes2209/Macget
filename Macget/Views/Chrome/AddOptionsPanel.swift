import SwiftUI

/// The command bar's add options: the link, destination, connections,
/// checksum and whether to start now. Backed by `AddDownloadViewModel`.
struct AddOptionsPanel: View {
    @Environment(\.theme) private var theme
    @Bindable var vm: AddDownloadViewModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a download").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text)
            field("Link") {
                TextField("https://… or magnet:?…", text: $vm.urlString)
                    .textFieldStyle(.roundedBorder)
            }
            field("Save to") {
                HStack {
                    Text(vm.destinationFolder.path)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(theme.text)
                    Spacer()
                    Button("Choose…") { vm.chooseFolder() }.buttonStyle(.moon(.secondary, compact: true))
                }
            }
            field("Connections") {
                Stepper(value: $vm.threadCount, in: 1...Download.maxThreadCount) {
                    Text("\(vm.threadCount)").monospacedDigit().foregroundStyle(theme.text)
                }
            }
            field("Checksum") {
                TextField("Optional, e.g. sha256=…", text: $vm.checksumText)
                    .textFieldStyle(.roundedBorder)
                    .foregroundStyle(vm.checksumIsAcceptable ? theme.text : theme.err)
            }
            Toggle("Start immediately", isOn: $vm.startImmediately)
                .foregroundStyle(theme.text)
            HStack {
                Spacer()
                Button("Cancel", action: close).buttonStyle(.moon(.ghost)).keyboardShortcut(.cancelAction)
                Button("Download") {
                    Task {
                        if await vm.submit() { vm.reset(); close() }
                    }
                }
                .buttonStyle(.moon(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!vm.isValid || !vm.checksumIsAcceptable)
            }
        }
        .font(Theme.Typeface.body)
        .padding(18)
        .frame(width: 440)
        .background(theme.cardGradient)
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(theme.muted).frame(width: 86, alignment: .leading)
            content()
        }
    }
}
