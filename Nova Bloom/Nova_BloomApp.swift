//
//  Nova_BloomApp.swift
//  Nova Bloom
//
//  Created by Abhi Titty on 11/17/25.
//

import SwiftUI

@main
struct Nova_BloomApp: App {
    let persistenceController = PersistenceController.shared
    /// App-level processing queue (Phase 7); injected with `.environmentObject` so it survives
    /// navigation and keeps processing while the user shoots or leaves the app.
    @StateObject private var processingQueue: ProcessingQueue

    init() {
        FrameStore.migrateToRelativePaths(in: persistenceController.container.viewContext)
        _processingQueue = StateObject(wrappedValue: ProcessingQueue(context: PersistenceController.shared.container.viewContext))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(context: persistenceController.container.viewContext)
                .environment(\.managedObjectContext, persistenceController.container.viewContext)
                .environmentObject(processingQueue)
        }
    }
}
