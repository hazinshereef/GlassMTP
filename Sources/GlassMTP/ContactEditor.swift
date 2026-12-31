import SwiftUI

/// Adds a contact on the phone, or changes one.
struct ContactEditor: View {
    let companion: Companion
    /// Nil for a new contact.
    let contact: Contact?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var phones: [Row] = []
    @State private var emails: [Row] = []

    struct Row: Identifiable { let id = UUID(); var old = "", value = "", isRemoved = false
        var change: Companion.Change? {
            let new = isRemoved ? "" : value.trimmingCharacters(in: .whitespacesAndNewlines)
            return new == old ? nil : .init(old: old, new: new)
        }
        var isFilled: Bool { !isRemoved && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(contact == nil ? "New Contact" : "Edit Contact").font(.title2.bold())
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            section("Phone numbers", "Add Number", $phones)
            section("Email addresses", "Add Email", $emails)
            HStack {
                Text("Saved on your phone, and in the account it keeps contacts in.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || !(phones + emails).contains(where: \.isFilled))
                    .help("A contact needs a name and a number or email address")
            }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear {
            name = contact?.name ?? ""
            phones = contact?.phones.map { Row(old: $0.value, value: $0.value) } ?? [Row()]
            emails = contact?.emails.map { Row(old: $0.value, value: $0.value) } ?? []
        }
    }

    private func section(_ title: String, _ add: String, _ rows: Binding<[Row]>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(rows) { $row in
                if !row.isRemoved {
                    HStack {
                        TextField(title, text: $row.value).labelsHidden().textFieldStyle(.roundedBorder)
                        Button("Remove", systemImage: "minus.circle.fill") { row.isRemoved = true }
                            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("Remove")
                    }
                }
            }
            Button(add, systemImage: "plus") { rows.wrappedValue.append(Row()) }.buttonStyle(.link)
        }
    }

    private func save() {
        if companion.save(contact, name: name, phones: phones.compactMap(\.change), emails: emails.compactMap(\.change)) { dismiss() } else {
            companion.problem = "Your phone isn't connected, so the contact wasn't saved."
            dismiss()
        }
    }
}
