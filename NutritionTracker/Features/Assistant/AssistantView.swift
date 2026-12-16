import SwiftUI
import SwiftData
import PhotosUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Assistant chat, one of the five destinations in the floating tab bar
/// (spec section 29A).
struct AssistantView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(AppRouter.self) private var router
    /// The message box, so a suggestion like "Log my lunch" can open the
    /// keyboard with the sentence started.
    @FocusState private var isComposerFocused: Bool

    @State private var viewModel: AssistantViewModel?
    @State private var photoSelections: [PhotosPickerItem] = []
    @State private var viewingPhoto: ViewedPhoto?
    @State private var isShowingPhotoPicker = false
    @State private var isShowingCamera = false
    @State private var isShowingFileImporter = false
    @State private var cameraProblem: String?
    @State private var attachmentProblem: String?
    @State private var isShowingHistory = false
    @State private var copiedMessageID: UUID?
    @State private var copyFeedbackTask: Task<Void, Never>?
    // Chat scrolling: whether the end of the chat is on screen, and whether
    // new content should keep it there (off once the user scrolls away).
    @State private var isAtBottom = true
    @State private var isFollowingBottom = true
    // Bumped to ask the scroll view to jump to the end.
    @State private var jumpRequest = 0

    var body: some View {
        NavigationStack {
            Group {
                if let viewModel {
                    content(viewModel: viewModel)
                } else {
                    ProgressView()
                }
            }
            // The title and buttons are drawn in the page, like every tab.
            .toolbar(.hidden, for: .navigationBar)
            .keyboardDismissControls()
            .fullScreenCover(item: $viewingPhoto) { photo in
                PhotoViewer(images: photo.images, startIndex: photo.index,
                            onDismiss: closePhotoViewer)
            }
            .alert("Camera unavailable", isPresented: Binding(
                get: { cameraProblem != nil },
                set: { if !$0 { cameraProblem = nil } })) {
                // Denied is fixable: take them straight to this app's
                // settings rather than leave them to find it.
                if CameraPermission.current() == .denied {
                    Button("Open Settings") {
                        cameraProblem = nil
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    Button("Not Now", role: .cancel) { cameraProblem = nil }
                } else {
                    Button("OK", role: .cancel) { cameraProblem = nil }
                }
            } message: {
                Text(cameraProblem ?? "")
            }
            .alert("Can't attach that", isPresented: Binding(
                get: { attachmentProblem != nil },
                set: { if !$0 { attachmentProblem = nil } })) {
                Button("OK", role: .cancel) { attachmentProblem = nil }
            } message: {
                Text(attachmentProblem ?? "")
            }
            .sheet(isPresented: $isShowingHistory) {
                ChatHistoryView(currentID: viewModel?.conversationID) { conversation in
                    viewModel?.open(conversation)
                }
            }
        }
        .onAppear {
            if viewModel == nil {
                viewModel = AssistantViewModel.make(context: context)
            }
            viewModel?.reduceMotion = reduceMotion
            handleRequest()
        }
        .onChange(of: reduceMotion) { _, newValue in
            viewModel?.reduceMotion = newValue
        }
        .onChange(of: router.assistantRequest) { _, _ in handleRequest() }
        // Leaving the app mid-chat still keeps it in history.
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { viewModel?.persist() }
        }
    }

    /// Add Meal's Photo and Describe buttons land here.
    private func handleRequest() {
        guard let request = router.assistantRequest, let viewModel else { return }
        router.assistantRequest = nil
        switch request {
        case .photo:
            openCamera()
        case .describe:
            if viewModel.composerText.isEmpty { viewModel.composerText = "I had " }
            isComposerFocused = true
        }
    }

    @ViewBuilder
    /// Title and chat buttons, pinned above the conversation.
    private func header(viewModel: AssistantViewModel) -> some View {
        PageHeader(title: "Assistant") {
            AppGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    GlassIconButton(systemImage: "clock.arrow.circlepath", label: "Past chats") {
                        isShowingHistory = true
                    }
                    GlassIconButton(systemImage: "square.and.pencil", label: "New chat") {
                        withAnimation(.snappy) { viewModel.startNewConversation() }
                    }
                    .disabled(viewModel.messages.isEmpty)
                    .opacity(viewModel.messages.isEmpty ? 0.35 : 1)
                }
            }
        }
        .padding(.horizontal, AppTheme.cardPadding + 4)
        .padding(.top, AppTheme.pageSpacing)
        .padding(.bottom, 8)
    }

    private func content(viewModel: AssistantViewModel) -> some View {
        VStack(spacing: 0) {
            header(viewModel: viewModel)
            if viewModel.isAvailable {
                if viewModel.messages.isEmpty && !viewModel.isSending {
                    emptyChat(viewModel: viewModel)
                } else {
                    transcript(viewModel: viewModel)
                }
                composer(viewModel: viewModel)
            } else {
                // Nothing for the user to set up: just say it isn't available.
                VStack {
                    Spacer()
                    EmptyStateView(
                        title: "Assistant not available",
                        message: "The assistant isn't available in this version of the "
                            + "app. Everything else works as normal.",
                        systemImage: "sparkles")
                    Spacer()
                }
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
    }

    @ViewBuilder
    private func transcript(viewModel: AssistantViewModel) -> some View {
        Group {
            if #available(iOS 18, *) {
                FollowingScrollView(isAtBottom: $isAtBottom,
                                    isFollowing: $isFollowingBottom,
                                    jumpRequest: jumpRequest) {
                    transcriptRows(viewModel: viewModel)
                }
            } else {
                legacyTranscript(viewModel: viewModel)
            }
        }
        // A fresh scroll view per chat, laid out from the bottom up. Jumping
        // an existing one to the end of a newly opened chat went by estimated
        // row heights and overshot, leaving a gap until the next scroll.
        .id(viewModel.conversationID)
        // Sending always jumps to the bottom and starts following again.
        .onChange(of: viewModel.messages.count) { oldCount, newCount in
            if newCount > oldCount, case .user? = viewModel.messages.last?.kind {
                jumpToBottom()
            }
        }
        .onChange(of: viewModel.conversationID) { _, _ in
            isFollowingBottom = true
            isAtBottom = true
        }
        .overlay(alignment: .bottom) {
            if !isAtBottom && !viewModel.messages.isEmpty {
                Button {
                    // Used mid-typing too: jumping down mustn't close the keyboard.
                    KeyboardDismissal.keepOpen()
                    jumpToBottom()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.ink)
                        .frame(width: 38, height: 38)
                        .appGlass(in: Circle(), interactive: true)
                        .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Scroll to the latest message")
                .padding(.bottom, 10)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: isAtBottom)
    }

    /// The messages, then "Thinking…", then an end-of-chat marker.
    private func transcriptRows(viewModel: AssistantViewModel) -> some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(viewModel.messages) { message in
                messageRow(message: message, viewModel: viewModel)
                    .id(message.id)
            }

            if viewModel.isSending {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Thinking\u{2026}")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            // Only used on iOS 17, which has no scroll geometry: its
            // visibility stands in for "at the bottom", and it's the jump target.
            Color.clear
                .frame(height: 1)
                .id(Self.bottomID)
                .onAppear { legacyAnchorVisible(true) }
                .onDisappear { legacyAnchorVisible(false) }
        }
        .padding(.horizontal, AppTheme.cardPadding)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Scrolls to the end and keeps following new content.
    private func jumpToBottom() {
        isFollowingBottom = true
        jumpRequest += 1
    }

    private static let bottomID = "transcript-bottom"

    // MARK: iOS 17 scrolling

    private func legacyTranscript(viewModel: AssistantViewModel) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                transcriptRows(viewModel: viewModel)
            }
            .defaultScrollAnchor(.bottom)   // a newly opened chat starts at its end
            .modifier(UserScrollDetector(
                onScrollStart: { isFollowingBottom = false },
                onScrollEnd: { if isAtBottom { isFollowingBottom = true } }))
            .onChange(of: jumpRequest) { _, _ in legacyScroll(proxy, animated: true) }
            .onChange(of: viewModel.isSending) { _, _ in legacyFollow(proxy) }
            .onChange(of: viewModel.revealedLength) { _, _ in legacyFollow(proxy) }
            .onChange(of: viewModel.messages.count) { _, _ in legacyFollow(proxy) }
        }
    }

    private func legacyAnchorVisible(_ visible: Bool) {
        if #unavailable(iOS 18) {
            if visible != isAtBottom { isAtBottom = visible }
        }
    }

    /// Follows growing content - but only once it has pushed the end off
    /// screen, so a short chat never jumps.
    private func legacyFollow(_ proxy: ScrollViewProxy) {
        guard isFollowingBottom, !isAtBottom else { return }
        legacyScroll(proxy, animated: false)
    }

    private func legacyScroll(_ proxy: ScrollViewProxy, animated: Bool) {
        // Wait a beat so the new row has been laid out before scrolling to it.
        DispatchQueue.main.async {
            if animated {
                withAnimation(.snappy) { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
            } else {
                proxy.scrollTo(Self.bottomID, anchor: .bottom)
            }
        }
    }

    /// A new chat: greeting and suggestions for this time of day.
    ///
    /// Scrolls, and shrinks to what the composer leaves, so a tall composer
    /// (photos plus several lines of text) with the keyboard up is never
    /// pushed down behind the keyboard by this screen's minimum height.
    private func emptyChat(viewModel: AssistantViewModel) -> some View {
        GeometryReader { geometry in
            ScrollView {
                emptyChatContent(viewModel: viewModel)
                    .frame(minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func emptyChatContent(viewModel: AssistantViewModel) -> some View {
        EmptyChatView(
            onAsk: { question in
                viewModel.composerText = question
                Task { await viewModel.send() }
            },
            onDraft: { start in
                viewModel.composerText = start
                isComposerFocused = true
            },
            onMenuPhoto: { fromCamera in
                viewModel.composerText = "What should I order from this menu to fit my ranges?"
                if fromCamera { openCamera() } else { isShowingPhotoPicker = true }
            })
    }

    @ViewBuilder
    private func messageRow(message: AssistantChatMessage,
                            viewModel: AssistantViewModel) -> some View {
        switch message.kind {
        case .user(let text, let images):
            // Photos above the text bubble, both right-aligned, like Claude and
            // ChatGPT. Tapping a photo opens it full screen.
            VStack(alignment: .trailing, spacing: 6) {
                if !images.isEmpty {
                    SentPhotos(images: images) { index in
                        openPhotoViewer(images: images, index: index)
                    }
                }
                if !text.isEmpty {
                    Text(text)
                        .font(.body)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(AppTheme.accentFill, in: UnevenRoundedRectangle(
                            topLeadingRadius: 22, bottomLeadingRadius: 22,
                            bottomTrailingRadius: 6, topTrailingRadius: 22,
                            style: .continuous))
                        .foregroundStyle(AppTheme.onAccent)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .contextMenu {
                            Button("Copy", systemImage: "doc.on.doc") {
                                copyMessage(text, id: message.id)
                            }
                        }

                    copyButton(text: text, id: message.id)
                }
            }
            .padding(.leading, 40)
            .frame(maxWidth: .infinity, alignment: .trailing)

        case .userFiles(let names):
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(names.indices, id: \.self) { index in
                    FileChip(name: names[index], isLoading: false)
                        .frame(width: 180, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .padding(.leading, 40)
            .frame(maxWidth: .infinity, alignment: .trailing)

        case .assistant(let text):
            VStack(alignment: .leading, spacing: 4) {
                MarkdownText(viewModel.displayedText(text, for: message.id))
                    .font(.body)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AppTheme.cardBackground, in: UnevenRoundedRectangle(
                        topLeadingRadius: 22, bottomLeadingRadius: 6,
                        bottomTrailingRadius: 22, topTrailingRadius: 22,
                        style: .continuous))
                    .overlay(UnevenRoundedRectangle(
                        topLeadingRadius: 22, bottomLeadingRadius: 6,
                        bottomTrailingRadius: 22, topTrailingRadius: 22,
                        style: .continuous)
                        .stroke(AppTheme.cardBorder, lineWidth: 1))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .contextMenu {
                        Button("Copy", systemImage: "doc.on.doc") {
                            copyMessage(text, id: message.id)
                        }
                    }

                if viewModel.revealingMessageID != message.id {
                    copyButton(text: text, id: message.id)
                }
            }

        case .proposal(let write):
            // Only render as actionable while it is still the pending one.
            AssistantConfirmationCard(
                write: write,
                isActive: viewModel.pendingWrites.contains { $0.id == write.id },
                isReplaced: viewModel.replacedWriteIDs.contains(write.id),
                onConfirm: { Task { await viewModel.confirm(write) } },
                onDecline: { Task { await viewModel.decline(write) } })

        case .proposalResolved(let summary, let confirmed):
            HStack(spacing: 6) {
                Image(systemName: confirmed ? "checkmark.circle.fill" : "xmark.circle")
                    .foregroundStyle(confirmed ? AppTheme.within : .secondary)
                    .accessibilityHidden(true)
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

        case .toolActivity(let label):
            HStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.caption2)
                    .accessibilityHidden(true)
                Text(label)
                    .font(.caption)
            }
            .foregroundStyle(.secondary)

        case .error(let message):
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(AppTheme.over)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AppTheme.over.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func copyButton(text: String, id: UUID) -> some View {
        let isCopied = copiedMessageID == id
        return Button {
            copyMessage(text, id: id)
        } label: {
            Label(isCopied ? "Copied" : "Copy",
                  systemImage: isCopied ? "checkmark" : "doc.on.doc")
                .font(.caption.weight(.medium))
                .foregroundStyle(isCopied ? AppTheme.within : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isCopied ? "Copied message" : "Copy message")
    }

    private func copyMessage(_ text: String, id: UUID) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
        Haptics.selection()
        copiedMessageID = id
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            if copiedMessageID == id { copiedMessageID = nil }
        }
    }

    /// One rounded box holding the attached photos and the text, with attach
    /// on the left and send on the right - the layout Claude and ChatGPT use.
    private func composer(viewModel: AssistantViewModel) -> some View {
        @Bindable var bindable = viewModel
        return VStack(spacing: 8) {
            if !viewModel.pendingWrites.isEmpty {
                HStack(spacing: 8) {
                    Text(viewModel.pendingWrites.count > 1
                         ? "Confirm the cards above, or tell the assistant what to change."
                         : "Confirm the card above, or tell the assistant what to change.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    // One tap for a meal split into several dishes.
                    let together = viewModel.confirmableTogether.count
                    if together > 1 {
                        Button("Add all \(together)") {
                            Task { await viewModel.confirmAllAdditions() }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                // Attach: take a photo with the camera, or pick photos or files.
                Menu {
                    Button("Take Photo", systemImage: "camera") { openCamera() }
                    Button("Choose Photos", systemImage: "photo.on.rectangle") {
                        isShowingPhotoPicker = true
                    }
                    Button("Choose File", systemImage: "doc") {
                        isShowingFileImporter = true
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                        .frame(width: 38, height: 38)
                        .background(AppTheme.subtleFill, in: Circle())
                }
                .disabled(!viewModel.canAttachMore)
                .padding(.bottom, 3)
                .accessibilityLabel("Attach photos or files")
                .accessibilityHint(viewModel.canAttachMore
                                   ? "Take a photo, or choose photos or a file"
                                   : "Up to \(AssistantViewModel.maxAttachments) attachments")

                VStack(alignment: .leading, spacing: 8) {
                    if !viewModel.attachments.isEmpty {
                        attachmentStrip(viewModel: viewModel)
                        if viewModel.attachments.contains(where: { $0.fileName == nil }) {
                            // A photo from straight above can't show how tall
                            // the food is; an angled one with the fist can.
                            Label("Best portions: shoot at an angle, fist beside the plate",
                                  systemImage: "hand.raised.fingers.spread")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    TextField(placeholder(for: viewModel),
                              text: $bindable.composerText,
                              axis: .vertical)
                        .lineLimit(1...5)
                        .focused($isComposerFocused)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppTheme.cardBackground,
                            in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(AppTheme.subtleFill, lineWidth: 1))

                // Only there when there's something to send and the assistant
                // is free; otherwise the text box takes the whole width.
                if viewModel.canSend {
                    Button {
                        dismissKeyboard()
                        Task { await viewModel.send() }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.largeTitle)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .padding(.bottom, 2)
                    .accessibilityLabel("Send")
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: viewModel.canSend)
        }
        .padding(.horizontal, AppTheme.cardPadding)
        .padding(.vertical, 10)
        .background(AppTheme.background)
        .photosPicker(isPresented: $isShowingPhotoPicker,
                      selection: $photoSelections,
                      maxSelectionCount: max(1, viewModel.remainingAttachmentSlots),
                      matching: .images)
        .onChange(of: photoSelections) { _, items in
            guard !items.isEmpty else { return }
            for item in items { attach(item, to: viewModel) }
            photoSelections = []
        }
        .fileImporter(isPresented: $isShowingFileImporter,
                      allowedContentTypes: [.pdf, .plainText, .commaSeparatedText, .json],
                      allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            for url in urls { attach(fileAt: url, to: viewModel) }
        }
        #if canImport(UIKit)
        .fullScreenCover(isPresented: $isShowingCamera) {
            CameraPicker(onImage: { image in
                isShowingCamera = false
                attach(image, to: viewModel)
            }, onCancel: {
                isShowingCamera = false
            })
            .ignoresSafeArea()
        }
        #endif
    }

    /// Thumbnails above the text, each with an x. One still loading shows a
    /// spinner in its place, as Claude does while an image uploads.
    /// Opens the photos waiting to be sent in the viewer, at the one tapped.
    /// Photos still loading are skipped.
    private func preview(_ attachment: ComposerAttachment, in viewModel: AssistantViewModel) {
        let loaded = viewModel.attachments.filter { $0.data != nil && $0.fileName == nil }
        guard let index = loaded.firstIndex(where: { $0.id == attachment.id }) else { return }
        KeyboardDismissal.keepOpen()
        openPhotoViewer(images: loaded.compactMap(\.data), index: index)
    }

    private func openPhotoViewer(images: [Data], index: Int) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            viewingPhoto = ViewedPhoto(images: images, index: index)
        }
    }

    private func closePhotoViewer() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            viewingPhoto = nil
        }
    }

    private func attachmentStrip(viewModel: AssistantViewModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(viewModel.attachments) { attachment in
                    ZStack(alignment: .topTrailing) {
                        Group {
                            if let name = attachment.fileName {
                                FileChip(name: name, isLoading: attachment.data == nil)
                            } else if let data = attachment.data {
                                ZStack(alignment: .bottom) {
                                    AttachmentImage(data: data)
                                    if let capturedAt = attachment.capturedAt {
                                        Text(Self.photoTimestampBadge(capturedAt))
                                            .font(.system(size: 9, weight: .semibold, design: .rounded))
                                            .monospacedDigit()
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 2)
                                            .frame(maxWidth: .infinity)
                                            .background(Color.black.opacity(0.62))
                                            .accessibilityLabel("Taken \(ChatHistoryView.lastMessageLabel(capturedAt))")
                                    }
                                }
                            } else {
                                ZStack {
                                    AppTheme.subtleFill
                                    ProgressView()
                                }
                                .accessibilityLabel("Loading photo")
                            }
                        }
                        .frame(width: attachment.fileName == nil ? 64 : 140, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        // Tap a photo to look at it full size before sending.
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .onTapGesture {
                            if attachment.fileName == nil { preview(attachment, in: viewModel) }
                        }
                        .accessibilityAddTraits(attachment.fileName == nil ? .isButton : [])
                        .accessibilityHint(attachment.fileName == nil ? "Shows the photo full size" : "")

                        Button {
                            withAnimation(.snappy) { viewModel.removeAttachment(id: attachment.id) }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 20))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(AppTheme.onAccent, AppTheme.accentFill)
                                // 44 pt to tap; the glyph stays where it was.
                                .padding(12)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .offset(x: 19, y: -19)
                        .accessibilityLabel(attachment.fileName == nil ? "Remove photo" : "Remove file")
                    }
                    .transition(.scale.combined(with: .opacity))
                }
            }
            // Room for the x buttons, which sit just outside each thumbnail.
            .padding(.top, 8)
            .padding(.trailing, 8)
        }
        .animation(.snappy, value: viewModel.attachments)
    }

    /// Short caption on a thumbnail: "12:45 PM" for today, "14 Dec" for earlier days.
    private static func photoTimestampBadge(_ date: Date, now: Date = .now,
                                            calendar: Calendar = .autoupdatingCurrent) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return AppFormatters.shortDay.string(from: date)
    }

    private func placeholder(for viewModel: AssistantViewModel) -> String {
        let attachments = viewModel.attachments
        if attachments.isEmpty { return "Ask anything about your nutrition" }
        let hasFile = attachments.contains { $0.fileName != nil }
        let hasPhoto = attachments.contains { $0.fileName == nil }
        let noun = hasFile && hasPhoto ? "attachments" : hasFile ? "file" : "photo"
        return attachments.count == 1 ? "Ask about this \(noun)"
            : "Ask about these \(noun)\(noun.hasSuffix("s") ? "" : "s")"
    }

    // MARK: Attaching

    #if canImport(UIKit)
    /// Opens the camera, or explains why it can't (spec section 34).
    private func openCamera() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            cameraProblem = "This device doesn't have a camera available. You can pick a photo from your library instead."
            return
        }
        if let explanation = CameraPermission.current().explanation {
            cameraProblem = explanation
        } else {
            isShowingCamera = true
        }
    }

    private func attach(_ image: UIImage, to viewModel: AssistantViewModel) {
        guard let id = viewModel.beginAttachment() else { return }
        let capturedAt = Date.now
        Task {
            let data = await Self.downsized(image)
            viewModel.finishAttachment(id: id, data: data, capturedAt: capturedAt)
        }
    }

    /// Resized off the main thread so the composer stays responsive; a 12MP
    /// photo is never sent whole.
    private static func downsized(_ image: UIImage) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            ImagePreparer.assistantJPEG(from: image)
        }.value
    }

    /// Extracts EXIF capture time from raw library bytes before single-pass
    /// ImageIO downsampling strips metadata.
    private static func preparedPhoto(from data: Data) async -> (data: Data?, capturedAt: Date?) {
        await Task.detached(priority: .userInitiated) {
            let capturedAt = ImageMetadata.captureDate(from: data)
            let resized = ImagePreparer.assistantJPEG(from: data)
            return (resized, capturedAt)
        }.value
    }
    #else
    private func openCamera() {}
    #endif

    /// Reads a PDF or text file picked in Files. Over-size or unreadable files
    /// are refused with a reason; the cap on attachments is shared with photos.
    private func attach(fileAt url: URL, to viewModel: AssistantViewModel) {
        let name = url.lastPathComponent
        guard AssistantViewModel.fileExtensions.contains(url.pathExtension.lowercased()) else {
            attachmentProblem = "\(name) isn't a PDF or text file."
            return
        }
        guard let id = viewModel.beginAttachment(fileName: name) else {
            attachmentProblem = "You can attach up to \(AssistantViewModel.maxAttachments) photos and files to one message."
            return
        }
        Task {
            let data = await Task.detached(priority: .userInitiated) { () -> Data? in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try? Data(contentsOf: url)
            }.value
            if let data, data.count > AssistantViewModel.maxFileBytes {
                attachmentProblem = "\(name) is larger than 10 MB."
                viewModel.finishAttachment(id: id, data: nil)
            } else {
                if data == nil { attachmentProblem = "Couldn't read \(name)." }
                viewModel.finishAttachment(id: id, data: data)
            }
        }
    }

    private func attach(_ item: PhotosPickerItem, to viewModel: AssistantViewModel) {
        guard let id = viewModel.beginAttachment() else { return }
        Task {
            var result: Data?
            var capturedAt: Date?
            if let data = try? await item.loadTransferable(type: Data.self) {
                #if canImport(UIKit)
                let prepared = await Self.preparedPhoto(from: data)
                result = prepared.data
                capturedAt = prepared.capturedAt
                #else
                capturedAt = ImageMetadata.captureDate(from: data)
                result = data
                #endif
            }
            viewModel.finishAttachment(id: id, data: result, capturedAt: capturedAt)
        }
    }
}

/// The confirmation card. No assistant write reaches the database without the
/// user tapping through this (spec section 29A).
struct AssistantConfirmationCard: View {
    let write: PendingAssistantWrite
    let isActive: Bool
    /// Closed because the user asked for changes and a new card replaced it.
    var isReplaced: Bool = false
    let onConfirm: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: write.isDestructive ? "trash" : "plus.circle")
                    .foregroundStyle(write.isDestructive ? AppTheme.destructiveText : .secondary)
                    .accessibilityHidden(true)
                Text(write.confirmationTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            detail

            if isActive {
                VStack(spacing: 4) {
                    if write.isDestructive {
                        Button(role: .destructive, action: onConfirm) {
                            Label(write.confirmButtonTitle, systemImage: "trash")
                        }
                        .buttonStyle(.appDestructive)
                    } else {
                        Button(write.confirmButtonTitle, action: onConfirm)
                            .buttonStyle(.appPrimary)
                    }
                    Button(action: onDecline) {
                        Text("Cancel")
                            .font(.system(.body, design: .rounded).weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: AppTheme.minimumTapTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 4)
            } else if isReplaced {
                Label("Replaced by the updated card below", systemImage: "arrow.down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .appCard()
        // A replaced card fades back so the current one stands out.
        .opacity(isReplaced ? 0.55 : 1)
        .overlay(
            RoundedRectangle(cornerRadius: AppTheme.cornerRadius, style: .continuous)
                .stroke(isActive ? AppTheme.accent.opacity(0.4) : Color.clear, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var detail: some View {
        switch write.action {
        case .add(let draft):
            draftSummary(draft)

        case .edit(_, let draft, let originalName):
            VStack(alignment: .leading, spacing: 6) {
                if originalName != draft.name {
                    Text("Was: \(originalName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                draftSummary(draft)
            }

        case .delete(_, let name, let calories):
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.subheadline.weight(.medium))
                Text("\(AppFormatters.amount(calories)) kcal will be removed from your log.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .profile(let update):
            changeList(update.lines, reason: update.reason,
                       footnote: "Your daily ranges are recalculated from the new profile; "
                           + "ranges you set by hand stay as they are.")

        case .ranges(let update):
            changeList(update.changes.map { change in
                let name = Nutrient(rawValue: change.nutrient)?.displayName ?? change.nutrient
                let unit = change.nutrient == Nutrient.calories.rawValue ? "kcal" : "g"
                return "\(name) \(AppFormatters.range(change.old)) -> "
                    + "\(AppFormatters.range(change.new)) \(unit)"
            }, reason: update.reason,
                       footnote: "Kept as set, even when your profile changes later.")

        case .healthNotes(let update):
            VStack(alignment: .leading, spacing: 10) {
                if let reason = update.reason, !reason.isEmpty {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(update.notes) { note in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(note.condition)
                            .font(.system(.subheadline, design: .rounded).weight(.bold))
                        if !note.details.isEmpty {
                            Text(note.details)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(note.guidance, id: \.self) { rule in
                            Label(rule, systemImage: "checkmark.circle")
                                .font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Text("Stays on this iPhone and goes to the assistant with each message. "
                     + "Not medical advice - follow your doctor's.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The lines of a profile or range change, each on its own row.
    private func changeList(_ lines: [String], reason: String?, footnote: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let reason, !reason.isEmpty {
                Text(reason).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .monospacedDigit()
            }
            Text(footnote)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func draftSummary(_ draft: FoodEntryDraft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            // Name and amount on the left, calories on the right.
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(draft.name)
                        .font(.system(.body, design: .rounded).weight(.bold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(draftAmountSubtitle(draft))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 4)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(AppFormatters.amount(draft.total.calories))
                        .font(.system(.title3, design: .rounded).weight(.heavy))
                        .monospacedDigit()
                    Text("kcal")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            // Logged for another time, e.g. a shake "before midnight" after
            // midnight: shown so a wrong day is caught before saving.
            if abs(draft.consumedAt.timeIntervalSinceNow) > 30 * 60 {
                Label("For \(ChatHistoryView.lastMessageLabel(draft.consumedAt).lowercasedFirstWord)",
                      systemImage: "clock")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AppTheme.accent)
            }
            // Calories are in the row above; the tiles add the macros.
            NutritionSummaryView(nutrition: draft.total, showsCalories: false)
            if !draft.ingredients.isEmpty {
                // The breakdown the total is built from, so a wrong amount is
                // easy to spot before saving.
                // Columns, so grams, kcal and the source tag line up row to row.
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                    ForEach(draft.ingredients) { item in
                        GridRow(alignment: .firstTextBaseline) {
                            Text(item.name)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text("\(AppFormatters.quantity(item.quantity, unit: item.unit)) \(item.unit.shortLabel)")
                                .gridColumnAlignment(.trailing)
                            Text("\(AppFormatters.amount(item.total.calories)) kcal")
                                .gridColumnAlignment(.trailing)
                            Group {
                                // Small tinted pills, as in the mockup.
                                if item.provenance.isEstimate {
                                    sourcePill("est.", tint: AppTheme.color(for: .carbs),
                                               text: AppTheme.textColor(for: .carbs))
                                        .accessibilityLabel("estimate")
                                } else if item.provenance.isDeclared {
                                    sourcePill("label", tint: AppTheme.within,
                                               text: AppTheme.stateTextColor(for: .within))
                                        .accessibilityLabel(item.provenance.displayName)
                                } else {
                                    Text("")
                                }
                            }
                            .gridColumnAlignment(.leading)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                }
            }
            let isDeclared = draft.ingredients.isEmpty
                ? (draft.provenance?.isDeclared == true)
                : draft.ingredients.allSatisfy(\.provenance.isDeclared)
            Text(isDeclared
                 ? "Figures from the label. You can edit this entry afterwards."
                 : "Figures are estimates. You can edit this entry afterwards.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func draftAmountSubtitle(_ draft: FoodEntryDraft) -> String {
        let base = "\(AppFormatters.quantity(draft.quantity, unit: draft.unit)) \(draft.unit.shortLabel)"
        guard draft.unit.isCountable, draft.servingSize == 1, draft.quantity != 1 else {
            return base
        }
        let perUnit = AppFormatters.amount(draft.nutritionForOneServing.calories)
        return "\(base) \u{00B7} \(perUnit) kcal / \(draft.unit.shortLabel)"
    }

    private func sourcePill(_ title: String, tint: Color, text: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.bold))
            .foregroundStyle(text)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(tint.opacity(0.18), in: Capsule())
    }
}

// MARK: - Photo attachments

/// A photo from the chat, filling its frame. Decodes once off the main thread
/// so scrolling or word-by-word reply reveal does not re-decode JPEG bytes on
/// every view update.
struct AttachmentImage: View {
    let data: Data

    #if canImport(UIKit)
    @State private var decoded: UIImage?
    #endif

    var body: some View {
        #if canImport(UIKit)
        Group {
            if let decoded {
                Image(uiImage: decoded)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
        }
        .task(id: data) {
            let bytes = data
            let image = await Task.detached(priority: .userInitiated) {
                ImagePreparer.downsampledImage(from: bytes, maxPixelSize: 600) ?? UIImage(data: bytes)
            }.value
            if !Task.isCancelled {
                decoded = image
            }
        }
        #else
        placeholder
        #endif
    }

    private var placeholder: some View {
        Rectangle()
            .fill(AppTheme.subtleFill)
            .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
    }
}

/// A file attachment: icon and name, or a spinner while it loads.
struct FileChip: View {
    let name: String
    let isLoading: Bool

    var body: some View {
        HStack(spacing: 8) {
            if isLoading {
                ProgressView()
            } else {
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Text(name)
                .font(.caption)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(AppTheme.subtleFill)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isLoading ? "Loading \(name)" : "File \(name)")
    }
}

/// Photos in a sent message: one shown large, several as a balanced right-aligned
/// collage of rows of 2 and 3 so there are no awkward single-tile gaps above the
/// user's message bubble.
struct SentPhotos: View {
    let images: [Data]
    let onOpen: (Int) -> Void

    private static let collageWidth: CGFloat = 264
    private static let gutter: CGFloat = 3

    /// Partitions `count` photos into balanced rows of 2 and 3 with no orphan
    /// single-photo row (e.g. 5 -> [2, 3], 7 -> [2, 2, 3], 9 -> [3, 3, 3]).
    nonisolated static func rowSizes(for count: Int) -> [Int] {
        guard count > 1 else { return count == 1 ? [1] : [] }
        switch count % 3 {
        case 0:
            return Array(repeating: 3, count: count / 3)
        case 2:
            return [2] + Array(repeating: 3, count: (count - 2) / 3)
        default:
            return [2, 2] + Array(repeating: 3, count: (count - 4) / 3)
        }
    }

    private var rowRanges: [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        for size in Self.rowSizes(for: images.count) {
            let end = min(start + size, images.count)
            ranges.append(start..<end)
            start = end
        }
        return ranges
    }

    var body: some View {
        if images.count == 1, let only = images.first {
            Button { onOpen(0) } label: {
                Color.clear
                    .frame(width: 220, height: 220)
                    .overlay { AttachmentImage(data: only) }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Attached photo. Opens full screen.")
        } else {
            let rows = rowRanges
            VStack(spacing: Self.gutter) {
                ForEach(rows.indices, id: \.self) { rowIndex in
                    let range = rows[rowIndex]
                    let rowHeight: CGFloat = range.count == 2
                        ? (rows.count == 1 ? 130 : 112)
                        : 86
                    HStack(spacing: Self.gutter) {
                        ForEach(range, id: \.self) { index in
                            Button { onOpen(index) } label: {
                                Color.clear
                                    .frame(maxWidth: .infinity)
                                    .frame(height: rowHeight)
                                    .overlay { AttachmentImage(data: images[index]) }
                                    .clipped()
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Photo \(index + 1) of \(images.count). Opens full screen.")
                        }
                    }
                }
            }
            .frame(width: Self.collageWidth)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }
}

/// Identifiable wrapper so sent photos can drive `fullScreenCover(item:)`.
struct ViewedPhoto: Identifiable {
    let id = UUID()
    let images: [Data]
    let index: Int
}

/// Full-screen view of photos: swipe between them, pinch or double-tap to
/// zoom. The dark backdrop stays edge-to-edge and fades smoothly to zero
/// during drag and dismissal so no overlay edge ever slides across the screen.
struct PhotoViewer: View {
    let images: [Data]
    let startIndex: Int
    var onDismiss: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var selection = 0
    /// How far the photo has been dragged down; fades the shade as it goes.
    @State private var dragOffset: CGFloat = 0
    @State private var isPresented = false
    @State private var isDismissing = false
    @State private var dismissingFromDrag = false

    /// Pulled further than this, or flicked down, and the photo closes.
    private static let closeDistance: CGFloat = 120

    /// Shade opacity: fades seamlessly between 0 and 0.95 with zero hard floor.
    private var shadeOpacity: Double {
        guard isPresented, !isDismissing else { return 0 }
        let progress = min(1, max(0, Double(dragOffset) / 360))
        return 0.95 * (1 - progress)
    }

    private var photoScale: CGFloat {
        if !isPresented || (isDismissing && !dismissingFromDrag) { return 0.94 }
        return max(0.88, 1 - dragOffset / 2400)
    }

    private var photoOpacity: Double {
        if !isPresented || (isDismissing && !dismissingFromDrag) { return 0 }
        return 1
    }

    private var closeButtonOpacity: Double {
        guard isPresented, !isDismissing else { return 0 }
        return max(0, 1 - Double(dragOffset) / 80)
    }

    var body: some View {
        GeometryReader { geometry in
            let fullHeight = geometry.size.height
                + geometry.safeAreaInsets.top
                + geometry.safeAreaInsets.bottom

            ZStack(alignment: .topTrailing) {
                // Edge-to-edge shade that never translates; fades smoothly to 0.
                Color(hex: 0x141311)
                    .opacity(shadeOpacity)
                    .ignoresSafeArea()

                TabView(selection: $selection) {
                    ForEach(images.indices, id: \.self) { index in
                        ZoomablePhoto(
                            data: images[index],
                            onDragChanged: { distance in
                                guard !isDismissing else { return }
                                dragOffset = max(0, distance)
                            },
                            onDragEnded: { distance, velocity in
                                guard !isDismissing else { return }
                                if distance > Self.closeDistance || velocity > 900 {
                                    animatedClose(offscreenDistance: fullHeight, fromDrag: true)
                                } else {
                                    withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                                        dragOffset = 0
                                    }
                                }
                            },
                            onClose: {
                                animatedClose(offscreenDistance: fullHeight, fromDrag: false)
                            })
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: images.count > 1 ? .automatic : .never))
                .ignoresSafeArea()
                .scaleEffect(photoScale)
                .offset(y: dragOffset)
                .opacity(photoOpacity)

                Button {
                    animatedClose(offscreenDistance: fullHeight, fromDrag: false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color(hex: 0xF6F4EF))
                        .frame(width: 44, height: 44)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .padding()
                .opacity(closeButtonOpacity)
                .accessibilityLabel("Close")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Our own shade replaces the cover's opaque background.
        .presentationBackground(.clear)
        .onAppear {
            selection = min(max(startIndex, 0), max(images.count - 1, 0))
            withAnimation(.easeOut(duration: 0.2)) {
                isPresented = true
            }
        }
    }

    private func animatedClose(offscreenDistance: CGFloat, fromDrag: Bool) {
        guard !isDismissing else { return }
        dismissingFromDrag = fromDrag
        withAnimation(.easeOut(duration: 0.22)) {
            isDismissing = true
            if fromDrag {
                dragOffset = max(dragOffset, max(offscreenDistance, 600))
            }
        } completion: {
            if let onDismiss {
                onDismiss()
            } else {
                dismiss()
            }
        }
    }
}

/// One photo in the viewer. Zooming and panning use the system's own zooming
/// scroll view, as in Photos: pinch zooms where the fingers are, a zoomed
/// photo can be dragged around, and double-tap zooms in on the spot tapped.
/// Not zoomed, a drag down closes it; a tap on the space around it does not.
struct ZoomablePhoto: View {
    let data: Data
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: (CGFloat, CGFloat) -> Void
    let onClose: () -> Void

    var body: some View {
        #if canImport(UIKit)
        if let image = UIImage(data: data) {
            ZoomableImageView(
                image: image,
                onDismissDrag: onDragChanged,
                onDismissDragEnd: onDragEnded)
                .ignoresSafeArea()
                .accessibilityElement()
                .accessibilityLabel("Photo")
                .accessibilityAddTraits(.isImage)
                .accessibilityAction(named: "Close", onClose)
        }
        #endif
    }
}

#if canImport(UIKit)
/// A zooming `UIScrollView` around the image, with taps and the drag-down
/// gesture added.
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage
    /// How far the photo has been pulled down so far.
    let onDismissDrag: (CGFloat) -> Void
    /// The final distance and downward speed when the finger lifts.
    let onDismissDragEnd: (CGFloat, CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ZoomScrollView {
        let view = ZoomScrollView(image: image)
        let coordinator = context.coordinator
        view.delegate = coordinator
        coordinator.scrollView = view

        let doubleTap = UITapGestureRecognizer(target: coordinator,
                                               action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)

        let pullDown = UIPanGestureRecognizer(target: coordinator,
                                              action: #selector(Coordinator.pulled(_:)))
        pullDown.delegate = coordinator
        view.addGestureRecognizer(pullDown)
        coordinator.pullDown = pullDown
        return view
    }

    func updateUIView(_ uiView: ZoomScrollView, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        var parent: ZoomableImageView
        weak var scrollView: ZoomScrollView?
        weak var pullDown: UIPanGestureRecognizer?

        init(_ parent: ZoomableImageView) { self.parent = parent }

        private var isZoomed: Bool {
            guard let scrollView else { return false }
            return scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            (scrollView as? ZoomScrollView)?.imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? ZoomScrollView)?.centerImage()
        }

        /// Zooms in on the spot tapped, or back out.
        @objc func doubleTapped(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }
            if isZoomed {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                let point = gesture.location(in: scrollView.imageView)
                let scale: CGFloat = 2.5
                let size = CGSize(width: scrollView.bounds.width / scale,
                                  height: scrollView.bounds.height / scale)
                scrollView.zoom(to: CGRect(x: point.x - size.width / 2,
                                           y: point.y - size.height / 2,
                                           width: size.width, height: size.height),
                                animated: true)
            }
        }

        @objc func pulled(_ gesture: UIPanGestureRecognizer) {
            let distance = gesture.translation(in: gesture.view).y
            switch gesture.state {
            case .changed:
                parent.onDismissDrag(distance)
            case .ended, .cancelled:
                parent.onDismissDragEnd(distance, gesture.velocity(in: gesture.view).y)
            default:
                break
            }
        }

        /// The pull-down only starts on a downward, mostly vertical drag of a
        /// photo that isn't zoomed; anything else is left to panning the
        /// zoomed photo or swiping to the next one.
        func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            guard gesture === pullDown, let pan = gesture as? UIPanGestureRecognizer else {
                return true
            }
            guard !isZoomed else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.y > 0 && abs(velocity.y) > abs(velocity.x)
        }
    }
}

/// Scroll view that fits the image to the screen at 1x and keeps it centred
/// at every zoom level.
final class ZoomScrollView: UIScrollView {
    let imageView: UIImageView
    private var fittedSize: CGSize = .zero

    init(image: UIImage) {
        imageView = UIImageView(image: image)
        super.init(frame: .zero)
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        minimumZoomScale = 1
        maximumZoomScale = 4
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Fit the image to the screen once per size (first layout, rotation).
        guard bounds.width > 0, bounds.height > 0, bounds.size != fittedSize else { return }
        fittedSize = bounds.size
        zoomScale = minimumZoomScale
        let imageSize = imageView.image?.size ?? bounds.size
        let fit = min(bounds.width / max(imageSize.width, 1),
                      bounds.height / max(imageSize.height, 1))
        imageView.frame = CGRect(x: 0, y: 0,
                                 width: imageSize.width * fit, height: imageSize.height * fit)
        contentSize = imageView.frame.size
        centerImage()
    }

    /// Pads around an image smaller than the screen, so it sits in the middle.
    func centerImage() {
        let horizontal = max(0, (bounds.width - contentSize.width) / 2)
        let vertical = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: vertical, left: horizontal,
                                    bottom: vertical, right: horizontal)
    }
}
#endif

// MARK: - Chat scrolling

/// Where the chat sits relative to its end, from the scroll view's geometry.
enum BottomEdgeTracker {
    /// How close counts as "at the bottom", in points.
    static let tolerance: CGFloat = 40

    /// The visible area reaches the end of the content, allowing for the
    /// bottom inset (the tab bar) and a little slack. Short chats that don't
    /// fill the screen count as at the bottom.
    static func isAtBottom(visibleMaxY: CGFloat, contentHeight: CGFloat,
                           bottomInset: CGFloat) -> Bool {
        visibleMaxY - bottomInset >= contentHeight - tolerance
    }

    /// Whether the chat is taller than the space it has, i.e. there is
    /// anything to scroll at all.
    static func overflows(contentHeight: CGFloat, containerHeight: CGFloat,
                          topInset: CGFloat, bottomInset: CGFloat) -> Bool {
        contentHeight + topInset + bottomInset > containerHeight + 1
    }

    /// Highest valid vertical content offset for the scroll view.
    static func maxOffsetY(contentHeight: CGFloat, containerHeight: CGFloat,
                           topInset: CGFloat, bottomInset: CGFloat) -> CGFloat {
        max(-topInset, contentHeight + bottomInset - containerHeight)
    }

    /// True when the viewport is parked past the end of the content (leaving
    /// an empty blank gap below the last message after cards collapse or lazy
    /// rows shrink) and needs clamping back into bounds.
    static func isOverscrolledPastBottom(visibleMinY: CGFloat, visibleMaxY: CGFloat,
                                         contentHeight: CGFloat, containerHeight: CGFloat,
                                         topInset: CGFloat, bottomInset: CGFloat) -> Bool {
        guard containerHeight > 0 else { return false }
        if overflows(contentHeight: contentHeight, containerHeight: containerHeight,
                     topInset: topInset, bottomInset: bottomInset) {
            return visibleMaxY - bottomInset > contentHeight + 2
        }
        return visibleMinY > -topInset + 2
    }
}

/// The chat's scroll view on iOS 18+.
///
/// Tracks scroll geometry to follow growing replies smoothly, auto-clamps
/// whenever shrinking content (e.g. resolved confirmation cards) leaves the
/// viewport stuck past the end of the chat, and uses a smooth, interruptible
/// glide when jumping to the bottom.
@available(iOS 18, *)
private struct FollowingScrollView<Content: View>: View {
    @Binding var isAtBottom: Bool
    @Binding var isFollowing: Bool
    /// Changes whenever the chat should jump to its end (send, button, new chat).
    let jumpRequest: Int
    @ViewBuilder let content: Content

    @State private var position = ScrollPosition(edge: .bottom)
    @State private var latestMetrics = Metrics()
    @State private var scrollPhase: ScrollPhase = .idle
    @State private var jumpGeneration = 0
    @State private var activeJumpGeneration: Int?

    private var isJumping: Bool { activeJumpGeneration != nil }
    private var isUserTouching: Bool {
        scrollPhase == .interacting || scrollPhase == .tracking
    }

    private struct Metrics: Equatable {
        var atBottom: Bool = true
        var overflows: Bool = false
        var isOverscrolled: Bool = false
        var contentHeight: CGFloat = 0
        var maxOffsetY: CGFloat = 0
    }

    var body: some View {
        ScrollView {
            content
        }
        // Lay the chat out from its last message, so opening a long chat
        // measures the rows on screen rather than guessing at all of them.
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .scrollPosition($position)
        .onScrollGeometryChange(for: Metrics.self) { geometry in
            let contentHeight = geometry.contentSize.height
            let containerHeight = geometry.containerSize.height
            let topInset = geometry.contentInsets.top
            let bottomInset = geometry.contentInsets.bottom
            return Metrics(
                atBottom: BottomEdgeTracker.isAtBottom(
                    visibleMaxY: geometry.visibleRect.maxY,
                    contentHeight: contentHeight,
                    bottomInset: bottomInset),
                overflows: BottomEdgeTracker.overflows(
                    contentHeight: contentHeight,
                    containerHeight: containerHeight,
                    topInset: topInset,
                    bottomInset: bottomInset),
                isOverscrolled: BottomEdgeTracker.isOverscrolledPastBottom(
                    visibleMinY: geometry.visibleRect.minY,
                    visibleMaxY: geometry.visibleRect.maxY,
                    contentHeight: contentHeight,
                    containerHeight: containerHeight,
                    topInset: topInset,
                    bottomInset: bottomInset),
                contentHeight: contentHeight,
                maxOffsetY: BottomEdgeTracker.maxOffsetY(
                    contentHeight: contentHeight,
                    containerHeight: containerHeight,
                    topInset: topInset,
                    bottomInset: bottomInset))
        } action: { old, new in
            latestMetrics = new
            if new.atBottom != isAtBottom { isAtBottom = new.atBottom }

            // If content shrank (e.g. confirmation buttons collapsed) while
            // idle and left the viewport stranded in empty space past the end,
            // smoothly pull it back into bounds without requiring a swipe.
            if new.isOverscrolled, scrollPhase == .idle, !isJumping {
                withAnimation(.smooth(duration: 0.25)) {
                    position.scrollTo(edge: new.overflows ? .bottom : .top)
                }
                return
            }

            // The content changed height while following - a reply grew, a
            // row was added, or estimated rows were measured: keep at the end.
            if new.contentHeight != old.contentHeight, isFollowing,
               new.overflows, !isJumping, !isUserTouching {
                position.scrollTo(edge: .bottom)
            }
        }
        .onScrollPhaseChange { _, phase in
            scrollPhase = phase
            switch phase {
            case .interacting, .tracking:
                isFollowing = false
                // Yield immediately to the user if a bottom jump was running.
                if isJumping {
                    activeJumpGeneration = nil
                    jumpGeneration += 1
                }
            case .idle:
                if isAtBottom { isFollowing = true }
                if latestMetrics.isOverscrolled, !isJumping {
                    withAnimation(.smooth(duration: 0.25)) {
                        position.scrollTo(edge: latestMetrics.overflows ? .bottom : .top)
                    }
                }
            default:
                break
            }
        }
        .onChange(of: jumpRequest) { _, _ in
            guard latestMetrics.overflows || latestMetrics.isOverscrolled else { return }
            jumpGeneration += 1
            let generation = jumpGeneration
            activeJumpGeneration = generation
            isFollowing = true
            let targetEdge: Edge = latestMetrics.overflows ? .bottom : .top
            withAnimation(.easeInOut(duration: 0.35)) {
                position.scrollTo(edge: targetEdge)
            } completion: {
                if activeJumpGeneration == generation {
                    activeJumpGeneration = nil
                }
                guard jumpGeneration == generation, !isUserTouching else { return }
                // Lazy rows measured during the glide may have shifted the end
                // slightly; ease smoothly to the exact edge instead of snapping.
                if !isAtBottom || latestMetrics.isOverscrolled {
                    withAnimation(.easeOut(duration: 0.18)) {
                        position.scrollTo(edge: latestMetrics.overflows ? .bottom : .top)
                    }
                }
            }
        }
    }
}

/// Reports when the user starts and stops scrolling the chat themselves, as
/// opposed to the app scrolling it to follow a reply.
private struct UserScrollDetector: ViewModifier {
    let onScrollStart: () -> Void
    let onScrollEnd: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.onScrollPhaseChange { _, phase in
                switch phase {
                case .interacting: onScrollStart()
                case .idle: onScrollEnd()
                default: break
                }
            }
        } else {
            content.simultaneousGesture(DragGesture(minimumDistance: 8)
                .onChanged { _ in onScrollStart() }
                .onEnded { _ in onScrollEnd() })
        }
    }
}

private extension String {
    /// "Yesterday, 11:45 PM" -> "yesterday, 11:45 PM", to read as "For yesterday, …".
    /// Dates such as "13 Oct, …" are left as they are.
    var lowercasedFirstWord: String {
        guard hasPrefix("Today") || hasPrefix("Yesterday") else { return self }
        return prefix(1).lowercased() + dropFirst()
    }
}
