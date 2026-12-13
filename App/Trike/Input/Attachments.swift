import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import TrikeSession
import UIKit
import UniformTypeIdentifiers

/// Files for the terminal: the attach dialog (Photo Library, Take Photo, Choose File),
/// pasted images, and the upload pill. Rex stores each file on the Mac and types its path into the
/// terminal once the whole batch has arrived.
///
/// Every file is first copied into the app's staging folder (`stagingRoot`, one folder per file)
/// and sent from there a chunk at a time, so no file is ever held whole in memory. `AppModel`
/// removes the copies once the upload is sent, cancelled or dismissed (and the whole folder at
/// launch).
@MainActor
enum Attachments {
    /// The most a file may hold: what Rex accepts for a terminal (`too_large` above it).
    nonisolated static let maxBytes: Int64 = 100 * 1024 * 1024
    /// The most one batch may hold in all.
    nonisolated static let maxBatchBytes: Int64 = 500 * 1024 * 1024
    /// Settings → Uploads → Convert HEIC to JPEG (default on).
    static let convertHEICKey = "uploads.convertHEIC"
    /// JPEG quality for converted HEIC photos and camera shots.
    nonisolated static let jpegQuality = 0.9

    static var convertHEIC: Bool {
        UserDefaults.standard.object(forKey: convertHEICKey) as? Bool ?? true
    }

    static var cameraAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    // MARK: staging

