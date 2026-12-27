//
//  LMS_StreamTestApp.swift
//  LMS_StreamTest
//
//  Created by Eric Miller on 5/31/25.
//

import SwiftUI
import os.log

@main
struct LMS_StreamTestApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        #if DEBUG || TESTFLIGHT
        let logger = OSLog(subsystem: "com.lmsstream", category: "App")
        // AUTO-UNLOCK ICON PACK FOR TESTFLIGHT/DEBUG BUILDS
        PurchaseManager.shared.simulatePurchase(.iconPack)
        os_log(.debug, log: logger, "🧪 TESTFLIGHT: Icon Pack auto-unlocked for testing")
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
