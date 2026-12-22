import AudioTapKit
import Foundation
import Testing

@Suite("Multi-Process Browser Tree Resolution & Dynamic Update Tests")
struct ProcessTreeResolverTests {

    @Test("Resolves Chrome parent PID plus Audio Service and Renderer helper child processes")
    func resolvesMultiProcessBrowserTree() throws {
        // Chrome main process (PID 1000) is NOT in CoreAudio list; only its helpers (1001, 1002) play audio.
        let osTree: [ProcessTreeResolver.OSProcessNode] = [
            .init(pid: 1000, parentPID: 1, bundleID: "com.google.Chrome"),
            .init(pid: 1001, parentPID: 1000, bundleID: "com.google.Chrome.helper"),
            .init(pid: 1002, parentPID: 1001, bundleID: nil), // grandchild audio helper without bundleID
            .init(pid: 2000, parentPID: 1, bundleID: "com.apple.Music"),
            .init(pid: 2001, parentPID: 2000, bundleID: nil)
        ]
        let audioProcesses: [HALProcessInfo] = [
            .init(objectID: 301, pid: 1001, parentPID: 1000, bundleID: "com.google.Chrome.helper"),
            .init(objectID: 302, pid: 1002, parentPID: 1001, bundleID: nil),
            .init(objectID: 401, pid: 2001, parentPID: 2000, bundleID: nil)
        ]

        let resolver = ProcessTreeResolver(nodes: osTree)
        let resolved = try resolver.resolve(
            target: .application(bundleID: "com.google.Chrome"),
            audioProcesses: audioProcesses
        )

        #expect(resolved.isExclusive == false)
        #expect(Set(resolved.processObjectIDs) == Set([301, 302]))
        #expect(Set(resolved.matchedPIDs) == Set([1001, 1002]))
    }

    @Test("Resolves .excluding(bundleIDs:) with isExclusive = true including child helpers")
    func resolvesExcludingTarget() throws {
        let osTree: [ProcessTreeResolver.OSProcessNode] = [
            .init(pid: 500, parentPID: 1, bundleID: "company.thebrowser.Browser"),
            .init(pid: 501, parentPID: 500, bundleID: nil)
        ]
        let audioProcesses: [HALProcessInfo] = [
            .init(objectID: 550, pid: 501, parentPID: 500, bundleID: nil),
            .init(objectID: 650, pid: 600, parentPID: 1, bundleID: "com.spotify.client")
        ]

        let resolver = ProcessTreeResolver(nodes: osTree)
        let resolved = try resolver.resolve(
            target: .excluding(bundleIDs: ["company.thebrowser.Browser"]),
            audioProcesses: audioProcesses
        )

        #expect(resolved.isExclusive == true)
        #expect(resolved.processObjectIDs == [550])
    }

    @Test("Dynamic browser helper spawn triggers debounced updateTapProcesses on active session")
    func dynamicHelperSpawnUpdatesTapProcesses() async throws {
        let osTree: [ProcessTreeResolver.OSProcessNode] = [
            .init(pid: 1000, parentPID: 1, bundleID: "com.google.Chrome"),
            .init(pid: 1001, parentPID: 1000, bundleID: "com.google.Chrome.helper"),
            .init(pid: 1002, parentPID: 1000, bundleID: "com.google.Chrome.helper.renderer")
        ]
        let initialProcesses: [HALProcessInfo] = [
            .init(objectID: 301, pid: 1001, parentPID: 1000, bundleID: "com.google.Chrome.helper")
        ]
        let updatedProcesses: [HALProcessInfo] = [
            .init(objectID: 301, pid: 1001, parentPID: 1000, bundleID: "com.google.Chrome.helper"),
            .init(objectID: 302, pid: 1002, parentPID: 1000, bundleID: "com.google.Chrome.helper.renderer")
        ]

        let mock = MockHALBackend(processes: initialProcesses)
        let resolver = ProcessTreeResolver(nodes: osTree)
        let config = TapConfiguration(
            drainInterval: .milliseconds(5),
            processListDebounce: .milliseconds(25)
        )
        let session = AudioTapSession(
            target: .application(bundleID: "com.google.Chrome"),
            configuration: config,
            backend: mock,
            processResolver: resolver
        )

        let updateEventTask = Task { () -> TapEvent? in
            for await event in session.events {
                if case .targetProcessesUpdated = event {
                    return event
                }
            }
            return nil
        }

        try await session.start()

        // New browser tab spawns helper PID 1002 -> notify CoreAudio process list changed
        mock.setProcesses(updatedProcesses)
        mock.triggerProcessListChanged()

        let event = await updateEventTask.value
        await session.stop()

        guard case .targetProcessesUpdated(let pids, let objectIDs) = event else {
            Issue.record("Expected targetProcessesUpdated event, got \(String(describing: event))")
            return
        }
        #expect(Set(pids) == Set([1001, 1002]))
        #expect(Set(objectIDs) == Set([301, 302]))

        let sawHALUpdate = mock.recordedOperations.contains { op in
            if case .updateTapProcesses(_, let ids, let isExclusive) = op {
                return Set(ids) == Set([301, 302]) && isExclusive == false
            }
            return false
        }
        #expect(sawHALUpdate)
        #expect(mock.offHALQueueViolations.isEmpty)
    }
}
