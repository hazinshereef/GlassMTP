import CoreImage.CIFilterBuiltins
import SwiftUI

/// The picture the phone app scans to link.
enum LinkCode {
    static func text(_ code: String) -> String { "GLASSMTP1:" + code }

    /// One pixel for each square of the code, with the empty border that readers need.
    static func image(_ code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text(code).utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let framed = output.composited(over: CIImage(color: .white).cropped(to: output.extent.insetBy(dx: -3, dy: -3)))
        return CIContext().createCGImage(framed, from: framed.extent)
    }
}

/// Explains what is missing before a page can show anything.
struct CompanionStatus: View {
    let companion: Companion
    let isAllowed: Bool
    let what: String

    var body: some View {
        if !companion.isLinked {
            ContentUnavailableView {
                Label("Link your phone first", systemImage: "wifi")
            } description: { Text("\(what) come over Wi-Fi from the GlassMTP Link app on your phone.") } actions: {
                Button("Link Phone…") { companion.showsLinking = true }.buttonStyle(.glassProminent)
            }
        } else if !companion.isConnected {
            ContentUnavailableView("Looking for your phone", systemImage: "wifi",
                description: Text("Keep both on the same Wi-Fi, or join the phone's hotspot from this Mac. GlassMTP Link must be on in the phone app."))
        } else if !isAllowed {
            ContentUnavailableView("\(what) are off", systemImage: "hand.raised", description: Text("Open GlassMTP Link on your phone and turn on \(what)."))
        }
    }
}

struct NotificationsView: View {
    let model: AppModel
    private var companion: Companion { model.companion }

    var body: some View {
        VStack(spacing: 0) {
            PageHeader(title: "Notifications", subtitle: companion.notifications.isEmpty ? "" : companion.notifications.count.formatted()) {
                if companion.notifications.contains(where: { $0.canDismiss && $0.actions != nil }) {
                    Button("Clear All") { companion.dismissAll() }.quietButton().help("Clear all notifications on the phone too")
                }
                MacNotificationsToggle(title: "Also show as Mac notifications", companion: companion).controlSize(.small)
            }
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(companion.notifications) {
                        NotificationRow(model: model, notification: $0).transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }
                }
                .padding([.horizontal, .bottom], 20)
                .animation(.smooth, value: companion.notifications)
            }
            .overlay {
                if !companion.isConnected || !companion.allowed.notifications {
                    CompanionStatus(companion: companion, isAllowed: companion.allowed.notifications, what: "Notifications")
                } else if companion.notifications.isEmpty {
                    ContentUnavailableView("No notifications", systemImage: "bell")
                }
            }
        }
    }
}

