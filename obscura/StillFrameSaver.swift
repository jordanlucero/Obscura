import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Saves still frames grabbed from a system camera, as JPEG, to the Photos library or to a folder the user picked (remembered as a security-scoped bookmark).
enum StillFrameSaver {
    enum SaveError: LocalizedError {
        case photosAccessDenied
        case encodingFailed
        case noFolder
        case noFrame

        var errorDescription: String? {
            switch self {
            case .photosAccessDenied: "Obscura doesn't have permission to add photos to your library. You can allow it in Settings > Privacy & Security > Photos."
            case .encodingFailed: "The frame couldn't be encoded."
            case .noFolder: "The folder for still frames is no longer available. Choose a folder in Obscura's settings."
            case .noFrame: "The camera didn't deliver a frame."
            }
        }
    }

    // MARK: Saving

    @concurrent
    nonisolated static func saveToPhotos(_ image: CGImage) async throws {
        guard let data = jpegData(from: image) else { throw SaveError.encodingFailed }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw SaveError.photosAccessDenied }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: data, options: nil)
        }
    }

    @concurrent
    nonisolated static func save(_ image: CGImage, toFolder folder: URL) async throws {
        guard let data = jpegData(from: image) else { throw SaveError.encodingFailed }
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }

        let destination = uniqueFileURL(in: folder, date: .now)
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: destination, options: [], error: &coordinationError) { url in
            do {
                try data.write(to: url, options: .withoutOverwriting)
            } catch {
                writeError = error
            }
        }
        if let error = coordinationError ?? writeError { throw error }
    }

    // MARK: Folder Bookmarks

    /// Bookmark for a folder chosen with `fileImporter`. Call while the URL's security scope is accessible.
    nonisolated static func makeBookmark(for folder: URL) throws -> Data {
        let accessing = folder.startAccessingSecurityScopedResource()
        defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        return try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        #else
        return try folder.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        #endif
    }

    /// The folder a bookmark points to, and whether the bookmark should be recreated.
    nonisolated static func resolveBookmark(_ bookmark: Data) -> (url: URL, isStale: Bool)? {
        var isStale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = .withSecurityScope
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            return nil
        }
        return (url, isStale)
    }

    // MARK: Helpers

    nonisolated private static func jpegData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// "Capture 2026-12-01 at 16.43.12.jpg", with " 2", " 3", … added if that name is taken.
    nonisolated private static func uniqueFileURL(in folder: URL, date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "Capture \(formatter.string(from: date))"
        var candidate = folder.appending(path: "\(base).jpg")
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
            candidate = folder.appending(path: "\(base) \(counter).jpg")
            counter += 1
        }
        return candidate
    }
}
