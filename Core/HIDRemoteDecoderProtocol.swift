import Foundation

/// One ordered stream from one physical device per XPC connection.
/// The host owns IOHID access. Each reply encodes an array of normalized RemoteInput events.
@objc(CouchWhipHIDRemoteDecoderProtocol)
public protocol HIDRemoteDecoderProtocol {
    func describe(reply: @escaping (Int, Data) -> Void)
    func decode(reportID: Int, bytes: Data, reply: @escaping (Data?, String?) -> Void)
    /// Optional for mixed-version providers. A reported transport gap invalidates codec state.
    @objc optional func decodeGATT(characteristic: String, bytes: Data, afterGap: Bool,
                                   reply: @escaping (Data?, String?) -> Void)
    func endInput(reply: @escaping (Data?, String?) -> Void)
}
