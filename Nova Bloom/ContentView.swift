//
//  ContentView.swift
//  Nova Bloom
//
//  Created by Abhi Titty on 11/17/25.
//

import SwiftUI
import CoreData

struct ContentView: View {
    @Environment(\.managedObjectContext) private var viewContext

    @StateObject private var cameraManager: CameraManager
    @State private var showingSettings = false
    @State private var showingGallery = false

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

                    if cameraManager.isBursting, let warning = cameraManager.exposureWarning {
                        Text(warning)
                            .font(.caption)
                            .foregroundColor(.orange)
                            .padding(6)
                            .background(Color.black.opacity(0.5))
                            .cornerRadius(6)
                    }
                    if cameraManager.isBursting {
                        Text(cameraManager.burstProgress)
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

                    HStack {
                        Spacer()
                        Button(action: {
                            cameraManager.captureBurst()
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
                        Spacer()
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
            .alert("Not enough storage", isPresented: Binding(get: { cameraManager.storageAlert != nil },
                                                               set: { if !$0 { cameraManager.storageAlert = nil } }),
                   actions: { Button("OK", role: .cancel) {} },
                   message: { Text(cameraManager.storageAlert ?? "") })
            .navigationBarHidden(true)
        }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
    }
}
