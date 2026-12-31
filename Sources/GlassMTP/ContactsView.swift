import SwiftUI

struct ContactsView: View {
    let model: AppModel
    @State private var search = ""
    @State private var selection: Contact.ID?
    @State private var editing: Edit?
    @State private var deleting: Contact?

    private struct Edit: Identifiable { let id = UUID(); var contact: Contact? }
    private var canEdit: Bool { companion.allowed.editContacts == true }
    private var whyNot: String {
        companion.allowed.editContacts == nil ? "Needs the newest GlassMTP Link on your phone" : "Turn on Editing contacts in GlassMTP Link on your phone"
    }

    private var companion: Companion { model.companion }
    private var visible: [Contact] { companion.contacts.filter { $0.matches(search) } }

    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 0) {
                PageHeader(title: "Contacts", subtitle: companion.contacts.count.formatted()) {
                    Button("New Contact", systemImage: "plus") { editing = Edit() }
                        .labelStyle(.iconOnly).quietButton().disabled(!canEdit).help(canEdit ? "New contact" : whyNot)
                }
                TextField("Search names, numbers and emails", text: $search).textFieldStyle(.roundedBorder).padding(.horizontal, 20).padding(.bottom, 8)
                List(visible, selection: $selection) { contact in
                    HStack(spacing: 10) {
                        Avatar(name: contact.name)
                        Text(contact.name).lineLimit(1)
                    }
                    .padding(.vertical, 3)
                    .accessibilityElement(children: .combine)
                }
                .scrollContentBackground(.hidden)
                .overlay { if visible.isEmpty, !search.isEmpty { ContentUnavailableView.search(text: search) } }
            }
            .panel().frame(width: 300)
            Group {
                if let contact = companion.contacts.first(where: { $0.id == selection }) { details(contact).id(contact.id).transition(.opacity) } else {
                    ContentUnavailableView("No contact selected", systemImage: "person.crop.circle")
                }
            }
            .panel()
            .animation(.smooth(duration: 0.2), value: selection)
        }
        .padding(12)
        .overlay {
            if !companion.isConnected || companion.allowed.contacts != true {
                Group {
                    if companion.isConnected, companion.allowed.contacts == nil {
                        ContentUnavailableView("Update the phone app", systemImage: "arrow.down.app",
                            description: Text("Your phone has an older GlassMTP Link that can't share contacts yet."))
                    } else { CompanionStatus(companion: companion, isAllowed: false, what: "Contacts") }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(.ultraThickMaterial)
            }
        }
        .onAppear { companion.loadContacts() }
        .sheet(item: $editing) { ContactEditor(companion: companion, contact: $0.contact) }
        .alert("Delete “\(deleting?.name ?? "")” from the phone?", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }) {
            Button("Delete", role: .destructive) { [deleting] in if let deleting { companion.delete(deleting) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("It is also deleted from the account it is synced with, such as Google or Samsung.") }
    }

    private func details(_ contact: Contact) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                Avatar(name: contact.name, size: 96)
                Text(contact.name).font(.title.bold()).multilineTextAlignment(.center).textSelection(.enabled)
                VStack(spacing: 0) {
                    ForEach(contact.phones, id: \.self) { phone in
                        line(phone) {
                            if companion.allowed.messages {
                                Button("Message", systemImage: "message") { companion.compose(to: phone.value); model.page = .messages }
                                    .help("Text this number from your phone")
                            }
                        }
                    }
                    ForEach(contact.emails, id: \.self) { email in
                        line(email) {
                            if let link = email.mail { Link(destination: link) { Label("Email", systemImage: "envelope") }.help("Write an email on this Mac") }
                        }
                    }
                }
                .card(padding: 4)
                HStack {
                    Button("Edit…") { editing = Edit(contact: contact) }
                    Button("Delete…", role: .destructive) { deleting = contact }
                }
                .quietButton().disabled(!canEdit).help(canEdit ? "" : whyNot)
            }
            .frame(maxWidth: 480)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }

    private func line(_ way: Contact.Way, @ViewBuilder _ action: () -> some View) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(way.label).font(.caption).foregroundStyle(.secondary)
                Text(way.value).textSelection(.enabled)
            }
            Spacer()
            action().labelStyle(.iconOnly).quietButton()
        }
        .padding(12)
    }
}
