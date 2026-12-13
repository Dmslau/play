import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// The app's file picker: every file or folder pick goes through one of these
/// instead of a view's own `.fileImporter` (SwiftUI mixes several up in one
/// hierarchy). Host it once per screen with `.filePickerHost(_:)`.
///
/// On iOS it presents `UIDocumentPickerViewController` directly: SwiftUI's
/// `fileImporter` on iOS 26+ can leave a script file unselectable, while the
/// UIKit picker with `.item`, multiple selection (which adds the 打开 button)
/// and `asCopy` lets any file be picked and read after the picker closes.
/// Folder picks use multiple selection too, but never `asCopy`.
@MainActor
final class FilePicker: ObservableObject {
    struct Request {
        let allowedContentTypes: [UTType]
        /// Copy picked files into the app's sandbox (files only, never folders).
        let asCopy: Bool
        let allowsMultipleSelection: Bool
        let completion: @MainActor (Result<[URL], Error>) -> Void
    }

    @Published var isPresented = false
    @Published private(set) var request: Request?

    func present(_ allowedContentTypes: [UTType], asCopy: Bool = false, allowsMultipleSelection: Bool = false,
                 completion: @escaping @MainActor (Result<[URL], Error>) -> Void) {
        let request = Request(allowedContentTypes: allowedContentTypes, asCopy: asCopy,
                              allowsMultipleSelection: allowsMultipleSelection, completion: completion)
        #if os(iOS)
        presentDocumentPicker(request)
        #else
        self.request = request
        isPresented = true
        #endif
    }

    fileprivate func finish(_ result: Result<[URL], Error>) {
        guard let request else { return }
        self.request = nil
        // Let the picker finish dismissing first: an alert presented while it
        // is still on screen is dropped, leaving the pick with no feedback.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            request.completion(result)
        }
    }

    #if os(iOS)
    /// The picker holds its delegate weakly.
    private var pickerDelegate: PickerDelegate?

    private func presentDocumentPicker(_ request: Request) {
        guard let presenter = Self.topViewController() else {
            request.completion(.failure(CocoaError(.fileReadUnknown)))
            return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: request.allowedContentTypes,
                                                    asCopy: request.asCopy)
        picker.allowsMultipleSelection = request.allowsMultipleSelection
        let delegate = PickerDelegate { [weak self] urls in
            guard let self else { return }
            self.pickerDelegate = nil
            if let urls { self.finish(.success(urls)) } else { self.request = nil }
        }
        pickerDelegate = delegate
        picker.delegate = delegate
        self.request = request
        presenter.present(picker, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }

    private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
        /// The picked URLs, or nil when cancelled.
        let onFinish: @MainActor ([URL]?) -> Void
        init(onFinish: @escaping @MainActor ([URL]?) -> Void) { self.onFinish = onFinish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            MainActor.assumeIsolated { onFinish(urls) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            MainActor.assumeIsolated { onFinish(nil) }
        }
    }
    #endif
}

private struct FilePickerHost: ViewModifier {
    @ObservedObject var importer: FilePicker

    func body(content: Content) -> some View {
        content
            #if os(macOS)
            .fileImporter(isPresented: $importer.isPresented,
                          allowedContentTypes: importer.request?.allowedContentTypes ?? [.data],
                          allowsMultipleSelection: importer.request?.allowsMultipleSelection ?? false) { result in
                importer.finish(result)
            }
            #endif
            .environmentObject(importer)
    }
}

extension View {
    /// Hosts `picker`'s presentation (the macOS `fileImporter`) and hands it
    /// to descendants as an environment object.
    func filePickerHost(_ picker: FilePicker) -> some View {
        modifier(FilePickerHost(importer: picker))
    }
}
