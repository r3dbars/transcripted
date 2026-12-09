import Bootstrap
import Darwin
import Foundation
import Security

/// The capture keyboard is launched by IMKit. A named Mach port in the login
/// session lets it contact the app without a background agent. The kernel
/// stamps each received message with its sender's audit token.
public enum GhostBrainMachTransport {
    public static let service = TildeProductProfile.current.appBundleIdentifier + ".writing-capture"
    public static let secretByteCount = 32

    public enum MessageID: Int32, Sendable {
        case open = 1
        case record = 2
        case reply = 3
    }

    public struct Message: Sendable {
        public let id: MessageID
        public let body: Data
        public let sender: Data
        public let reply: ReplyRight?
    }

    /// Mach transfers exactly one send-once right to the receiver.
    public final class ReplyRight: @unchecked Sendable {
        private let lock = NSLock()
        private var port: mach_port_t

        fileprivate init(_ port: mach_port_t) { self.port = port }

        deinit {
            if port != nullPort { mach_port_deallocate(mach_task_self_, port) }
        }

        public func send(_ body: Data) {
            lock.withLock {
                guard port != nullPort else { return }
                if !GhostBrainMachTransport.send(
                    body, id: .reply, to: port, disposition: MACH_MSG_TYPE_MOVE_SEND_ONCE,
                    receiveReplyOn: nullPort, timeout: 0
                ) {
                    mach_port_deallocate(mach_task_self_, port)
                }
                port = nullPort
            }
        }
    }

    public struct PeerIdentity: @unchecked Sendable {
        private let requirement: SecRequirement

        public init?(signingIdentifier: String) {
            var own: SecCode?
            var staticCode: SecStaticCode?
            var info: CFDictionary?
            guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
                  SecCodeCopyStaticCode(own, [], &staticCode) == errSecSuccess, let staticCode,
                  SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                  let info = info as? [CFString: Any],
                  let team = info[kSecCodeInfoTeamIdentifier] as? String, !team.isEmpty else { return nil }
            self.init(requirement: """
                identifier "\(signingIdentifier)" and anchor apple generic and certificate leaf[subject.OU] = "\(team)"
                """)
        }

        public init?(requirement text: String) {
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
                  let requirement else { return nil }
            self.requirement = requirement
        }

        public func matches(_ sender: Data) -> Bool {
            var code: SecCode?
            guard SecCodeCopyGuestWithAttributes(
                nil, [kSecGuestAttributeAudit: sender] as CFDictionary, [], &code
            ) == errSecSuccess, let code else { return false }
            return SecCodeCheckValidity(code, .noNetworkAccess, requirement) == errSecSuccess
        }
    }

    public static func listen(service: String) -> mach_port_t? {
        resolveService(service, using: bootstrap_check_in)
    }

    public static func connect(service: String) -> mach_port_t? {
        resolveService(service, using: bootstrap_look_up)
    }

    private static func resolveService(
        _ service: String,
        using resolve: (mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>) -> kern_return_t
    ) -> mach_port_t? {
        var bootstrap = nullPort
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bootstrap) == KERN_SUCCESS,
              bootstrap != nullPort else { return nil }
        defer { releaseSend(bootstrap) }

