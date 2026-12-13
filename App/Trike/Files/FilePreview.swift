import QuickLook
import SwiftUI
import UIKit

/// A downloaded file in Quick Look (images, PDF, text, markdown, code, audio and video), pushed
/// on the file browser's stack: its name as the title (or `title`, with `subtitle` under it), Share
/// and Save to Files in the toolbar, and Copy Path with `copyPath` (the path on the Mac).
struct FilePreviewScreen: View {
    let file: URL
    var title: String?
    var subtitle: String?
    var copyPath: String?
    @State private var exporting = false

    var body: some View {
        FilePreview(file: file)
            .ignoresSafeArea(edges: .bottom)
            .background(Tokens.Palette.page)
            .navigationTitle(title ?? file.lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let title {
                    ToolbarItem(placement: .principal) {
                        FileTitle(title: title, subtitle: subtitle)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let copyPath {
                        CopyPathButton(path: copyPath)
                    }
                    Button {
                        exporting = true
                    } label: {
                        Label("Save to Files", systemImage: "folder.badge.plus")
                    }
                    ShareLink(item: file) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .sheet(isPresented: $exporting) {
                FileExporter(file: file)
                    .ignoresSafeArea()
            }
            // Not trimmed from the cache while it is shown.
            .onAppear { DownloadCache.shared.hold(file) }
            .onDisappear { DownloadCache.shared.release(file) }
    }
}

/// Copies a path on the Mac to the clipboard (a tapped path's file or folder), with a tap of
/// haptic feedback. The path: never logged.
struct CopyPathButton: View {
    let path: String
    @State private var copies = 0

    var body: some View {
        Button {
            UIPasteboard.general.string = path
            copies += 1
        } label: {
            Label("Copy Path", systemImage: "doc.on.doc")
        }
        .sensoryFeedback(.success, trigger: copies)
    }
}

/// A path as a navigation title (middle-truncated: both ends say the most), with a muted line
/// under it (a tapped path's line).
struct FileTitle: View {
    let title: String
    let subtitle: String?

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: title)
                .font(Tokens.Font.body.weight(.semibold))
                .foregroundStyle(Tokens.Palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
            if let subtitle {
                Text(subtitle)
                    .font(Tokens.Font.detail)
                    .foregroundStyle(Tokens.Palette.muted)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// `QLPreviewController` for one local file. The controller's own bar is not shown (the browser's
/// navigation bar has the title and the actions).
struct FilePreview: UIViewControllerRepresentable {
    let file: URL

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        guard context.coordinator.file != file else { return }
        context.coordinator.file = file
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var file: URL

        init(file: URL) { self.file = file }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            file as NSURL
        }
    }
}

/// Save to Files: the system's export picker, copying the file where the user chooses.
struct FileExporter: UIViewControllerRepresentable {
    let file: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [file], asCopy: true)
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}
