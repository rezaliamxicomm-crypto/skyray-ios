import UIKit
import SkyRayCore

/// The first launch: what the customer copied in the bot (4.0.0: the subscription's token, no address) — or, on a
/// link from before, what the landing page copied — is on the clipboard, so the app can add the account by itself.
///
/// A web address can be told without reading it (detectPatterns: no banner), and is read as before. Anything else
/// cannot: it has to be read to know, and the system asks the customer first. So that is done once for each thing
/// copied (the clipboard's change count, kept across launches) — on a new phone, and on a phone whose subscription
/// has ended, which looks too (AppModel.onActive); there a web address is read once for each thing copied as well.
enum ClipboardImport {
    private static let seenKey = "clipboard.seen.change"

    /// Returns false when the clipboard handed nothing over (the caller retries once after a moment).
    @MainActor
    static func attempt(model: AppModel) async -> Bool {
        let pasteboard = UIPasteboard.general
        guard pasteboard.hasStrings || pasteboard.hasURLs else { return false }
        let patterns = await detectedPatterns(pasteboard)
        let address = patterns?.contains(\.probableWebURL) ?? true      // not told: read, as before
        if !address || model.hasSubscription {
            let change = pasteboard.changeCount
            guard UserDefaults.standard.object(forKey: seenKey) as? Int != change else { return true }
            UserDefaults.standard.set(change, forKey: seenKey)
        }
        guard let text = pasteboard.string ?? pasteboard.url?.absoluteString else { return !address }   // "Don't Allow Paste": not asked a second time
        guard let link = EthaLink.extract(from: text) else { return true }
        await model.importFromClipboard(link)
        return true
    }

    @MainActor
    private static func detectedPatterns(_ pasteboard: UIPasteboard) async -> Set<PartialKeyPath<UIPasteboard.DetectedValues>>? {
        await withCheckedContinuation { continuation in
            pasteboard.detectPatterns(for: [\.probableWebURL]) { result in
                switch result {
                case .success(let set): continuation.resume(returning: set)
                case .failure: continuation.resume(returning: nil)
                }
            }
        }
    }
}
