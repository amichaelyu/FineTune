// FineTune/Audio/Monitors/BluetoothDeviceMonitor.swift
import AppKit
import IOBluetooth
import os

/// Discovers paired-but-disconnected Bluetooth audio devices and initiates connections.
/// All IOBluetooth interaction is isolated here — no other file imports IOBluetooth.
///
/// All IOBluetooth calls are dispatched to a dedicated serial queue (`btQueue`) to
/// serialize Mach port IPC and avoid the cooperative thread pool used by Task.detached.
@Observable
@MainActor
final class BluetoothDeviceMonitor {

    // MARK: - Published State

    /// Whether the Bluetooth hardware is powered on.
    private(set) var isBluetoothOn: Bool = false

    /// Paired audio BT devices, sorted by name, whether or not they're linked. The
    /// popup hides the ones that already have a CoreAudio output; the rest are either
    /// disconnected or linked without being the audio route (AirPods held by an iPhone).
    private(set) var pairedDevices: [PairedBluetoothDevice] = []

    /// MAC addresses currently in-flight (spinner shown).
    private(set) var connectingIDs: Set<String> = []

    /// Inline error messages keyed by MAC address.
    private(set) var connectionErrors: [String: String] = [:]

    // MARK: - Private

    private let logger = Logger(
        subsystem: "com.finetuneapp.FineTune",
        category: "BluetoothDeviceMonitor"
    )

    /// Dedicated serial queue for all IOBluetooth IPC.
    /// Serializes calls to avoid concurrent Mach port access and provides a stable
    /// thread context (unlike Task.detached which uses the cooperative thread pool).
    private nonisolated static let btQueue = DispatchQueue(label: "com.finetuneapp.bluetooth")

    /// Pending timeout tasks keyed by MAC address.
    private var timeoutTasks: [String: Task<Void, Never>] = [:]

    /// Error auto-clear tasks keyed by MAC address.
    private var errorClearTasks: [String: Task<Void, Never>] = [:]

    /// In-flight refresh task — cancelled on each new refresh to avoid stacking.
    private var refreshTask: Task<Void, Never>?

    /// Counted from when openConnection() returns, which itself can take ~20s.
    private let connectTimeoutSeconds: Double = 30

    // MARK: - A2DP / HFP SDP UUIDs

    private nonisolated(unsafe) static let a2dpSinkUUID = IOBluetoothSDPUUID(uuid16: 0x110B)!
    private nonisolated(unsafe) static let hfpUUID = IOBluetoothSDPUUID(uuid16: 0x111E)!

    // Read from the nonisolated deinit to call removeObserver.
    @ObservationIgnored private nonisolated(unsafe) var powerOnObserver: NSObjectProtocol?
    @ObservationIgnored private nonisolated(unsafe) var powerOffObserver: NSObjectProtocol?

    // MARK: - Lifecycle

    deinit {
        if let powerOnObserver { NotificationCenter.default.removeObserver(powerOnObserver) }
        if let powerOffObserver { NotificationCenter.default.removeObserver(powerOffObserver) }
    }

    func start() {
        powerOnObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("IOBluetoothHostControllerPoweredOnNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }

        powerOffObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("IOBluetoothHostControllerPoweredOffNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }

        refresh()
    }

    // MARK: - Refresh

    /// Rebuilds `pairedDevices` from the current IOBluetooth snapshot.
    /// Call on popup-appear and after any CoreAudio device list change.
    func refresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            let powered = await Self.runOnBTQueue {
                IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
            }
            guard !Task.isCancelled else { return }

            isBluetoothOn = powered

            guard powered else {
                pairedDevices = []
                return
            }

            let rawDevices = await Self.runOnBTQueue {
                Self.fetchPairedAudioDevices()
            }
            guard !Task.isCancelled else { return }

            let devices = rawDevices.map { raw in
                PairedBluetoothDevice(
                    id: raw.mac,
                    name: raw.name,
                    icon: NSImage(
                        systemSymbolName: raw.iconName,
                        accessibilityDescription: raw.name
                    )
                )
            }
            pairedDevices = devices
            logger.debug("Paired BT audio devices: \(devices.count)")
        }
    }

    // MARK: - Connect

