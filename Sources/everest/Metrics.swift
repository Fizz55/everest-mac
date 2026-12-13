import CoreAudio
import Darwin
import Foundation
import IOKit

struct MetricsSample: Equatable {
    var cpu: UInt8 = 0
    var gpu: UInt8 = 0
    var disk: UInt8 = 0
    var networkMBs: UInt8 = 0
    /// The same rate unrounded, in bytes per second (the dial takes whole
    /// MB/s, which reads 0 for ordinary browsing; the pad shows kB/s).
    var networkBytesPerSecond: Double = 0
    var ram: UInt8 = 0
    var volumeLevel: UInt8?
}

/// System metrics for the dial display: the same five slots the firmware
/// knows (cpu, gpu, hdd, network MB/s, ram) plus the volume command.
enum Metrics {
    private static var prevCPU: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?
    private static var prevNet: (counters: [String: UInt32], time: Date)?
    private static var smoothed: [Double] = [0, 0, 0, 0, 0]

    private static let lock = NSLock()
    private static var last: (sample: MetricsSample, at: Date)?

    /// The latest sample, taken again only if it is older than `maxAge`.
    /// The keyboard loop (dial gauges) and the DisplayPad thread (live keys)
    /// share it: `sample()` keeps deltas between calls, so two callers
    /// sampling on their own would each see half the CPU time.
    static func latest(maxAge: TimeInterval = 0.4) -> MetricsSample {
        lock.lock()
        defer { lock.unlock() }
        if let last, Date().timeIntervalSince(last.at) < maxAge { return last.sample }
        let s = sample()
        last = (s, Date())
        return s
    }

    static func sample() -> MetricsSample {
        var s = MetricsSample()
        let raw0 = cpuPercent()
        let raw4 = ramPercent()
        let raw2 = diskPercent()
        let raw3 = networkMBs()
        let raw1 = gpuPercent()
        let raw = [raw0, raw1, raw2, raw3, raw4]
        let alpha = 0.4
        for i in 0..<5 {
            smoothed[i] = alpha * raw[i] + (1 - alpha) * smoothed[i]
        }
        s.cpu = clamp(smoothed[0])
        s.gpu = clamp(smoothed[1])
        s.disk = clamp(smoothed[2])
        s.networkMBs = clamp(smoothed[3])
        s.networkBytesPerSecond = smoothed[3] * 1_000_000
        s.ram = clamp(smoothed[4])
        s.volumeLevel = defaultOutputVolume()
        return s
    }

    private static func clamp(_ v: Double) -> UInt8 {
        UInt8(max(0, min(255, v.rounded())))
    }

    // MARK: - CPU