    nonisolated static var stagingRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("uploads", isDirectory: true)
    }

    /// A new, empty folder for one staged file.
    nonisolated static func stagingFolder() throws -> URL {
        let folder = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// `data` as a staged file named `name`.
    nonisolated static func stage(_ data: Data, name: String) throws -> UploadItem {
        let url = try stagingFolder().appendingPathComponent(name)
        try data.write(to: url)
        return try UploadItem.file(url)
    }

    /// Removes the staged copies behind `items` (their folders); files outside the staging folder
    /// are left alone.
    nonisolated static func discard(_ items: [UploadItem]) {
        let root = stagingRoot.standardizedFileURL.path
        for item in items {
            let folder = item.file.deletingLastPathComponent().standardizedFileURL
            guard folder.path.hasPrefix(root + "/") else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Removes every staged copy (at launch: nothing is uploading yet).
    nonisolated static func clearStaging() {
        try? FileManager.default.removeItem(at: stagingRoot)
    }

    // MARK: names

    /// "Pasted 2026-12-13 10.15.30.png": the Mac's screenshot style (no colons in a file name).
    nonisolated static func pastedName(at date: Date, extension ext: String) -> String {
        "Pasted \(stamp(date, "yyyy-MM-dd HH.mm.ss")).\(ext)"
    }

    /// "IMG_20261213_101530.jpg"; `number` (from 1) tells apart the photos of one pick.
    nonisolated static func photoName(at date: Date, number: Int?, extension ext: String) -> String {
        let suffix = number.map { "_\($0)" } ?? ""
        return "IMG_\(stamp(date, "yyyyMMdd_HHmmss"))\(suffix).\(ext)"
    }

    nonisolated private static func stamp(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    // MARK: paste

    /// A paste uploads the clipboard's image instead of typing: there is an image and no text to
    /// type. Text wins; a URL that comes with the image (Safari's Copy on an image) does not count
    /// as text. The one rule for the compose box's paste, its edit menu, and the key bar's paste.
    /// Reads only the clipboard's types, so iOS does not ask to Allow Paste.
    static var pasteUploadsImage: Bool {
        let board = UIPasteboard.general
        guard board.hasImages else { return false }
        guard board.hasStrings else { return true }
        let types = (board.types(forItemSet: nil) ?? []).flatMap { $0 }
        return types.contains { UTType($0)?.conforms(to: .url) ?? false }
    }

    /// The clipboard's image as it is there (PNG, JPEG, HEIC…, with that extension), staged for
    /// upload; nil if there is none. Reading it from code: iOS may ask to Allow Paste.
    static func pastedImage(at date: Date) -> UploadItem? {
        let board = UIPasteboard.general
        let imageType = board.types.compactMap(UTType.init).first { $0.conforms(to: .image) }
        if let imageType, let data = board.data(forPasteboardType: imageType.identifier),
            let ext = imageType.preferredFilenameExtension
        {
            return try? stage(data, name: pastedName(at: date, extension: ext))
        }
        // An image only offered as a UIImage (no file type): PNG.
        guard let data = board.image?.pngData() else { return nil }
        return try? stage(data, name: pastedName(at: date, extension: "png"))
    }

    // MARK: photos

    /// The type ImageIO finds in the file; nil if it is not an image.
    nonisolated static func imageType(of url: URL) -> UTType? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let identifier = CGImageSourceGetType(source) as String?
        else { return nil }
        return UTType(identifier)
    }

    /// The image at `url` as a JPEG file at `destination` (quality `jpegQuality`, metadata such as
    /// the orientation kept), read and written by ImageIO without holding the file whole.
    nonisolated static func writeJPEG(fromImage url: URL, to destination: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        let options = [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary
        CGImageDestinationAddImageFromSource(output, source, 0, options)
        return CGImageDestinationFinalize(output)
    }

    /// A staged library photo or video as an upload named `IMG_<date>[_n].<ext>`: HEIC becomes
    /// JPEG when `convert` is on.
    nonisolated static func photoItem(staged url: URL, convert: Bool, date: Date, number: Int?) throws -> UploadItem {
        let type = imageType(of: url) ?? UTType(filenameExtension: url.pathExtension)
        if convert, let type, type.conforms(to: .heic) || type.conforms(to: .heif) {
            let jpeg = url.deletingLastPathComponent().appendingPathComponent("converted.jpg")
            if writeJPEG(fromImage: url, to: jpeg) {
                try? FileManager.default.removeItem(at: url)
                return try UploadItem.file(jpeg, name: photoName(at: date, number: number, extension: "jpg"))
            }
        }
        let ext = type?.preferredFilenameExtension ?? (url.pathExtension.isEmpty ? "dat" : url.pathExtension.lowercased())
        return try UploadItem.file(url, name: photoName(at: date, number: number, extension: ext))
    }

    // MARK: limits

    /// "photo.png is over 100 MB and wasn't sent."
    static func tooLargeMessage(_ name: String) -> String {
        String(localized: "\(name) is over 100 MB and wasn't sent.")
    }

    /// Splits `items` into what may go (each at most `maxBytes`, together at most
    /// `maxBatchBytes`) and messages for what may not. Over the batch limit nothing goes.
    /// Discards the staged copies left out.
    static func checkLimits(_ items: [UploadItem]) -> (kept: [UploadItem], refusals: [String]) {
        var kept: [UploadItem] = []
        var refusals: [String] = []
        for item in items {
            if item.size > maxBytes {
                refusals.append(tooLargeMessage(item.name))
                discard([item])
            } else {
                kept.append(item)
            }
        }
        if kept.reduce(0, { $0 + $1.size }) > maxBatchBytes {
            discard(kept)
            return ([], refusals + [String(localized: "These files add up to more than 500 MB and weren't sent.")])
        }
        return (kept, refusals)
    }
}

// MARK: picking

extension View {
    /// The attach dialog and the pickers behind it. `pick` gets the staged files (within
    /// `Attachments.checkLimits`); `refuse` gets a message for each one left out.
    func attachmentPicker(
        isPresented: Binding<Bool>, pick: @escaping ([UploadItem]) -> Void, refuse: @escaping (String) -> Void
    ) -> some View {
        modifier(AttachmentPicker(isPresented: isPresented, pick: pick, refuse: refuse))
    }
}

/// A photo or video from the library, copied into the staging folder as the picker hands it over
/// (as a file, never as `Data`); not copied when it is over `Attachments.maxBytes`.
private struct PickedMedia: Transferable {
    /// The staged copy; nil when it was too large to take.
    let file: URL?
    let size: Int64
    let originalName: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try take($0) }
        FileRepresentation(importedContentType: .movie) { try take($0) }
        FileRepresentation(importedContentType: .data) { try take($0) }
    }

    private static func take(_ received: ReceivedTransferredFile) throws -> PickedMedia {
        let source = received.file
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard size <= Attachments.maxBytes else {
            return PickedMedia(file: nil, size: size, originalName: source.lastPathComponent)
        }
        let copy = try Attachments.stagingFolder().appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: copy)
        return PickedMedia(file: copy, size: size, originalName: source.lastPathComponent)
    }
}

