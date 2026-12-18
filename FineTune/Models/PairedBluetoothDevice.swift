// FineTune/Models/PairedBluetoothDevice.swift
import AppKit

/// A paired Bluetooth audio device that has no CoreAudio output right now: either
/// disconnected, or linked to the Mac without being its audio route (AirPods held by
/// an iPhone show up this way). These devices are not visible in the CoreAudio HAL.
struct PairedBluetoothDevice: Identifiable, Hashable {
    /// MAC address string "XX:XX:XX:XX:XX:XX" — stable identity across sessions
    let id: String
    let name: String
    let icon: NSImage?

    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    /// Whether `audioDeviceUID` is this device's CoreAudio UID. Bluetooth UIDs start
    /// with the MAC ("38-EC-0D-…:output") while IOBluetooth formats it "38-ec-0d-…",
    /// so compare hex digits only.
    func matches(audioDeviceUID uid: String) -> Bool {
        Self.mac(id, matchesAudioDeviceUID: uid)
    }

    static func mac(_ mac: String, matchesAudioDeviceUID uid: String) -> Bool {
        let macHex = mac.lowercased().filter(\.isHexDigit)
        let uidHex = uid.lowercased().filter(\.isHexDigit)
        return macHex.count == 12 && uidHex.hasPrefix(macHex)
    }
}
