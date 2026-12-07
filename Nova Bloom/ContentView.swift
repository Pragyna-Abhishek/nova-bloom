//
//  ContentView.swift
//  Nova Bloom
//
//  Created by Abhi Titty on 11/17/25.
//

import SwiftUI
import CoreData
import ImageIO
import UIKit

struct ContentView: View {
    @Environment(\.managedObjectContext) private var viewContext

    @StateObject private var cameraManager: CameraManager
    @State private var showingSettings = false
    @State private var showingGallery = false
    @State private var showingPhotosNotice = false
    @EnvironmentObject private var queue: ProcessingQueue

    init(context: NSManagedObjectContext = PersistenceController.shared.container.viewContext) {
        _cameraManager = StateObject(wrappedValue: CameraManager(context: context))
    }

    var body: some View {
        NavigationView {
            ZStack {
                CameraPreview(manager: cameraManager)
                    .ignoresSafeArea()
                    .onAppear {
                        cameraManager.startSession()
                        // Camera behaviour: a saved burst is stacked automatically (Settings > Process automatically).
                        let jobs = queue
                        cameraManager.onBurstFinished = { burst in
                            guard AutoProcessPolicy.shouldProcess(burst) else { return }
                            jobs.enqueue(burstID: burst.id, settings: .default)
                        }
                        PhotosExport.requestAuthorizationIfNeeded()
                    }
                    .onDisappear {
                        cameraManager.stopSession()
                    }

                VStack {
                    HStack {
                        Button(action: { showingSettings = true }) {
                            Image(systemName: "gearshape.fill")
                                .padding(10)
                                .background(Color.black.opacity(0.35))
                                .clipShape(Circle())
                        }
                        Spacer()
                        Button(action: { showingGallery = true }) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .padding(10)
                                .background(Color.black.opacity(0.35))
                                .clipShape(Circle())
                        }
                    }
                    .padding(.horizontal)
                    .padding(.top, 48)

                    Spacer()

                    if cameraManager.diagnosticsMode, !cameraManager.isBursting {
                        Button(action: { cameraManager.diagnosticsMode = false }) {
                            VStack(spacing: 2) {
                                Text(DiagnosticsArming.badge)
                                    .font(.subheadline.weight(.semibold))
                                Text(DiagnosticsArming.badgeHint)
                                    .font(.caption2)
                            }
                            .foregroundColor(.black)
                            .padding(8)
                            .background(Color.yellow)
                            .cornerRadius(8)
                        }
                    }
                    if cameraManager.isBursting, let warning = cameraManager.exposureWarning {
                        Text(warning)
                            .font(.caption)
                            .foregroundColor(.orange)
                            .padding(6)
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(6)
                    }
                    if let left = cameraManager.countdown {
                        Text("\(left)")
                            .font(.system(size: 96, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundColor(.white)
                            .shadow(radius: 6)
                        Text("Starting in \(left) s. Tap the shutter to cancel")
                            .font(.caption)
                            .padding(6)
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(6)
                    } else if cameraManager.isSavingBurst {
                        Text("Saving…")
                            .font(.subheadline)
                            .padding(8)
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(8)
                    }
                    if cameraManager.isBursting {
                        Text(cameraManager.burstProgress.isEmpty ? " " : cameraManager.burstProgress)
                            .font(.subheadline.monospacedDigit())
                            .padding(8)
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(8)
                    } else if cameraManager.captureProRAW && cameraManager.proRAWSupported {
                        Text("ProRAW burst (experimental)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.yellow)
                            .padding(6)
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(6)
                    }

                    ZStack {
                    HStack {
                        LatestPhotoBadge(job: queue.jobs.last) { showingGallery = true }
                        Spacer()
                    }
                    .padding(.leading, 28)
                    HStack {
                        Spacer()
                        Button(action: {
                            // The red shutter stops a running burst (keeps the frames taken so far).
                            // During the self-timer a tap cancels it.
                            if cameraManager.isBursting {
                                cameraManager.stopBurst()
                            } else {
                                cameraManager.shutterPressed()
                            }
                        }) {
                            Circle()
                                .strokeBorder(Color.white, lineWidth: 4)
                                .frame(width: 78, height: 78)
                                .overlay(
                                    Circle()
                                        .fill(cameraManager.isBursting ? Color.red : Color.white)
                                        .frame(width: 64, height: 64)
                                )
                        }
                        .disabled(cameraManager.isSavingBurst)
                        .opacity(cameraManager.isSavingBurst ? 0.4 : 1)
                        Spacer()
                    }
                    }
                    .padding(.bottom, 36)
                } // VStack
            } // ZStack
            .sheet(isPresented: $showingSettings) {
                SettingsView(manager: cameraManager)
            }
            .sheet(isPresented: $showingGallery) {
                GalleryView()
                    .environment(\.managedObjectContext, cameraManager.currentContext)
            }
            .alert("Photos access is off", isPresented: $showingPhotosNotice,
                   actions: {
                       Button("OK", role: .cancel) {}
                       Button("Open Settings") {
                           if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                       }
                   },
                   message: { Text("Finished photos stay in Nova Bloom (Photos list). Allow adding photos in iOS Settings to have them saved to your library too.") })
            .onReceive(NotificationCenter.default.publisher(for: .photosAccessDenied)) { _ in showingPhotosNotice = true }
            .alert("Not enough storage", isPresented: Binding(get: { cameraManager.storageAlert != nil },
                                                               set: { if !$0 { cameraManager.storageAlert = nil } }),
                   actions: { Button("OK", role: .cancel) {} },
                   message: { Text(cameraManager.storageAlert ?? "") })
            .alert("Diagnostics burst", isPresented: Binding(get: { cameraManager.completionNotice != nil },
                                                             set: { if !$0 { cameraManager.completionNotice = nil } }),
                   actions: { Button("OK", role: .cancel) {} },
                   message: { Text(cameraManager.completionNotice ?? "") })
            .alert("Can't start", isPresented: Binding(get: { cameraManager.startNotice != nil },
                                                        set: { if !$0 { cameraManager.startNotice = nil } }),
                   actions: { Button("OK", role: .cancel) {} },
                   message: { Text(cameraManager.startNotice ?? "") })
            .navigationBarHidden(true)
        }
    }
}

/// Thumbnail of the latest burst on the camera screen: a progress ring while it is processed, the finished
/// photo afterwards; tap opens the Photos list.
private struct LatestPhotoBadge: View {
    let job: ProcessingQueue.Job?
    let action: () -> Void
    @State private var thumbnail: UIImage?

    var body: some View {
        if let job {
            Button(action: action) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.45))
                    if let thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFill()
                    }
                    switch job.state {
                    case .pending, .running:
                        ZStack {
                            Color.black.opacity(0.35)
                            if job.state == .running {
                                ProgressView(value: job.fraction).progressViewStyle(.circular).tint(.white)
                            } else {
                                Image(systemName: "hourglass").foregroundColor(.white)
                            }
                        }
                    case .failed, .cancelled:
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
                    case .completed:
                        EmptyView()
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.8), lineWidth: 1.5))
            }
            .accessibilityLabel("Latest photo")
            .task(id: job.previewURL) { await loadThumbnail(job.previewURL) }
        }
    }

    private func loadThumbnail(_ url: URL?) async {
        guard let url else { thumbnail = nil; return }
        thumbnail = await Task.detached(priority: .utility) { () -> UIImage? in
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 160]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }.value
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(ProcessingQueue(context: PersistenceController.shared.container.viewContext))
    }
}