private struct AttachmentPicker: ViewModifier {
    @Binding var isPresented: Bool
    let pick: ([UploadItem]) -> Void
    let refuse: (String) -> Void

    @State private var showingPhotos = false
    @State private var showingCamera = false
    @State private var showingFiles = false
    @State private var photos: [PhotosPickerItem] = []

    /// Photos picked at once, at most.
    private static let maxPhotos = 20

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Attach", isPresented: $isPresented, titleVisibility: .visible) {
                Button("Photo Library") { showingPhotos = true }
                if Attachments.cameraAvailable {
                    Button("Take Photo") { showingCamera = true }
                }
                Button("Choose File") { showingFiles = true }
            } message: {
                Text("The Mac keeps the files and types their paths into the terminal.")
            }
            .photosPicker(
                isPresented: $showingPhotos, selection: $photos, maxSelectionCount: Self.maxPhotos,
                matching: .any(of: [.images, .videos]), preferredItemEncoding: .current
            )
            .onChange(of: photos) { _, picked in
                guard !picked.isEmpty else { return }
                photos = []
                Task { await loadPhotos(picked) }
            }
            .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) {
                result in
                if case .success(let urls) = result { Task { await loadFiles(urls) } }
            }
            .fullScreenCover(isPresented: $showingCamera) {
                CameraPicker { image in
                    showingCamera = false
                    guard let image, let data = image.jpegData(compressionQuality: Attachments.jpegQuality) else {
                        return
                    }
                    let name = Attachments.photoName(at: Date(), number: nil, extension: "jpg")
                    guard let item = try? Attachments.stage(data, name: name) else {
                        refuse(String(localized: "Couldn't read \(name)."))
                        return
                    }
                    deliver([item])
                }
                .ignoresSafeArea()
            }
    }

    private func loadPhotos(_ picked: [PhotosPickerItem]) async {
        let convert = Attachments.convertHEIC
        let date = Date()
        var items: [UploadItem] = []
        for (index, photo) in picked.enumerated() {
            let number = picked.count > 1 ? index + 1 : nil
            let media: PickedMedia
            do {
                guard let loaded = try await photo.loadTransferable(type: PickedMedia.self) else {
                    throw CocoaError(.fileReadUnknown)
                }
                media = loaded
            } catch {
                refuse(String(localized: "Couldn't read a photo from the library."))
                continue
            }
            guard let file = media.file else {
                refuse(Attachments.tooLargeMessage(media.originalName))
                continue
            }
            let item = await Task.detached {
                try? Attachments.photoItem(staged: file, convert: convert, date: date, number: number)
            }.value
            if let item {
                items.append(item)
            } else {
                refuse(String(localized: "Couldn't read a photo from the library."))
            }
        }
        deliver(items)
    }

    /// Copies the picked files into the staging folder (inside their security scope); a file over
    /// the limit is not copied.
    private func loadFiles(_ urls: [URL]) async {
        enum Outcome: Sendable {
            case staged(UploadItem), tooLarge(String), unreadable(String)
        }
        let outcomes = await Task.detached { () -> [Outcome] in
            urls.map { url in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let name = url.lastPathComponent
                do {
                    let original = try UploadItem.file(url)
                    if original.size > Attachments.maxBytes { return .tooLarge(name) }
                    let copy = try Attachments.stagingFolder().appendingPathComponent(name)
                    try FileManager.default.copyItem(at: url, to: copy)
                    return .staged(try UploadItem.file(copy))
                } catch {
                    return .unreadable(name)
                }
            }
        }.value
        var items: [UploadItem] = []
        for outcome in outcomes {
            switch outcome {
            case .staged(let item): items.append(item)
            case .tooLarge(let name): refuse(Attachments.tooLargeMessage(name))
            case .unreadable(let name): refuse(String(localized: "Couldn't read \(name)."))
            }
        }
        deliver(items)
    }

    /// Applies the limits, reports what is left out, and hands on the rest.
    private func deliver(_ items: [UploadItem]) {
        let (kept, refusals) = Attachments.checkLimits(items)
        for refusal in refusals { refuse(refusal) }
        if !kept.isEmpty { pick(kept) }
    }
}