    static func cpuPercent() -> Double {
        var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var info = host_cpu_load_info_data_t()
        let res = withUnsafeMutablePointer(to: &info) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { p in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, p, &size)
            }
        }
        guard res == KERN_SUCCESS else { return 0 }
        let ticks = (user: info.cpu_ticks.0, system: info.cpu_ticks.1, idle: info.cpu_ticks.2, nice: info.cpu_ticks.3)
        defer { prevCPU = ticks }
        guard let prev = prevCPU else { return 0 }
        let du = Double(ticks.user &- prev.user)
        let ds = Double(ticks.system &- prev.system)
        let di = Double(ticks.idle &- prev.idle)
        let dn = Double(ticks.nice &- prev.nice)
        let total = du + ds + di + dn
        guard total > 0 else { return 0 }
        return (du + ds + dn) / total * 100.0
    }

    // MARK: - RAM

    static func ramPercent() -> Double {
        var size = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        var vm = vm_statistics64_data_t()
        let res = withUnsafeMutablePointer(to: &vm) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { p in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, p, &size)
            }
        }
        guard res == KERN_SUCCESS else { return 0 }
        let pageSize = Double(vm_kernel_page_size)
        let active = Double(vm.active_count) * pageSize
        let wired = Double(vm.wire_count) * pageSize
        let compressed = Double(vm.compressor_page_count) * pageSize
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        guard total > 0 else { return 0 }
        return min(100, (active + wired + compressed) / total * 100.0)
    }

    // MARK: - Disk (capacity used, matching the Linux companion)

    static func diskPercent() -> Double {
        var fs = statfs()
        guard statfs("/", &fs) == 0 else { return 0 }
        let total = Double(fs.f_blocks) * Double(fs.f_bsize)
        let free = Double(fs.f_bfree) * Double(fs.f_bsize)
        guard total > 0 else { return 0 }
        return (total - free) / total * 100.0
    }

    // MARK: - Network

    static func networkMBs() -> Double { networkBytesPerSecond() / 1_000_000 }

    /// Bytes in + out per second on the physical interfaces (en0, en1…:
    /// Wi-Fi, Ethernet, Thunderbolt and USB adapters). VPN tunnels (utun)
    /// carry the same traffic again and AirDrop links (awdl, llw) are not
    /// the network, so they are left out. `if_data` counters are 32-bit and
    /// wrap every 4 GB, so the difference is taken per interface with
    /// wrapping arithmetic rather than on a sum.
    static func networkBytesPerSecond() -> Double {
        var counters: [String: UInt32] = [:]
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return 0 }
        defer { freeifaddrs(ifaddrPtr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let ifa = cur.pointee
            if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK), let data = ifa.ifa_data {
                let name = String(cString: ifa.ifa_name)
                if name.hasPrefix("en") {
                    let d = data.assumingMemoryBound(to: if_data.self).pointee
                    counters[name + ".in"] = d.ifi_ibytes
                    counters[name + ".out"] = d.ifi_obytes
                }
            }
            ptr = ifa.ifa_next
        }
        let now = Date()
        defer { prevNet = (counters, now) }
        guard let prev = prevNet else { return 0 }
        let dt = now.timeIntervalSince(prev.time)
        guard dt > 0.2 else { return smoothed[3] * 1_000_000 }
        return Double(bytesMoved(from: prev.counters, to: counters)) / dt
    }

    /// Sum of per-counter differences, each modulo 2³² (a counter that
    /// wrapped since the last sample still gives the right difference; one
    /// that appeared or vanished counts as zero).
    static func bytesMoved(from old: [String: UInt32], to new: [String: UInt32]) -> UInt64 {
        new.reduce(0) { total, entry in
            guard let before = old[entry.key] else { return total }
            return total + UInt64(entry.value &- before)
        }
    }

    // MARK: - Volume

    static func defaultOutputVolume() -> UInt8? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr else { return nil }

        func scalar(element: AudioObjectPropertyElement) -> Float32? {
            var vol = Float32(0)
            var vsize = UInt32(MemoryLayout<Float32>.size)
            var vaddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element)
            guard AudioObjectHasProperty(deviceID, &vaddr) else { return nil }
            guard AudioObjectGetPropertyData(deviceID, &vaddr, 0, nil, &vsize, &vol) == noErr else { return nil }
            return vol
        }

        // Muted reads as 0, as the volume readout should show it.
        var muted = UInt32(0)
        var msize = UInt32(MemoryLayout<UInt32>.size)
        var maddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        if AudioObjectHasProperty(deviceID, &maddr),
           AudioObjectGetPropertyData(deviceID, &maddr, 0, nil, &msize, &muted) == noErr, muted != 0 {
            return 0
        }

        let candidates: [AudioObjectPropertyElement] = [
            kAudioObjectPropertyElementMain, 1, 2,
        ]
        for el in candidates {
            if let v = scalar(element: el) {
                return UInt8(max(0, min(100, Int((v * 100).rounded()))))
            }
        }
        return nil
    }

    // MARK: - GPU (Apple Silicon / Intel via IOAccelerator)

    static func gpuPercent() -> Double {
        var iterator: io_iterator_t = 0
        let match = IOServiceMatching("IOAccelerator")
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(iterator) }
        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer { IOObjectRelease(service); service = IOIteratorNext(iterator) }
            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any],
                  let stats = dict["PerformanceStatistics"] as? [String: Any] else { continue }
            for key in ["Device Utilization %", "GPU Activity(%)", "GPU Core Utilization"] {
                if let v = stats[key] as? Int { return Double(v) }
                if let v = stats[key] as? Double { return v }
            }
        }
        return 0
    }
}

/// Tells the listener when the volume of the default output may have
/// changed: CoreAudio calls back on a volume or mute change of the device
/// and on a switch of the default output, so nothing is read while the
/// volume stays put. The callbacks only raise a flag; the keyboard session
/// reads the volume and sends it from its own thread (one command at a time).
enum VolumeWatcher {
    private static let queue = DispatchQueue(label: "everest.volume-watcher")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var dirty = true
    nonisolated(unsafe) private static var started = false
    /// The device whose volume is watched (only touched on `queue`).
    nonisolated(unsafe) private static var device = AudioObjectID(kAudioObjectUnknown)

    private static let deviceListener: AudioObjectPropertyListenerBlock = { _, _ in markDirty() }
    private static let defaultListener: AudioObjectPropertyListenerBlock = { _, _ in
        follow(defaultOutputDevice())
        markDirty()
    }

    private static func markDirty() {
        lock.lock(); dirty = true; lock.unlock()
        RunLoopWaker.wake()
    }

    /// Starts watching (once per process).
    static func start() {
        lock.lock()
        defer { lock.unlock() }
        guard !started else { return }
        started = true
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, queue, defaultListener)
        queue.async { follow(defaultOutputDevice()) }
    }

    /// True once after each change (and at the start).
    static func takeChange() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let was = dirty
        dirty = false
        return was
    }

    private static func defaultOutputDevice() -> AudioObjectID {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    /// The properties `Metrics.defaultOutputVolume` reads: mute, and the
    /// volume on the main element or the first two channels.
    private static var watched: [AudioObjectPropertyAddress] {
        [kAudioObjectPropertyElementMain, 1, 2].map {
            AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                       mScope: kAudioDevicePropertyScopeOutput, mElement: $0)
        } + [AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
                                        mScope: kAudioDevicePropertyScopeOutput,
                                        mElement: kAudioObjectPropertyElementMain)]
    }

    /// Moves the device listeners to `new` (runs on `queue`).
    private static func follow(_ new: AudioObjectID) {
        guard new != device else { return }
        for var addr in watched where device != kAudioObjectUnknown && AudioObjectHasProperty(device, &addr) {
            AudioObjectRemovePropertyListenerBlock(device, &addr, queue, deviceListener)
        }
        device = new
        for var addr in watched where device != kAudioObjectUnknown && AudioObjectHasProperty(device, &addr) {
            AudioObjectAddPropertyListenerBlock(device, &addr, queue, deviceListener)
        }
    }
}
