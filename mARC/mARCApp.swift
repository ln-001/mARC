//
//  mARCApp.swift
//  mARC
//
//  Created by LN on 27/12/2025.
//

import Foundation
import SwiftUI

@main
struct mARCApp: App {
    init() {
        UserDefaults.standard.removeObject(forKey: "saslUsername")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
