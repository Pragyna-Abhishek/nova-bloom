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

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(\.managedObjectContext, persistenceController.container.viewContext)
        }
    }
}