        var port: mach_port_t = nullPort
        let status = service.withCString { resolve(bootstrap, $0, &port) }
        return status == KERN_SUCCESS ? port : nil
    }

    public static func releaseReceive(_ port: mach_port_t) {
        mach_port_mod_refs(mach_task_self_, port, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), -1)
    }

    public static func releaseSend(_ port: mach_port_t) {
        mach_port_deallocate(mach_task_self_, port)
    }

    public static func exchange(
        _ body: Data, id: MessageID, with service: mach_port_t, deadline: DispatchTime
    ) -> Message? {
        var replyPort: mach_port_t = nullPort
        guard mach_port_allocate(mach_task_self_, mach_port_right_t(MACH_PORT_RIGHT_RECEIVE), &replyPort) == KERN_SUCCESS
        else { return nil }
        defer { releaseReceive(replyPort) }
        guard send(body, id: id, to: service, disposition: MACH_MSG_TYPE_COPY_SEND,
                   receiveReplyOn: replyPort, timeout: millisecondsRemaining(until: deadline)),
              let reply = receive(on: replyPort, expectingReplyRight: false, timeout: millisecondsRemaining(until: deadline)),
              reply.id == .reply else { return nil }
        return reply
    }

    public static func receiveRequest(on port: mach_port_t) -> Message? {
        receive(on: port, expectingReplyRight: true, timeout: 0)
    }

    private static let nullPort = mach_port_t(MACH_PORT_NULL)
    private static let headerSize = MemoryLayout<mach_msg_header_t>.size
    private static let bodyOffset = headerSize + MemoryLayout<UInt32>.size
    private static let maxBody = GhostBrainRequest.maximumWireBytes + secretByteCount
    private static let trailerSize = MemoryLayout<mach_msg_audit_trailer_t>.size

    private static func send(
        _ body: Data, id: MessageID, to port: mach_port_t, disposition: Int32,
        receiveReplyOn: mach_port_t, timeout: mach_msg_timeout_t
    ) -> Bool {
        guard body.count <= maxBody else { return false }
        let byteCount = aligned(bodyOffset + body.count)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: MemoryLayout<UInt64>.alignment)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: byteCount)
        let header = buffer.bindMemory(to: mach_msg_header_t.self, capacity: 1)
        let localDisposition = receiveReplyOn == nullPort ? 0 : UInt32(MACH_MSG_TYPE_MAKE_SEND_ONCE) << 8
        header.pointee = mach_msg_header_t(
            msgh_bits: UInt32(disposition) | localDisposition,
            msgh_size: mach_msg_size_t(byteCount),
            msgh_remote_port: port,
            msgh_local_port: receiveReplyOn,
            msgh_voucher_port: nullPort,
            msgh_id: id.rawValue
        )
        buffer.storeBytes(of: UInt32(body.count), toByteOffset: headerSize, as: UInt32.self)
        body.copyBytes(to: buffer.advanced(by: bodyOffset).assumingMemoryBound(to: UInt8.self), count: body.count)
        return mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(byteCount), 0,
                        nullPort, timeout, nullPort) == MACH_MSG_SUCCESS
    }

    private static func receive(
        on port: mach_port_t, expectingReplyRight: Bool, timeout: mach_msg_timeout_t
    ) -> Message? {
        let capacity = aligned(bodyOffset + maxBody) + trailerSize
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: MemoryLayout<UInt64>.alignment)
        defer { buffer.deallocate() }
        let header = buffer.bindMemory(to: mach_msg_header_t.self, capacity: 1)
        // MACH_RCV_TRAILER_ELEMENTS(MACH_RCV_TRAILER_AUDIT).
        let auditTrailer = mach_msg_option_t(MACH_RCV_TRAILER_AUDIT << 24)
        let options = MACH_RCV_MSG | MACH_RCV_TIMEOUT | auditTrailer
        guard mach_msg(header, options, 0, mach_msg_size_t(capacity), port, timeout, nullPort) == MACH_MSG_SUCCESS
        else { return nil }

        let value = header.pointee
        let size = Int(value.msgh_size)
        let remoteDisposition = value.msgh_bits & UInt32(MACH_MSGH_BITS_REMOTE_MASK)
        let expectedDisposition = expectingReplyRight ? UInt32(MACH_MSG_TYPE_PORT_SEND_ONCE) : 0
        guard value.msgh_bits & MACH_MSGH_BITS_COMPLEX == 0,
              value.msgh_voucher_port == nullPort,
              remoteDisposition == expectedDisposition,
              (value.msgh_remote_port != nullPort) == expectingReplyRight,
              size >= bodyOffset, aligned(size) + trailerSize <= capacity,
              let id = MessageID(rawValue: value.msgh_id) else {
            mach_msg_destroy(header)
            return nil
        }
        let count = Int(buffer.load(fromByteOffset: headerSize, as: UInt32.self))
        let trailer = buffer.load(fromByteOffset: aligned(size), as: mach_msg_audit_trailer_t.self)
        guard count <= maxBody, size == aligned(bodyOffset + count),
              trailer.msgh_trailer_type == MACH_MSG_TRAILER_FORMAT_0,
              trailer.msgh_trailer_size >= trailerSize else {
            mach_msg_destroy(header)
            return nil
        }
        let sender = withUnsafeBytes(of: trailer.msgh_audit) { Data($0) }
        return Message(
            id: id, body: Data(bytes: buffer.advanced(by: bodyOffset), count: count), sender: sender,
            reply: expectingReplyRight ? ReplyRight(value.msgh_remote_port) : nil
        )
    }

    private static func aligned(_ size: Int) -> Int {
        // Mach message sizes and trailer offsets are aligned to four bytes.
        (size + 3) & ~3
    }

    private static func millisecondsRemaining(until deadline: DispatchTime) -> mach_msg_timeout_t {
        let now = DispatchTime.now().uptimeNanoseconds
        guard deadline.uptimeNanoseconds > now else { return 0 }
        return mach_msg_timeout_t(clamping: (deadline.uptimeNanoseconds - now) / 1_000_000)
    }
}
