// Build this identical driver against each revision. No device, disk or network inputs.
import Foundation
import Darwin
import DuplixCore

@main struct Media {
    static func resident() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        precondition(rc == KERN_SUCCESS)
        return info.resident_size
    }
    static func main() {
        let jpeg = Data(repeating: 137, count: 360_000)
        let audio = Data(repeating: 1, count: 6401)
        let wire = Wire(Profile(service: .qwen))
        let initial = resident()
        let idle = clock()
        Thread.sleep(forTimeInterval: 0.25)
        let idleSeconds = Double(clock() - idle) / Double(CLOCKS_PER_SEC)
        var times = [Double]()
        var peak = resident()
        for _ in 0..<120 {
            let start = DispatchTime.now().uptimeNanoseconds
            autoreleasepool {
                let packets = wire.turn(audio: audio, frame: jpeg)
                precondition(packets.compactMap { $0["image"] as? String }.count == 1)
                precondition(packets.compactMap { $0["audio"] as? String }.count == 3)
                peak = max(peak, resident())
            }
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        }
        Thread.sleep(forTimeInterval: 0.25)
        let final = resident()
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        times.sort()
        let report: [String: Any] = ["frames": times.count, "initial": initial, "peak": usage.ru_maxrss,
            "residentPeak": peak, "drained": final, "idleCpuSeconds": idleSeconds,
            "p50": times[59], "p95": times[113], "max": times[119], "fps": 120_000 / times.reduce(0, +)]
        FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]))
    }
}
