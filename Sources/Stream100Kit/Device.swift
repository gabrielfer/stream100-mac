import CStream100
import Foundation

public enum ControlEvent: Equatable, Sendable {
    case turn(knob: Int, steps: Int)
    case knob(Int, down: Bool)
    case button(Int, down: Bool)
}

public typealias Latency = s100_latency_t
public typealias Stats = s100_stats_t

/// Connection to the device. The callbacks run on the USB thread.
public final class Device: @unchecked Sendable {
    public var onEvent: ((ControlEvent) -> Void)?
    public var onConnection: ((Bool) -> Void)?
    /// The panel went blank because sending fell behind; everything must be redrawn.
    public var onRepaint: (() -> Void)?
    /// Time to build the next frame (the answer to `requestSlot`).
    public var onSlot: (() -> Void)?
    private var handle: OpaquePointer?
    private var previous: [UInt8]?

    private let open: s100_open_cb?
    public init() { open = nil }
    /// For the tests: a device that is not on the USB.
    init(open: @escaping s100_open_cb) { self.open = open }
    public func start() {
        guard handle == nil else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        handle = s100_start(open, { ctx, report, n in
            Unmanaged<Device>.fromOpaque(ctx!).takeUnretainedValue().decode(Array(UnsafeBufferPointer(start: report, count: Int(n))))
        }, { ctx, state in
            let d = Unmanaged<Device>.fromOpaque(ctx!).takeUnretainedValue()
            if state == 2 { d.onRepaint?(); return }
            if state == 3 { d.onSlot?(); return }
            d.previous = nil
            d.onConnection?(state == 1)
        }, me)
    }
    public func stop() { if let handle { s100_stop(handle) }; handle = nil }
    public func send(_ ops: [UInt8], since: UInt64 = 0) { if let handle { _ = s100_send(handle, ops, UInt32(ops.count), since) } }
    public func send(_ messages: [[UInt8]]) { messages.forEach { send($0) } }
    public func requestSlot() { if let handle { s100_want(handle) } }
    public func clearQueue() { if let handle { s100_clear(handle) } }
    public var pending: Int { handle.map { Int(s100_pending($0)) } ?? 0 }
    public func takeLatency() -> Latency { handle.map { s100_take_latency($0) } ?? Latency() }
    public var stats: Stats { handle.map { s100_stats($0) } ?? Stats() }

    func decode(_ r: [UInt8]) {
        defer { previous = r }
        guard let p = previous, r.count >= 11 else { return }
        for i in 0..<4 {
            let pos = { (b: [UInt8]) in Int16(bitPattern: UInt16(b[3 + i * 2]) | UInt16(b[4 + i * 2]) << 8) }
            let d = pos(r) &- pos(p)
            if d != 0 { onEvent?(.turn(knob: i, steps: Int(d))) }
            let changed = r[1] ^ p[1]
            if changed & (1 << i) != 0 { onEvent?(.knob(i, down: r[1] & (1 << i) != 0)) }
            if changed & (0x10 << i) != 0 { onEvent?(.button(i, down: r[1] & (0x10 << i) != 0)) }
        }
    }
}
