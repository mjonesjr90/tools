import Foundation
import RDProtocol
import RDSession
import Synchronization
import UIKit
import UniformTypeIdentifiers

/// The phone's general pasteboard as the session sees it (M7-DESIGN §4.4). The session writes the Mac's copies
/// through it; reading is the app's business (the Paste button, or the automatic send once allowed), so `read`
/// is only the programmatic path. Every pasteboard call is made on the main actor.
final class PhonePasteboard: LocalClipboard {
    /// The change count our own last write produced, so the app can tell the Mac's copy from a new local one.
    private let lastWrite = Mutex<Int?>(nil)

    var lastWrittenChangeCount: Int? { lastWrite.withLock { $0 } }

    func changeCount() async -> Int {
        await MainActor.run { UIPasteboard.general.changeCount }
    }

    /// Programmatic read (the automatic send). Asks iOS for the contents: shows the *Allow Paste* alert unless
    /// the owner chose *Allow* for this app.
    func read(limits: ClipboardLimits) async -> ClipboardRead {
        let loaded = await MainActor.run { Self.loadTask(providers: UIPasteboard.general.itemProviders) }.value
        return loaded.fitted(to: limits)
    }

    func write(_ content: ClipboardContent) async -> Int? {
        let count: Int? = await MainActor.run {
            var item: [String: Any] = [:]
            if let text = content.text { item[UTType.utf8PlainText.identifier] = text }
            if let rtf = content.rtf { item[UTType.rtf.identifier] = rtf }
            if let image = content.image {
                item[(image.type == .jpeg ? UTType.jpeg : UTType.png).identifier] = image.data
            }
            guard !item.isEmpty else { return nil }
            // Local only: Handoff does not carry the Mac's copy on to other devices (Q5).
            UIPasteboard.general.setItems([item], options: [.localOnly: true])
            return UIPasteboard.general.changeCount
        }
        if let count { lastWrite.withLock { $0 = count } }
        return count
    }

    func status() async -> ClipboardStatus { ClipboardStatus() }

    /// Whether the pasteboard holds anything we carry. Free: reads no contents and never prompts (§2.1).
    @MainActor static var hasContent: Bool {
        UIPasteboard.general.hasStrings || UIPasteboard.general.hasImages
    }

    /// What a read found, before the limits.
    enum Loaded: Sendable {
        case content(ClipboardContent)
        case empty
        /// Types were listed but iOS gave no bytes.
        case denied

        func fitted(to limits: ClipboardLimits) -> ClipboardRead {
            switch self {
            case .empty: return .empty
            case .denied: return .denied
            case .content(let content):
                let fitted = limits.fit(content)
                guard let kept = fitted.content else { return .skipped(.tooLarge) }
                return .content(kept, dropped: fitted.dropped)
            }
        }
    }

    /// The content of the first item `providers` offers (one item per copy). Starts every load at once on the
    /// main actor, where the providers live; the task only gathers the bytes.
    @MainActor static func loadTask(providers: [NSItemProvider]) -> Task<Loaded, Never> {
        guard let provider = providers.first else { return Task { .empty } }
        let identifiers = provider.registeredTypeIdentifiers
        func has(_ type: UTType) -> Bool { identifiers.contains { UTType($0)?.conforms(to: type) ?? false } }

        let text: Task<Data?, Never>? =
            identifiers.contains(UTType.utf8PlainText.identifier) ? load(provider, UTType.utf8PlainText)
            : has(.plainText) ? loadString(provider) : nil
        let rtf = has(.rtf) ? load(provider, .rtf) : nil
        let imageType: (ClipboardType, UTType)? =
            has(.png) ? (.png, .png) : has(.jpeg) ? (.jpeg, .jpeg) : has(.image) ? (.jpeg, .image) : nil
        let image = imageType.map { load(provider, $0.1) }
        guard text != nil || rtf != nil || image != nil else { return Task { .empty } }

        return Task {
            let textData = await text?.value
            let rtfData = await rtf?.value
            var imageData = await image?.value
            // Types were listed but no bytes came: iOS refused the read.
            if textData == nil && rtfData == nil && imageData == nil { return .denied }
            if let data = imageData, imageType?.1 == .image {
                // Any other image (HEIC, TIFF, …) goes as JPEG.
                imageData = UIImage(data: data)?.jpegData(compressionQuality: 0.85)
            }
            let content = ClipboardContent(
                text: textData.flatMap { String(data: $0, encoding: .utf8) }.map { $0.replacingOccurrences(of: "\0", with: "") },
                rtf: rtfData,
                image: imageData.map { ClipboardContent.Representation(type: imageType?.0 ?? .png, data: $0) })
            return content.isEmpty ? .empty : .content(content)
        }
    }

    @MainActor private static func load(_ provider: NSItemProvider, _ type: UTType) -> Task<Data?, Never> {
        let (stream, continuation) = AsyncStream.makeStream(of: Data?.self)
        _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, _ in
            continuation.yield(data)
            continuation.finish()
        }
        return Task { await firstValue(of: stream) }
    }

    @MainActor private static func loadString(_ provider: NSItemProvider) -> Task<Data?, Never> {
        let (stream, continuation) = AsyncStream.makeStream(of: Data?.self)
        _ = provider.loadObject(ofClass: String.self) { string, _ in
            continuation.yield(string.map { Data($0.utf8) })
            continuation.finish()
        }
        return Task { await firstValue(of: stream) }
    }

    private static func firstValue(of stream: AsyncStream<Data?>) async -> Data? {
        for await value in stream { return value }
        return nil
    }
}
