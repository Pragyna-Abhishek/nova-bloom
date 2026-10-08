//
//  DeviceCapabilities.swift
//  Nova Bloom
//
//  Hardware identification and runtime-measured capture capabilities.
//  Behavior should branch on these measurements, never on the model name.
//

import Foundation
import UIKit
import AVFoundation

struct DeviceCapabilities {
    let hardwareIdentifier: String
    let osVersion: String
    let appVersion: String
    let physicalMemoryMB: Int

    static var current: DeviceCapabilities {
        DeviceCapabilities(hardwareIdentifier: hardwareIdentifier(),
                           osVersion: UIDevice.current.systemVersion,
                           appVersion: appVersion(),
                           physicalMemoryMB: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576))
    }

    /// e.g. "iPhone17,1" (iPhone 16 Pro).
    static func hardwareIdentifier() -> String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        let id = mirror.children.reduce(into: "") { result, element in
            if let value = element.value as? Int8, value != 0 {
                result.append(Character(UnicodeScalar(UInt8(value))))
            }
        }
        // Simulator reports the host arch; use the simulated model if present.
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? id
    }

    static func appVersion() -> String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }

    /// Apple ProRAW is available on this output (false on e.g. iPhone SE). Read on the session queue.
    static func supportsAppleProRAW(output: AVCapturePhotoOutput) -> Bool {
        output.isAppleProRAWSupported
    }

    static func activeFormatInfo(device: AVCaptureDevice, output: AVCapturePhotoOutput) -> ActiveFormatInfo {
        let format = device.activeFormat
        let dims = format.formatDescription.dimensions
        let rawTypes = output.availableRawPhotoPixelFormatTypes
        return ActiveFormatInfo(width: Int(dims.width),
                                height: Int(dims.height),
                                minISO: Double(format.minISO),
                                maxISO: Double(format.maxISO),
                                minExposure: format.minExposureDuration.seconds,
                                maxExposure: format.maxExposureDuration.seconds,
                                availableRawFormats: rawTypes,
                                proRAWFormats: rawTypes.filter { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) },
                                maxPhotoDimensions: format.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" })
    }

    /// Exposure limits of every format of every back camera (wide, ultra wide, telephoto), without
    /// switching the active format. Whether a format delivers Bayer RAW can only be read from the photo
    /// output while that format is active, so only the active format's RAW types are in `ActiveFormatInfo`.
    static func formatSurvey() -> [FormatSurveyEntry] {
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera]
        let session = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back)
        var entries: [FormatSurveyEntry] = []
        for device in session.devices {
            for format in device.formats {
                let dims = format.formatDescription.dimensions
                entries.append(FormatSurveyEntry(camera: device.localizedName,
                                                 width: Int(dims.width), height: Int(dims.height),
                                                 minExposure: format.minExposureDuration.seconds,
                                                 maxExposure: format.maxExposureDuration.seconds,
                                                 minISO: Double(format.minISO), maxISO: Double(format.maxISO),
                                                 maxPhotoDimensions: format.supportedMaxPhotoDimensions.map { "\($0.width)x\($0.height)" },
                                                 fieldOfView: Double(format.videoFieldOfView),
                                                 binned: format.isVideoBinned,
                                                 active: format == device.activeFormat))
            }
        }
        return entries
    }
}
