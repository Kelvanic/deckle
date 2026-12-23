import SwiftUI

struct DeskSetupsView: View {
    @EnvironmentObject private var state: AppState
    @State private var isNaming = false
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(L("Desk setups")).font(.system(size: 15, weight: .bold, design: .rounded))
                Spacer()
                Button(isNaming ? L("Cancel") : L("Save current…")) {
                    isNaming.toggle()
                    name = ""
                    nameFocused = isNaming
                }
                .font(.system(size: 11, weight: .medium))
                .buttonStyle(.plain)
                .foregroundStyle(StudioStyle.rust)
                .disabled(state.deskSetups.count >= 8 || state.previewPaper != nil)
            }
            if isNaming {
                HStack {
                    TextField(L("Name this setup"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                        .onSubmit(save)
                    Button(L("Save"), action: save)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            if state.deskSetups.isEmpty {
                Text(L("Save a paper, intensity, grain and matte combination for your next session."))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(state.deskSetups) { setup in
                        let available = state.paperExists(id: setup.textureID)
                        let selected = state.isDisplaying(setup)
                        Button { state.apply(setup) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Image(systemName: selected ? "checkmark.circle.fill" : setupSymbol(setup.name))
                                        .font(.system(size: 15, weight: .medium))
                                        .accessibilityHidden(true)
                                    Spacer(minLength: 0)
                                    Text("\(Int(setup.intensity * 100))%")
                                        .font(.system(size: 9, design: .monospaced))
                                }
                                .foregroundStyle(selected ? StudioStyle.rust : .secondary)
                                Text(setup.displayName).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                Text(available ? L("Paper + finish") : L("Paper missing"))
                                    .font(.system(size: 9)).foregroundStyle(.secondary)
                            }
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selected ? StudioStyle.sky.opacity(0.65) : StudioStyle.panel)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(selected ? StudioStyle.rust.opacity(0.5) : Color.primary.opacity(0.08)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(StudioButtonStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .disabled(!available || state.previewPaper != nil)
                        .help(available ? LF("Apply %@: paper, intensity, grain and matte", setup.displayName) : L("The paper used by this setup was deleted"))
                        .contextMenu {
                            Button(L("Remove setup"), role: .destructive) {
                                state.deskSetups.removeAll { $0.id == setup.id }
                            }
                        }
                    }
                }
            }
            if state.previewPaper != nil {
                Text(L("Finish your Paper Mill preview to use desk setups."))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if state.deskSetups.count >= 8 {
                Text(L("8 setups saved. Right-click a setup to remove it."))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }

    private func setupSymbol(_ name: String) -> String {
        switch name.lowercased() {
        case "read": return "book.closed"
        case "write": return "pencil.tip"
        case "unwind": return "moon.stars"
        default: return "bookmark"
        }
    }

    private func save() {
        if state.saveDeskSetup(name: name) { isNaming = false; name = "" }
    }
}
