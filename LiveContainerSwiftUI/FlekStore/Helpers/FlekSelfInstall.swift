//
//  FlekSelfInstall.swift
//  LiveContainerSwiftUI
//
//  Installs FlekDeck's update from inside FlekDeck, where Update would
//  otherwise lead to FlekSt0re (FlekSelfUpdate). FlekSt0re's signing server
//  signs the new version for this iPhone on its stream (FlekSignClient), and
//  iOS installs that over this copy through an itms-services link, which
//  keeps the apps in it. iOS asks first, then waits for FlekDeck to be out of
//  the way before putting the new one in its place: so once its prompt is
//  answered, FlekDeck goes to the Home Screen by itself.
//
//  Update always tries it: only copies FlekSt0re signed are told of updates,
//  or any with the developer preview on. The file is the one FlekSt0re's
//  catalog has for FlekDeck, which FlekSt0re's own install signs too. Where it
//  can't be done, as where FlekSt0re signs it under another bundle ID than
//  this copy's (which iOS would install beside this one, not over it), the
//  failure offers FlekDeck's page on FlekSt0re instead.
//
//  With Preview FlekDeck Update on, Developer Mode can name a file on the
//  server to sign instead, in any copy. That one is installed only on a tap
//  of its own after signing, asked first where it would replace this copy.
//

import Combine
import Foundation
import UIKit

@MainActor
final class FlekSelfInstall: ObservableObject {
    static let shared = FlekSelfInstall()

    enum Phase: Equatable {
        case idle
        /// Finding this iPhone, its stream and the file, and the server
        /// getting ready.
        case preparing
        case signing(done: Int, total: Int)
        case finishing
        /// Handed to iOS, which asks, and installs once FlekDeck has gone to
        /// the Home Screen.
        case installing
        /// Signed for the developer test, which installs only when asked:
        /// from `manifest`, where there is one for that server.
        case signed(FlekSignResult, manifest: URL?)
        case failed(Failure)
    }

