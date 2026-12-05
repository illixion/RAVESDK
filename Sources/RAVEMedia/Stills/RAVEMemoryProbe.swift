/*
 RAVEMedia - Memory and Power Probe

 What a heavy, optional step (a learned fill) asks before it runs: how much
 memory the process may still take before jetsam, and whether the device is on
 power. `os_proc_available_memory()` is the same figure DebugTrace's `_memory`
 reports as headroom.
 */

import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import IOKit.ps
#endif

public enum RAVEMemoryProbe {
    /// Bytes this process can still allocate before the system ends it. A Mac has no such limit:
    /// its free physical memory stands in.
    public static func availableBytes() -> Int {
        #if os(macOS)
        return Int(min(ProcessInfo.processInfo.physicalMemory / 2, UInt64(Int.max)))
        #else
        return Int(os_proc_available_memory())
        #endif
    }

    @MainActor public static func isOnExternalPower() -> Bool {
        #if os(macOS)
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return true }
        return type == kIOPMACPowerKey
        #elseif canImport(UIKit) && !os(tvOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        return UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        #else
        return true
        #endif
    }

    /// Devices that cannot say (the headset's battery is an accessory) count as able.
    @MainActor public static func batteryIsUnknown() -> Bool {
        #if canImport(UIKit) && !os(macOS) && !os(tvOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        return UIDevice.current.batteryState == .unknown
        #else
        return true
        #endif
    }
}
