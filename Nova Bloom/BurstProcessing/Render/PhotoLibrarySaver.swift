//
//  PhotoLibrarySaver.swift
//  Nova Bloom
//
//  Adds a rendered image to the Photos library with add-only authorization
//  (NSPhotoLibraryAddUsageDescription in the target's Info.plist keys).
//

import Foundation
import Photos

enum PhotoLibrarySaver {
    enum SaveError: LocalizedError {
        case denied
        var errorDescription: String? { "Photos access (add only) was not granted." }
    }

    /// Requests add-only access if needed, then creates a photo asset from the file.
    /// Works for HEIC/JPEG/TIFF; the file is copied by Photos, not moved.
    static func save(url: URL) async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        guard status == .authorized || status == .limited else { throw SaveError.denied }
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = false
            request.addResource(with: .photo, fileURL: url, options: options)
        }
    }
}