struct NotificationRow: View {
    let model: AppModel
    private var companion: Companion { model.companion }
    let notification: PhoneNotification
    @State private var reply = ""
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Avatar(name: notification.app, size: 36)
            content
        }
        .frame(maxWidth: 720, alignment: .leading)
        .card(padding: 14)
        .overlay { if isHovered { RoundedRectangle(cornerRadius: 18).strokeBorder(.tint.opacity(0.6)) } }
        .contentShape(.rect(cornerRadius: 18))
        .onTapGesture(perform: open)
        .onHover { isHovered = $0 }
        .accessibilityAction(named: "Open on Phone", open)
        .contextMenu {
            Button("Open on Phone", action: open)
            Button("Copy Text") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(notification.text, forType: .string)
            }
        }
        .help("Click to open it in the phone's screen")
    }

    private func open() { model.open(notification.id) }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(notification.app).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(Date(phone: notification.time), format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                if notification.canDismiss, notification.actions != nil {
                    Menu("Snooze", systemImage: "clock") {
                        ForEach([(15, "15 Minutes"), (60, "1 Hour"), (120, "2 Hours"), (1440, "1 Day")], id: \.0) { minutes, title in
                            Button(title) { companion.snooze(notification, minutes: minutes) }
                        }
                    }
                    .labelStyle(.iconOnly).menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .foregroundStyle(.secondary).help("Hide it on the phone and bring it back later")
                }
                if notification.canDismiss {
                    Button("Dismiss on phone", systemImage: "xmark.circle.fill") { companion.dismiss(notification) }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss on the phone too")
                }
            }
            if !notification.title.isEmpty { Text(notification.title).fontWeight(.semibold) }
            Text(notification.text)
            if let actions = notification.actions, !actions.isEmpty {
                HStack { ForEach(Array(actions.enumerated()), id: \.offset) { _, action in Button(action) { companion.press(action, on: notification) }.lineLimit(1) } }
                    .quietButton()
            }
            if notification.canReply {
                HStack {
                    TextField("Reply", text: $reply).textFieldStyle(.roundedBorder).onSubmit(send)
                    Button("Send", action: send).disabled(reply.isEmpty)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func send() { if !reply.isEmpty, companion.reply(reply, to: notification) { reply = "" } }
}

struct MessagesView: View {
    @Bindable var companion: Companion
    @State private var draft = ""
    /// What was typed, and the SIM picked, before picking someone, for the conversation that then opens.
    @State private var carried: (draft: String, sim: Sim.ID?) = ("", nil)
    @State private var pickedSim: Sim.ID?
    @FocusState private var focus: Field?
    @State private var deleting: Deletion?
    /// The messages picked for deletion, or nil when not picking any.
    @State private var picked: Set<TextMessage.ID>?
    /// The conversations picked for deletion, or nil when not picking any.
    @State private var pickedConversations: Set<Conversation.ID>?
    @State private var search = ""
    @State private var unreadOnly = false
    @Environment(\.controlActiveState) private var activity

    private enum Field { case recipient, text }
    private enum Deletion {
        case conversations([Conversation]), messages([TextMessage], in: Conversation)
        var question: String {
            switch self {
            case .conversations(let all) where all.count == 1: "Delete the whole conversation with \(all[0].name.isEmpty ? "Unknown" : all[0].name) from the phone?"
            case .conversations(let all): "Delete \(all.count) whole conversations from the phone?"
            case .messages(let some, _): some.count == 1 ? "Delete this message from the phone?" : "Delete \(some.count) messages from the phone?"
            }
        }
    }
    private var canDelete: Bool { companion.allowed.editMessages == true }
    private let cannotDelete = "Your phone doesn't let GlassMTP delete messages yet"

    /// The open one stays in the list after it was read.
    private var shown: [Conversation] {
        companion.conversations.filter { $0.matches(search) && (!unreadOnly || $0.unread > 0 || $0.id == companion.thread) }
    }
    private var open: Conversation? { companion.conversations.first { $0.id == companion.thread } }
    private var typed: String { companion.composing?.trimmingCharacters(in: .whitespaces) ?? "" }
    /// Empty while only a name has been typed.
    private var recipient: String { companion.composing == nil ? open?.address ?? "" : PhoneNumber.isNumber(typed) ? typed : "" }
    private var sim: Sim? { companion.sim(picked: pickedSim, for: open) }
    /// The contact whose number was picked.
    private var chosen: Contact? { companion.contacts.first { $0.phones.contains { $0.value == typed } } }

    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 0) {
                if let pickedConversations {
                    pickingHeader(pickedConversations)
                    List(shown) { conversation in
                        PickRow(isPicked: pickedConversations.contains(conversation.id)) {
                            self.pickedConversations?.formSymmetricDifference([conversation.id])
                        } content: { row(conversation) }
                    }
                    .scrollContentBackground(.hidden)
                } else {
                    PageHeader(title: "Messages") {
                        Button("Select Conversations", systemImage: "checklist") { (pickedConversations, picked) = ([], nil) }
                            .labelStyle(.iconOnly).quietButton().disabled(!canDelete || companion.conversations.isEmpty)
                            .help(canDelete ? "Select conversations to delete" : cannotDelete)
                        Button("New Message", systemImage: "square.and.pencil") { (companion.composing, draft, pickedSim, companion.thread, focus) = ("", "", nil, nil, .recipient) }
                            .labelStyle(.iconOnly).quietButton().help("New message")
                    }
                    filters
                    List(shown, selection: $companion.thread) { row($0) }
                        .scrollContentBackground(.hidden)
                        .overlay {
                            if shown.isEmpty, !companion.conversations.isEmpty {
                                if search.isEmpty { ContentUnavailableView("You're all caught up", systemImage: "checkmark.message") } else { ContentUnavailableView.search(text: search) }
                            }
                        }
                }
            }
            .panel().frame(width: 300)
            .onChange(of: companion.thread) {
                picked = nil
                if companion.thread != nil { (companion.composing, draft, pickedSim, carried) = (nil, carried.draft, carried.sim, ("", nil)) }
            }
            conversation.panel()
        }
        .padding(12)
        // Only counts as read while the user can be looking at it.
        .task(id: [open?.thread, Int64(open?.unread ?? 0), activity == .key ? 1 : 0]) { if activity == .key { companion.markRead() } }
        .alert(deleting?.question ?? "", isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } }) {
            Button("Delete", role: .destructive) { [deleting] in
                switch deleting {
                case .conversations(let conversations): for conversation in conversations { companion.delete(nil, in: conversation.id) }
                case .messages(let messages, let conversation): for message in messages { companion.delete(message, in: conversation.id) }
                case nil: break
                }
                (picked, pickedConversations) = (nil, nil)
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This can't be undone.") }
        .overlay {
            if !companion.isConnected || !companion.allowed.messages {
                CompanionStatus(companion: companion, isAllowed: companion.allowed.messages, what: "Text messages")
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.ultraThickMaterial)
            }
        }
    }

    private func pickingHeader(_ picked: Set<Conversation.ID>) -> some View {
        // Only what is in the list: others have gone from the phone, or no longer match the search or filter.
        let conversations = shown.filter { picked.contains($0.id) }
        return HStack {
            Button("Cancel") { pickedConversations = nil }.keyboardShortcut(.cancelAction).quietButton()
            Spacer(minLength: 0)
            Text("\(conversations.count) selected").font(.headline).lineLimit(1)
            Spacer(minLength: 0)
            Button("Delete…", role: .destructive) { deleting = .conversations(conversations) }
                .buttonStyle(.glassProminent).tint(.red).disabled(conversations.isEmpty)
        }
        .frame(minHeight: 32).padding(.horizontal, 14).padding(.vertical, 14)
    }

    private var filters: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") { search = "" }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.quaternary.opacity(0.6), in: .capsule)
            .help("Search names, numbers and the newest message of each conversation")
            Picker("Show", selection: $unreadOnly) {
                Text("All").tag(false)
                Text(companion.unread.isEmpty ? "Unread" : "Unread (\(companion.unread.count.formatted()))").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
        }
        .padding(.horizontal, 14).padding(.bottom, 8)
    }

    private func avatar(_ conversation: Conversation, size: CGFloat) -> Avatar {
        Avatar(name: conversation.name, size: size, icon: conversation.isBusiness ? "building.2.fill" : conversation.name.contains(where: \.isLetter) ? nil : "person.fill")
    }

    private func row(_ conversation: Conversation) -> some View {
        HStack(spacing: 10) {
            avatar(conversation, size: 40)
            summary(conversation)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .accessibilityValue(conversation.unread > 0 ? "\(conversation.unread) unread" : "")
        .contextMenu {
            if canDelete { Button("Delete Conversation…", role: .destructive) { deleting = .conversations([conversation]) } }
        }
    }

    private func summary(_ conversation: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(conversation.name.isEmpty ? "Unknown" : conversation.name).fontWeight(conversation.unread > 0 ? .bold : .medium).lineLimit(1)
                Spacer()
                Text(MessageText.short(Date(phone: conversation.time))).font(.caption).foregroundStyle(.secondary).fixedSize()
            }
            HStack {
                Text(conversation.text).font(.callout).foregroundStyle(conversation.unread > 0 ? .primary : .secondary).lineLimit(1)
                Spacer(minLength: 0)
                if conversation.unread > 0 {
                    Text(conversation.unread.formatted()).font(.caption2.bold()).monospacedDigit().foregroundStyle(.white)
                        .padding(.horizontal, 6).frame(minWidth: 18, minHeight: 18).background(.tint, in: .capsule)
                }
            }
        }
    }

    @ViewBuilder private var conversation: some View {
        if companion.composing != nil || open != nil {
            VStack(spacing: 0) {
                if companion.composing != nil {
                    HStack {
                        Text("To:").foregroundStyle(.secondary)
                        TextField(companion.allowed.contacts == true ? "Name or phone number" : "Phone number",
                                  // A field that is closing writes its text once more, which would bring New Message back.
                                  text: Binding { companion.composing ?? "" } set: { if companion.composing != nil { companion.composing = $0 } })
                            .textFieldStyle(.plain).focused($focus, equals: .recipient)
                            .onSubmit {
                                // A typed number is never swapped for a contact whose number only contains it.
                                if let number = PhoneNumber.isNumber(typed) ? typed : Recipient.matching(typed, in: companion.contacts).first?.phone.value,
                                   !typed.isEmpty { pick(number) }
                            }
                        if let chosen { Text(chosen.name).font(.headline).lineLimit(1).fixedSize() }
                    }
                    .font(.title3).padding(.horizontal, 16).frame(minHeight: 40).padding(.vertical, 10)
                    .onAppear { companion.loadContacts(); if typed.isEmpty { focus = .recipient } }
                } else if let open, let picked {
                    pickingControls(open, picked).padding(.horizontal, 14).frame(minHeight: 40).padding(.vertical, 10)
                } else if let open {
                    HStack(spacing: 10) {
                        avatar(open, size: 40)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(open.name.isEmpty ? "Unknown" : open.name).font(.headline).lineLimit(1)
                            if open.name != open.address { Text(open.address).font(.callout).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled) }
                        }
                        Spacer(minLength: 0)
                        if !open.isBusiness {
                            Button("Copy Number", systemImage: "doc.on.doc") { copy(open.address) }.labelStyle(.iconOnly).quietButton().help("Copy the number")
                        }
                        Button("Delete…", systemImage: "trash") { (picked, pickedConversations) = ([], nil) }
                            .labelStyle(.iconOnly).quietButton().disabled(!canDelete)
                            .help(canDelete ? "Delete messages or the whole conversation" : cannotDelete)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                }
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if companion.hasMore { Button("Show Earlier Messages") { companion.loadEarlier() }.buttonStyle(.link) }
                        ForEach(MessageRow.rows(companion.messages)) { row in
                            VStack(spacing: 0) {
                                if row.startsDay {
                                    Text(MessageText.day(row.date)).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                        .padding(.top, 14).padding(.bottom, 10).accessibilityAddTraits(.isHeader)
                                }
                                pickable(row).padding(.bottom, row.endsGroup ? 12 : 3)
                            }
                        }
                    }
                    .padding(16)
                    .animation(.smooth(duration: 0.25), value: companion.messages.last?.id)
                }
                .defaultScrollAnchor(.bottom)
                .overlay(alignment: .topLeading) { if !typed.isEmpty, chosen == nil, focus != .text { suggestions } }
                if let open, companion.stillUnread.contains(open.id) {
                    Text("Still unread on your phone. It can be marked as read from here while its notification is on the phone and Notifications are on in GlassMTP Link.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 12)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    if companion.sims.count > 1 {
                        simChooser
                        Divider().frame(height: 18).padding(.vertical, 4)
                    }
                    TextField("Text message", text: $draft, axis: .vertical).lineLimit(1...6).textFieldStyle(.plain).padding(.vertical, 5).focused($focus, equals: .text).onSubmit(send)
                    Button("Send", systemImage: "arrow.up.circle.fill", action: send)
                        .labelStyle(.iconOnly).font(.system(size: 26)).buttonStyle(.plain).foregroundStyle(recipient.isEmpty || draft.isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
                        .disabled(recipient.isEmpty || draft.isEmpty).help("Send as a text message from your phone")
                }
                .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 5)
                .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 20))
                .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(focus == .text ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary)) }
                .padding(12)
            }
        } else {
            ContentUnavailableView("No conversation selected", systemImage: "message",
                description: Text("Text messages (SMS) appear here. Picture messages and RCS chats stay on the phone, but show up in Notifications."))
        }
    }

    /// Part of the writing bar, so without a button shape of its own.
    private var simChooser: some View {
        let hasService = sim?.hasService != false
        // Two SIMs of the same carrier may have the same name.
        let isUnique = companion.sims.count { $0.label == sim?.label } == 1
        return Menu {
            Picker("Send from", selection: Binding { sim?.id } set: { pickedSim = $0 }) {
                ForEach(companion.sims) { Text("\($0.title) · \($0.hasService ? $0.label : "No service")").tag(Optional($0.id)) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: hasService ? "simcard.fill" : "exclamationmark.triangle.fill").foregroundStyle(hasService ? AnyShapeStyle(.tint) : AnyShapeStyle(.orange))
                Text(sim.map { isUnique && !$0.label.isEmpty ? $0.label : $0.title } ?? "SIM").fontWeight(.medium).lineLimit(1).frame(maxWidth: 110)
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            .fixedSize().frame(height: 26).contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(sim.map { "Sends from \($0.title) · \($0.status). Click to change." } ?? "The SIM that sends this message")
        .accessibilityLabel("Send from").accessibilityValue(sim.map { "\($0.title), \($0.status)" } ?? "")
    }

    /// A small dropdown under the recipient field. Not a List, which would take the focus from the field.
    @ViewBuilder private var suggestions: some View {
        let found = Recipient.matching(typed, in: companion.contacts), rowHeight = 46.0
        if !found.isEmpty {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(found) { recipient in
                        Button { pick(recipient.phone.value) } label: {
                            HStack(spacing: 10) {
                                Avatar(name: recipient.contact.name)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(recipient.contact.name).lineLimit(1)
                                    Text("\(recipient.phone.label) \(recipient.phone.value)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).frame(height: rowHeight).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: 340).frame(height: rowHeight * min(Double(found.count), 5))
            .background(.regularMaterial, in: .rect(cornerRadius: 12)).clipShape(.rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.separator) }
            .shadow(radius: 8, y: 4)
            .padding(.horizontal, 12).padding(.top, 4)
        }
    }

    /// Opens the conversation with this number if there is one.
    private func pick(_ number: String) {
        companion.compose(to: number)
        if companion.thread != nil { carried = (draft, pickedSim) }
        focus = .text
    }

    private func pickingControls(_ open: Conversation, _ picked: Set<TextMessage.ID>) -> some View {
        // Without messages that have gone from the phone in the meantime.
        let messages = companion.messages.filter { picked.contains($0.id) }
        return HStack {
            Button("Cancel") { self.picked = nil }.keyboardShortcut(.cancelAction).quietButton()
            Spacer()
            Text(messages.isEmpty ? "Select messages" : "\(messages.count) selected").font(.headline).lineLimit(1)
            Spacer()
            Button("Delete All…", role: .destructive) { deleting = .conversations([open]) }.quietButton()
                .help("Delete the whole conversation, including earlier messages that aren't shown")
            Button("Delete Selected…", role: .destructive) { deleting = .messages(messages, in: open) }
                .buttonStyle(.glassProminent).tint(.red).disabled(messages.isEmpty)
        }
    }

    @ViewBuilder private func pickable(_ row: MessageRow) -> some View {
        if let picked {
            PickRow(isPicked: picked.contains(row.id)) { self.picked?.formSymmetricDifference([row.id]) } content: { bubble(row) }
        } else { bubble(row) }
    }

    private func bubble(_ row: MessageRow) -> some View {
        let message = row.message
        return VStack(alignment: message.mine ? .trailing : .leading, spacing: 4) {
            Text(MessageText.linked(message.text)).textSelection(.enabled).padding(.horizontal, 13).padding(.vertical, 8)
                .tint(message.mine ? .white : nil)
                .foregroundStyle(message.mine ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(message.mine ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), in: .rect(cornerRadius: 18))
                .help(row.date.formatted(date: .complete, time: .shortened))
                .accessibilityLabel("\(message.mine ? "You" : open?.name ?? ""): \(message.text)")
            if !message.mine, let code = MessageText.code(in: message.text) { CodeButton(code: code) }
            if message.failed || row.endsGroup {
                Text(message.failed ? "Not sent" : row.date.formatted(date: .omitted, time: .shortened))
                    .font(.caption2).foregroundStyle(message.failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).padding(.horizontal, 6)
            }
        }
        .frame(maxWidth: 460, alignment: message.mine ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: message.mine ? .trailing : .leading)
        .contextMenu {
            Button("Copy") { copy(message.text) }
            if canDelete, let open { Button("Delete…", role: .destructive) { deleting = .messages([message], in: open) } }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func send() {
        guard !recipient.isEmpty, !draft.isEmpty else { return }
        guard companion.send(draft, to: recipient, from: sim) else {
            companion.problem = "Your phone isn't connected, so the message wasn't sent."
            return
        }
        draft = ""
        // The new conversation appears in the list once the phone has saved it.
        companion.composing = nil
    }
}

/// A row with a checkmark, where a click anywhere picks it.
private struct PickRow<Content: View>: View {
    let isPicked: Bool, toggle: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        Button(action: toggle) {
            HStack {
                Image(systemName: isPicked ? "checkmark.circle.fill" : "circle").font(.title3)
                    .foregroundStyle(isPicked ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                content.allowsHitTesting(false)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}

/// Setting up the phone app, once.
struct LinkView: View {
    let model: AppModel
    var onLinked: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var error: String?
    @State private var isLinking = false
    @State private var types = false
    @State private var shown: Companion.ShownCode?
    /// Counts up for each set of codes the user asks for.
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Link your phone over Wi-Fi").font(.title2.bold())
            step(1, "Put the phone app on your phone") {
                PhoneAppInstaller(model: model)
                DisclosureGroup("Without USB debugging") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Connect the cable and copy it over. Then open My Files on the phone, go to Download and tap GlassMTP-Link.apk to install it.")
                        HStack {
                            Button("Copy App to Phone") { model.copyPhoneApp(); dismiss() }.disabled(model.info == nil)
                            Button("Show in Finder") { if let app = PhoneApp.file { NSWorkspace.shared.activateFileViewerSelecting([app]) } }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.callout)
            }
            step(2, "Open GlassMTP Link on the phone") {
                Text("Turn on what this Mac may use. Put both on the same Wi-Fi, or join the phone's hotspot from this Mac. Then tap Scan the code on my Mac.")
            }
            step(3, types ? "Enter the code from the phone" : "Scan this code with GlassMTP Link") {
                if !types {
                    if let shown, let image = LinkCode.image(shown.text) {
                        Image(decorative: image, scale: 1).interpolation(.none).resizable().frame(width: 200, height: 200)
                            .clipShape(.rect(cornerRadius: 12))
                            .accessibilityElement().accessibilityLabel("QR code to scan with GlassMTP Link on your phone")
                        Text("This code changes in \(Text(timerInterval: Date.now...max(.now, shown.ends), countsDown: true).monospacedDigit()). The window closes once your phone is linked.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 10) {
                            Label("Code expired", systemImage: "clock.badge.xmark").foregroundStyle(.secondary)
                            Button("Show New Code") { attempt += 1 }.buttonStyle(.glassProminent)
                        }
                        .frame(width: 200, height: 200).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                    }
                    Button("Type a Code Instead") { types = true }.buttonStyle(.link)
                } else {
                    Text("On the phone, tap Type a code instead.")
                    TextField("XXXX XXXX XXXX XXXX", text: $code).textFieldStyle(.roundedBorder).font(.body.monospaced())
                        .frame(width: 240).onSubmit(link)
                    Button("Show the QR Code") { types = false }.buttonStyle(.link)
                }
            }
            if let error { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("Everything between the two is encrypted and stays on your own network.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if isLinking { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if types { Button("Link", action: link).buttonStyle(.glassProminent).disabled(code.isEmpty || isLinking) }
            }
        }
        .padding(24)
        .frame(width: 540)
        .task(id: types ? -1 : attempt) {
            guard !types else { return }
            error = nil
            do {
                if try await model.companion.waitForScan(show: { shown = $0 }) { onLinked(); dismiss() }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    private func step(_ number: Int, _ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)").font(.headline).frame(width: 26, height: 26).background(.tint.opacity(0.2), in: .circle).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                content()
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func link() {
        guard !isLinking else { return }
        (isLinking, error) = (true, nil)
        Task {
            do {
                try await model.companion.pair(code)
                onLinked()
                dismiss()
            } catch { self.error = error.localizedDescription }
            isLinking = false
        }
    }
}
