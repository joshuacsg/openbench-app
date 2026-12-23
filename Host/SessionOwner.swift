import Foundation

/// Decides which device has the paired link. It holds no links and reads no
/// clock: the caller passes the time in and acts on the answers.
///
/// It says who should have control. What that is worth depends on who enforces
/// it. Today that is the paired link only, not the engine's video ports.
struct SessionOwner {
    /// From the device's own key, not its name. See DeviceIdentity.
    typealias Device = String
    typealias Instant = ContinuousClock.Instant

    enum Limit {
        static let answer: Duration = .seconds(30)
        static let arrival: Duration = .seconds(5)
        static let comeback: Duration = .seconds(10)
        static let declined: Duration = .seconds(60)
        static let lease: Duration = .milliseconds(750)
    }

    struct Request: Equatable {
        let id: UUID
        let device: Device
        var deadline: Instant
        /// Who was asked. Nil for a device that takes back its own place.
        var from: Device?
    }

    enum Phase: Equatable {
        case free
        /// Nil for a viewer that hasn't said who it is. It can't be asked.
        case owned(Device?)
        case asked(owner: Device, Request)
        /// Approved. The owner keeps control until the other device arrives,
        /// and is nil only if it left in the meantime.
        case moving(owner: Device?, Request)
        /// Its link broke soon after a move, so its place is kept for it.
        case kept(Device, until: Instant)
        /// F25: one device shows the picture and another sends the input.
        case split(picture: Device, control: Device, until: Instant)
        /// Split, but the person can't see what they would be clicking.
        case stalled(picture: Device, control: Device, until: Instant)
        /// The picture device has its place back, but no current picture yet.
        case paused(Device)
    }

    enum Answer: Equatable {
        case prompt
        /// The place was kept for this device. It may arrive now.
        case welcomeBack
        case refused(Refusal)
    }

    enum Refusal: Equatable {
        case unavailable, anotherRequest, declined, replayed
        /// It gave the place away, and may not have heard that the move happened.
        case handedOver
    }

    enum Expiry: Equatable {
        case unanswered(Request)
        case notArrived(Request)
        case notReturned(Device)
        case controllerLost(Device)
    }

    private(set) var phase = Phase.free
    /// Got here by a move, so a short interruption doesn't cost it the place.
    private var movedHere = false
    private var used = Set<UUID>()
    private var declined: [Device: Instant] = [:]
    /// Gave the place away and haven't had it since.
    private var handedOver = Set<Device>()

    /// The one device that may act, if any.
    var controller: Device? {
        switch phase {
        case .free, .stalled, .paused: nil
        case .owned(let device): device
        case .asked(let owner, _): owner
        case .moving(let owner, _): owner
        case .kept(let device, _): device
        case .split(_, let control, _): control
        }
    }

    /// Who can be asked for the place.
    var askable: Device? {
        switch phase {
        case .owned(let device): device
        case .asked(let owner, _): owner
        case .moving(let owner, _): owner
        default: nil
        }
    }

    var request: Request? {
        switch phase {
        case .asked(_, let request), .moving(_, let request): request
        default: nil
        }
    }

    /// Whether any viewer may simply take the place.
    var isFree: Bool { phase == .free }

    /// Nobody is attached, yet the place isn't free. Over within seconds.
    var isKept: Bool {
        switch phase {
        case .kept, .moving(owner: nil, _): true
        default: false
        }
    }

    var deadline: Instant? {
        switch phase {
        case .asked(_, let request), .moving(_, let request): request.deadline
        case .kept(_, let until), .split(_, _, let until), .stalled(_, _, let until): until
        case .free, .owned, .paused: nil
        }
    }

    // MARK: - Coming and going

    /// A viewer took the free place.
    mutating func enter() -> Bool {
        guard phase == .free else { return false }
        phase = .owned(nil)
        movedHere = false
        return true
    }

    /// The attached viewer proved who it is. It can't become another device.
    mutating func identify(_ device: Device) -> Bool {
        if phase == .owned(nil) {
            phase = .owned(device)
            handedOver.remove(device)
        }
        return askable == device
    }

    /// The attached viewer's link is gone.
    mutating func leave(now: Instant) {
        switch phase {
        case .owned(let device?) where movedHere: keep(device, now)
        case .asked(let owner, _) where movedHere: keep(owner, now)
        // Already approved, so it still counts.
        case .moving(_, let request): phase = .moving(owner: nil, request)
        case .kept: break
        default: phase = .free
        }
    }

    private mutating func keep(_ device: Device, _ now: Instant) {
        phase = .kept(device, until: now.advanced(by: Limit.comeback))
    }

    /// Stream stopped or pairing was revoked. Nothing survives it.
    mutating func reset() { self = Self() }