    /// Initiates a Bluetooth connection for the given paired device.
    func connect(device: PairedBluetoothDevice) {
        let mac = device.id
        guard !connectingIDs.contains(mac) else { return }

        logger.info("Connecting to \(device.name) (\(mac))")

        connectingIDs.insert(mac)
        connectionErrors.removeValue(forKey: mac)

        Task {
            let result = await Self.runOnBTQueue {
                guard let btDevice = IOBluetoothDevice(addressString: mac) else {
                    return kIOReturnNotFound
                }
                // Already linked but not the audio route (it has no CoreAudio output, or
                // it wouldn't be listed): openConnection() returns success without
                // bringing audio up, so reconnect from scratch.
                if btDevice.isConnected() {
                    Self.dropLink(btDevice)
                }
                return btDevice.openConnection()
            }

            // openConnection() blocks for at most ~20s. AirPods taken over from another
            // Apple device often need longer and keep connecting after it times out, so
            // a timeout means "still connecting", not failure.
            if result != kIOReturnSuccess && result != kIOReturnTimeout {
                logger.error("\(device.name): openConnection failed (IOReturn \(result))")
                finishConnecting(mac: mac, error: "Couldn't connect")
                return
            }

            // openConnection() is asynchronous — success detected when the device
            // appears in CoreAudio and notifyDeviceAppearedInCoreAudio(uid:) is called.
            startConnectTimeout(mac: mac, name: device.name)
        }
    }

    /// Called when a new CoreAudio output device appears. Clears the in-flight state of
    /// the paired device it belongs to, then refreshes so devices that connected on
    /// their own (not via FineTune) drop out of the list too.
    func notifyDeviceAppearedInCoreAudio(uid: String) {
        for mac in connectingIDs where PairedBluetoothDevice.mac(mac, matchesAudioDeviceUID: uid) {
            logger.debug("Device \(mac) connected; clearing in-flight state")
            timeoutTasks[mac]?.cancel()
            timeoutTasks.removeValue(forKey: mac)
            connectingIDs.remove(mac)
        }
        refresh()
    }

    // MARK: - IOBluetooth Queue Helper

    /// Runs a closure on the dedicated Bluetooth serial queue and returns the result.
    /// Bridges DispatchQueue → Swift concurrency via `withCheckedContinuation`.
    private nonisolated static func runOnBTQueue<T: Sendable>(
        _ work: @Sendable @escaping () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            btQueue.async {
                autoreleasepool {
                    continuation.resume(returning: work())
                }
            }
        }
    }

    /// Runs on btQueue. Closes the baseband link and waits (up to 5s) for it to go
    /// down, plus a moment for the device to settle; reconnecting sooner is a no-op.
    private nonisolated static func dropLink(_ device: IOBluetoothDevice) {
        _ = device.closeConnection()
        for _ in 0..<50 where device.isConnected() {
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 1.0)
    }

    // MARK: - Background IOBluetooth Work

    /// Sendable snapshot of a paired device — transfers safely across actor boundaries.
    private struct RawPairedDevice: Sendable {
        let mac: String
        let name: String
        let iconName: String
    }

    /// Runs on btQueue. Returns paired A2DP/HFP devices, sorted by name. Linked devices
    /// are included: AirPods can hold a link to the Mac without being its audio route,
    /// and then they have no CoreAudio device to pick.
    private nonisolated static func fetchPairedAudioDevices() -> [RawPairedDevice] {
        guard let all = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return []
        }

        var result: [RawPairedDevice] = []

        for device in all {
            let mac = device.addressString ?? ""
            guard !mac.isEmpty else { continue }

            let hasA2DP = device.getServiceRecord(for: a2dpSinkUUID) != nil
            let hasHFP = device.getServiceRecord(for: hfpUUID) != nil
            guard hasA2DP || hasHFP else { continue }

            let name = device.name ?? mac
            result.append(RawPairedDevice(mac: mac, name: name, iconName: suggestedIconName(for: name)))
        }

        result.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return result
    }

    /// Pure function — safe to call from any thread.
    private nonisolated static func suggestedIconName(for name: String) -> String {
        if name.contains("AirPods Pro") { return "airpodspro" }
        if name.contains("AirPods Max") { return "airpodsmax" }
        if name.contains("AirPods") { return "airpods.gen3" }
        if name.contains("HomePod mini") { return "homepodmini" }
        if name.contains("HomePod") { return "homepod" }
        if name.contains("Beats") { return "beats.headphones" }
        return "headphones"
    }

    // MARK: - Private Helpers

    private func startConnectTimeout(mac: String, name: String) {
        timeoutTasks[mac]?.cancel()
        timeoutTasks[mac] = Task { [weak self, connectTimeoutSeconds] in
            try? await Task.sleep(for: .seconds(connectTimeoutSeconds))
            guard !Task.isCancelled else { return }
            self?.logger.warning("\(name) connect timeout after \(connectTimeoutSeconds)s")
            self?.finishConnecting(mac: mac, error: "Connection timed out")
        }
    }

    private func finishConnecting(mac: String, error: String?) {
        timeoutTasks[mac]?.cancel()
        timeoutTasks.removeValue(forKey: mac)
        connectingIDs.remove(mac)

        if let error {
            connectionErrors[mac] = error
            scheduleErrorClear(mac: mac)
        }

        refresh()
    }

    private func scheduleErrorClear(mac: String) {
        errorClearTasks[mac]?.cancel()
        errorClearTasks[mac] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.connectionErrors.removeValue(forKey: mac)
        }
    }

}
