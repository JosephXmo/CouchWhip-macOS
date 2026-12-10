import Foundation

/// RC003 v1 IMA stream. Feed notifications in delivery order, once per peripheral.
struct ATVVVoiceDecoder {
    static let control = "AB5E0004-5A21-4F05-BC7D-AF01F617B664"
    static let audio = "AB5E0003-5A21-4F05-BC7D-AF01F617B664"

    private(set) var frameBytes: Int?
    private(set) var streaming = false
    private var pending = [UInt8]()
    private var predictor = 0
    private var index = 0

    mutating func stop() {
        streaming = false
        pending.removeAll(keepingCapacity: true)
        predictor = 0
        index = 0
    }

    mutating func notification(_ uuid: String, _ bytes: Data) -> [Int16] {
        if uuid == Self.control {
            let fields = Array(bytes)
            switch fields.first {
            case 0x0b:
                stop()
                frameBytes = nil
                if fields.count >= 7, fields[1] == 1, fields[4] & 2 != 0 {
                    let length = Int(fields[5]) << 8 | Int(fields[6])
                    if length > 0 { frameBytes = length }
                }
            case 0x04:
                stop()
                // RC003's observed start packet selects the 16 kHz codec (02).
                streaming = fields.count >= 3 && fields[2] == 2 && frameBytes != nil
            case 0x00, 0x0a:
                // No sync notification was present in either capture. Until its
                // layout is verified, resume at the next independently reset stream.
                stop()
            default: break
            }
            return []
        }
        guard uuid == Self.audio, streaming, let frameBytes else { return [] }
        var samples = [Int16]()
        for byte in bytes {
            pending.append(byte)
            if pending.count == frameBytes {
                for packed in pending {
                    samples.append(decode(Int(packed >> 4)))
                    samples.append(decode(Int(packed & 15)))
                }
                pending.removeAll(keepingCapacity: true)
            }
        }
        return samples
    }

    private mutating func decode(_ nibble: Int) -> Int16 {
        let step = Self.steps[index]
        var delta = step >> 3
        if nibble & 4 != 0 { delta += step }
        if nibble & 2 != 0 { delta += step >> 1 }
        if nibble & 1 != 0 { delta += step >> 2 }
        predictor = Int(Int16(clamping: predictor + (nibble & 8 == 0 ? delta : -delta)))
        index = min(88, max(0, index + Self.adjust[nibble & 7]))
        return Int16(predictor)
    }

    private static let adjust = [-1, -1, -1, -1, 2, 4, 6, 8]
    private static let steps = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544,
        598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707,
        1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871,
        5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
    ]
}