/// The camera (`UIImagePickerController`): the photo taken, or nil if cancelled.
private struct CameraPicker: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {
        context.coordinator.done = done
    }

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var done: (UIImage?) -> Void

        init(done: @escaping (UIImage?) -> Void) { self.done = done }

        func imagePickerController(
            _ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            done(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            done(nil)
        }
    }
}

// MARK: pill

/// One pane's upload above the dock: progress with Cancel, a green "Sent" that goes
/// by itself, "Upload failed" with Retry and a close button, "May not have arrived" with Dismiss.
/// Texts and action titles are both resolved with `String(localized:)`, so they always agree.
struct UploadPill: View {
    let upload: AppModel.Upload
    let cancel: () -> Void
    let retry: () -> Void
    let dismiss: () -> Void

    var body: some View {
        switch upload.progress {
        case .done?:
            BannerCapsule(text: String(localized: "Sent"), systemImage: "checkmark.circle.fill", tint: Tokens.Palette.ok)
        case .failed(let reason)?:
            BannerCapsule(
                text: String(localized: "Upload failed — \(Self.localized(reason))"),
                systemImage: "exclamationmark.triangle.fill", tint: Tokens.Palette.danger,
                action: (String(localized: "Retry"), retry), close: dismiss)
        case .unconfirmed?:
            BannerCapsule(
                text: String(localized: "May not have arrived"), systemImage: "questionmark.circle.fill",
                tint: Tokens.Palette.amber, action: (String(localized: "Dismiss"), dismiss))
        case .sending?, nil:
            BannerCapsule(
                text: progressText, systemImage: "arrow.up.circle.fill", tint: Tokens.Palette.accent,
                action: (String(localized: "Cancel"), cancel))
        }
    }

    /// "Uploading 2 of 3 · 45%" (the file's own percentage), or "Uploading photo.jpg · 45%".
    private var progressText: String {
        var index = 0
        var fraction = 0.0
        if case .sending(let i, let sent, let total)? = upload.progress {
            index = i
            fraction = Double(AppModel.percent(sent, of: total)) / 100
        }
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        if upload.names.count > 1 {
            return String(localized: "Uploading \(index + 1) of \(upload.names.count) · \(percent)")
        }
        return String(localized: "Uploading \(upload.names.first ?? "") · \(percent)")
    }

    /// `FileTransfer.Reason` in the user's language, with its detail ("… (1011)") kept; other
    /// reasons are shown as they come.
    nonisolated static func localized(_ reason: String) -> String {
        typealias R = FileTransfer.Reason
        let known: [(String, String)] = [
            (R.tooLarge, String(localized: "The Mac refused the file: too large or not enough space")),
            (R.conflict, String(localized: "Too many uploads at once. Try again in a moment.")),
            (R.rejected, String(localized: "The Mac refused the data connection")),
            (R.connectionLost, String(localized: "The connection was lost")),
            (R.endedByMac, String(localized: "The Mac ended the transfer")),
            (R.timedOut, String(localized: "The Mac didn't answer in time")),
            (R.fileChanged, String(localized: "The file changed before it was sent")),
            (R.notConfirmed, String(localized: "The Mac didn't confirm the file")),
            (R.downloadConflict, String(localized: "Too many downloads at once. Try again in a moment.")),
            (R.notAFile, String(localized: "This isn't a file that can be downloaded")),
            (R.incomplete, String(localized: "The download was incomplete")),
            (R.writeFailed, String(localized: "Couldn't save the file on this device")),
        ]
        for (key, text) in known {
            if reason == key { return text }
            if reason.hasPrefix(key + " (") { return text + reason.dropFirst(key.count) }
        }
        return reason
    }
}
