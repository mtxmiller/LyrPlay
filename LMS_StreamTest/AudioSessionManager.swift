// File: AudioSessionManager.swift
// Enhanced with interruption handling integration
import Foundation
import AVFoundation
import UIKit
import os.log

protocol AudioSessionManagerDelegate: AnyObject {
    func audioSessionDidEnterBackground()
    func audioSessionDidEnterForeground()
}

class AudioSessionManager: ObservableObject {
    
    // MARK: - Configuration
    private let logger = OSLog(subsystem: "com.lmsstream", category: "AudioSessionManager")
    private let settings = SettingsManager.shared
    
    // MARK: - Background Management
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    
    // MARK: - Interruption Integration
    var interruptionManager: InterruptionManager?
    
    // MARK: - Delegation
    weak var delegate: AudioSessionManagerDelegate?
    
    // MARK: - Initialization
    init() {
        setupBackgroundObservers()
        setupInterruptionManager()
        #if DEBUG
        os_log(.info, log: logger, "Enhanced AudioSessionManager initialized")
        #endif
    }
    
    // MARK: - Interruption Manager Setup
    private func setupInterruptionManager() {
        interruptionManager = InterruptionManager()
        #if DEBUG
        os_log(.info, log: logger, "✅ Interruption manager stub initialized")
        #endif
    }

    // MARK: - Background Observers
    private func setupBackgroundObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )

        #if DEBUG
        os_log(.info, log: logger, "✅ Background observers configured")
        #endif
    }
    
    @objc private func appDidEnterBackground() {
        os_log(.info, log: logger, "📱 App entering background")
        startBackgroundTask()
        delegate?.audioSessionDidEnterBackground()
    }
    
    @objc private func appWillEnterForeground() {
        os_log(.info, log: logger, "📱 App entering foreground")
        stopBackgroundTask()
        delegate?.audioSessionDidEnterForeground()
        
        // Verify audio session is still properly configured
        verifyAudioSessionAfterForeground()
    }
    
    private func verifyAudioSessionAfterForeground() {
        let audioSession = AVAudioSession.sharedInstance()

        if audioSession.category != .playback {
            os_log(.error, log: logger, "⚠️ Audio session category changed while backgrounded - BASS will handle reconfiguration")
        } else {
            os_log(.info, log: logger, "✅ Audio session maintained proper configuration in background")
        }
    }
    
    // MARK: - Background Task Management
    private func startBackgroundTask() {
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "AVPlayerBackgroundPlayback") {
            os_log(.error, log: self.logger, "⏰ Background task expiring")
            self.stopBackgroundTask()
        }
        os_log(.info, log: logger, "🎯 Background task started")
    }
    
    private func stopBackgroundTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
            os_log(.info, log: logger, "🏁 Background task ended")
        }
    }
    
    // MARK: - Cleanup
    deinit {
        NotificationCenter.default.removeObserver(self)
        stopBackgroundTask()
        #if DEBUG
        os_log(.info, log: logger, "Enhanced AudioSessionManager deinitialized")
        #endif
    }
}