    // MARK: - Moving

    mutating func ask(_ id: UUID, from device: Device, returning: Bool = false, now: Instant) -> Answer {
        guard used.insert(id).inserted else { return .refused(.replayed) }
        switch phase {
        case .kept(device, _):
            phase = .moving(owner: nil, Request(id: id, device: device, deadline: now.advanced(by: Limit.arrival)))
            return .welcomeBack
        // Back before the Mac noticed that its old link is dead.
        case .owned(device) where returning:
            phase = .moving(owner: device, Request(id: id, device: device, deadline: now.advanced(by: Limit.arrival)))
            return .welcomeBack
        default: break
        }
        // Coming back on its own never disturbs anyone.
        guard !returning else {
            switch phase {
            case .asked, .moving: return .refused(.anotherRequest) // Not settled yet.
            default: return .refused(handedOver.contains(device) ? .handedOver : .unavailable)
            }
        }
        switch phase {
        case .asked, .moving: return .refused(.anotherRequest)
        case .owned(let owner?) where owner != device:
            if let until = declined[device], now < until { return .refused(.declined) }
            phase = .asked(owner: owner, Request(id: id, device: device, deadline: now.advanced(by: Limit.answer),
                                                 from: owner))
            return .prompt
        default: return .refused(.unavailable)
        }
    }

    mutating func answer(_ id: UUID, accept: Bool, now: Instant) -> Bool {
        guard case .asked(let owner, var request) = phase, request.id == id, now < request.deadline else { return false }
        if accept {
            request.deadline = now.advanced(by: Limit.arrival)
            phase = .moving(owner: owner, request)
        } else {
            declined[request.device] = now.advanced(by: Limit.declined)
            phase = .owned(owner)
        }
        return true
    }

    /// The approved device reached the current stream. Only this moves control.
    mutating func arrive(_ id: UUID, now: Instant) -> Bool {
        guard case .moving(let owner, let request) = phase, request.id == id, now < request.deadline else { return false }
        phase = .owned(request.device)
        if owner != request.device { movedHere = true }
        if let from = request.from { handedOver.insert(from) }
        handedOver.remove(request.device)
        return true
    }

    /// The asking device went away or changed its mind, or the stream it asked
    /// about ended. The owner keeps what it had.
    mutating func withdraw(_ id: UUID) -> Bool {
        guard request?.id == id else { return false }
        settle()
        return true
    }

    private mutating func settle() {
        switch phase {
        case .asked(let owner, _): phase = .owned(owner)
        case .moving(let owner, _): phase = owner.map { .owned($0) } ?? .free
        default: break
        }
    }

    // MARK: - Two devices (F25)

    /// The device with the picture lends its input to another one.
    mutating func lend(to device: Device, now: Instant) -> Bool {
        guard case .owned(let picture?) = phase, picture != device else { return false }
        phase = .split(picture: picture, control: device, until: now.advanced(by: Limit.lease))
        return true
    }

    /// The controlling device is still there. A late one doesn't get it back.
    mutating func renew(_ device: Device, now: Instant) -> Bool {
        let until = now.advanced(by: Limit.lease)
        switch phase {
        case .split(let picture, device, let old) where now < old:
            phase = .split(picture: picture, control: device, until: until)
        case .stalled(let picture, device, let old) where now < old:
            phase = .stalled(picture: picture, control: device, until: until)
        default: return false
        }
        return true
    }

    /// Whether the picture device shows a current picture (F01).
    mutating func picture(isCurrent: Bool, now: Instant) {
        switch phase {
        case .split(let picture, let control, let until) where !isCurrent:
            phase = .stalled(picture: picture, control: control, until: until)
        case .stalled(let picture, let control, let until) where isCurrent && now < until:
            phase = .split(picture: picture, control: control, until: until)
        case .paused(let device) where isCurrent: phase = .owned(device)
        default: break
        }
    }

    /// Either device ends it. No agreement needed.
    mutating func endLending() -> Bool {
        switch phase {
        case .split(let picture, _, _): phase = .owned(picture)
        case .stalled(let picture, _, _): phase = .paused(picture)
        default: return false
        }
        return true
    }

    // MARK: - Time

    mutating func expire(now: Instant) -> Expiry? {
        guard let deadline, now >= deadline else { return nil }
        switch phase {
        case .asked(_, let request):
            settle()
            return .unanswered(request)
        case .moving(_, let request):
            settle()
            return .notArrived(request)
        case .kept(let device, _):
            phase = .free
            return .notReturned(device)
        case .split(_, let control, _), .stalled(_, let control, _):
            _ = endLending()
            return .controllerLost(control)
        case .free, .owned, .paused: return nil
        }
    }
}