    enum Failure: Equatable {
        /// FlekSt0re doesn't know this iPhone, or couldn't be asked.
        case device
        /// It knows the iPhone, with no certificate alive to sign on.
        case stream
        case connection
        case timedOut
        /// Signed as another app than this one, which iOS would install
        /// beside it rather than over it.
        case otherApp(String)
        /// The server's own reason, where it gave one.
        case server(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// Installing hasn't happened: iOS has taken long enough that it may
    /// have been cancelled or refused there, or FlekDeck is back in front
    /// still as itself. Nothing tells FlekDeck which: the time to offer
    /// trying again.
    @Published private(set) var isInstallStalled = false

    private static let stallDelay: UInt64 = 30_000_000_000
    /// Lets iOS's prompt finish going before FlekDeck goes home.
    private static let homeDelay: UInt64 = 500_000_000

    /// How far an install is with iOS, as FlekDeck can tell. iOS's prompt
    /// takes the screen from FlekDeck and gives it back once answered, Install
    /// or Cancel alike; iOS installs over FlekDeck only once it is out of the
    /// way.
    private enum Handoff {
        /// The link is with iOS, its prompt still to come.
        case opened
        /// iOS's prompt has the screen.
        case asking
        /// FlekDeck has gone to the background, where iOS can replace it.
        case away
    }

    private var handoff: Handoff?
    /// Counts installs handed over, so a stall timer outlived by a newer
    /// one does nothing.
    private var handoffCount = 0
    private var watches = Set<AnyCancellable>()

    private init() {
        let center = NotificationCenter.default
        center.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.resignedActive()
                }
            }
            .store(in: &watches)
        center.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.wentAway()
                }
            }
            .store(in: &watches)
        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.becameActive()
                }
            }
            .store(in: &watches)
    }

    // MARK: Whether it can

    /// Developer Mode's file to sign instead of the release.
    nonisolated static let testFileKey = "FlekSelfInstallTestFile"

    /// The file to sign for the developer test: only while the preview is
    /// on, which a real update turns off.
    static var testFile: String? {
        guard FlekSelfUpdate.shared.isPreviewOn else { return nil }
        let file = (UserDefaults.standard.string(forKey: testFileKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return file.isEmpty ? nil : file
    }

    var isBusy: Bool {
        switch phase {
        case .preparing, .signing, .finishing:
            return true
        default:
            return false
        }
    }

    // MARK: Doing it

    func start() {
        guard !isBusy else { return }
        let testFile = Self.testFile
        phase = .preparing
        isInstallStalled = false
        handoff = nil
        Task {
            await run(testFile: testFile)
        }
    }

    /// Back to the start, from an end the user has seen. An install handed
    /// to iOS stays as it is: iOS may still be at it.
    func resetIfOver() {
        switch phase {
        case .signed, .failed:
            phase = .idle
        default:
            break
        }
    }

    /// Signs Developer Mode's `testFile`, or else the catalog's FlekDeck.
    private func run(testFile: String?) async {
        guard let device = await deviceNumber() else {
            return fail(.device)
        }
        guard let record = await FlekDeviceRecord.fetch(number: device) else {
            return fail(.connection)
        }
        guard let stream = record.streamID else {
            return fail(.stream)
        }
        let file: String
        if let testFile {
            file = testFile
        } else if let catalogFile = await FlekSelfUpdate.catalogFile() {
            file = catalogFile
        } else {
            return fail(.connection)
        }
        let isTest = testFile != nil
        let result: FlekSignResult
        do {
            result = try await FlekSignClient.sign(file: file, stream: stream, device: device) { [weak self] step in
                self?.take(step)
            }
        } catch FlekSignError.timedOut {
            return fail(.timedOut)
        } catch FlekSignError.refused(let reason) {
            return fail(.server(reason))
        } catch {
            return fail(.connection)
        }
        // A file the server gave no bundle ID for is taken to be this copy's.
        let bundleID = result.bundleID ?? Bundle.main.bundleIdentifier ?? ""
        let manifest = FlekSignServer.manifest(
            app: FlekSelfUpdate.catalogID, stream: stream, file: result.file, bundleID: bundleID)
        if isTest {
            phase = .signed(result, manifest: manifest)
            return
        }
        if bundleID != Bundle.main.bundleIdentifier {
            return fail(.otherApp(bundleID))
        }
        guard let manifest else {
            return fail(.connection)
        }
        install(from: manifest)
    }

    /// Developer Mode's test, past signing: hands the signed file to iOS.
    /// Whether it would replace this copy is the caller's to ask first.
    func installSigned() {
        guard case .signed(_, let manifest?) = phase else { return }
        install(from: manifest)
    }

    /// FlekSt0re's number for this iPhone: the one kept, or the status
    /// service's answer, asked for once.
    private func deviceNumber() async -> Int? {
        if let number = FlekPremium.deviceNumber {
            return number
        }
        await FlekPremium.refresh()
        return FlekPremium.deviceNumber
    }

    private func take(_ step: FlekSignProgress) {
        guard isBusy else { return }
        switch step {
        case .preparing:
            phase = .preparing
        case .signing(let done, let total):
            phase = .signing(done: done, total: total)
        case .finishing:
            phase = .finishing
        }
    }

    /// Hands the signed file to iOS, which asks whether to install it.
    private func install(from manifest: URL) {
        guard let address = manifest.absoluteString.addingPercentEncoding(withAllowedCharacters: .flekURLUnreserved),
              let link = URL(string: "itms-services://?action=download-manifest&url=\(address)") else {
            return fail(.connection)
        }
        phase = .installing
        isInstallStalled = false
        handoff = .opened
        handoffCount += 1
        let count = handoffCount
        UIApplication.shared.open(link)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.stallDelay)
            guard let self, self.phase == .installing, self.handoffCount == count else { return }
            self.isInstallStalled = true
        }
    }

    private func fail(_ failure: Failure) {
        phase = .failed(failure)
    }

    // MARK: Out of iOS's way

    private func resignedActive() {
        if phase == .installing, handoff == .opened {
            handoff = .asking
        }
    }

    private func wentAway() {
        if phase == .installing, handoff != nil {
            handoff = .away
        }
    }

    private func becameActive() {
        guard phase == .installing, let handoff else { return }
        switch handoff {
        case .opened:
            break
        case .asking:
            // The prompt is answered, and nothing says which way. Home either
            // way: an install goes ahead there, and a cancelled one is told on
            // the way back.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.homeDelay)
                guard let self, self.phase == .installing, self.handoff == .asking else { return }
                Self.goHome()
            }
        case .away:
            // Back in front, still this copy.
            isInstallStalled = true
        }
    }

    /// Sends FlekDeck to the Home Screen, as the Home gesture would.
    private static func goHome() {
        let suspend = #selector(NSXPCConnection.suspend)
        guard UIApplication.shared.responds(to: suspend) else { return }
        _ = UIApplication.shared.perform(suspend)
    }
}
