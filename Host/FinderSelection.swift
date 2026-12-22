// Asks Finder which file is selected, with the public Apple event interface.
import ApplicationServices
import Foundation

@MainActor
final class FinderSelection: FileSelectionSource {
    private nonisolated static let finder = "com.apple.finder"

    /// macOS blocks the calling thread while its permission prompt is up.
    func allowed(asking: Bool) async -> Bool {
        await Task.detached {
            let target = NSAppleEventDescriptor(bundleIdentifier: Self.finder)
            guard let address = target.aeDesc else { return false }
            return AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, asking) == noErr
        }.value
    }

    func selected() async -> Result<URL, FileRefusal> {
        await Task.detached {
            let reply: NSAppleEventDescriptor
            do { reply = try Self.request().sendEvent(options: [.waitForReply, .neverInteract], timeout: 4) }
            catch { return .failure((error as NSError).code == errAEEventNotPermitted ? .permission : .unreadable) }
            return Self.single(reply.paramDescriptor(forKeyword: keyDirectObject))
        }.value
    }

    /// `get selection as alias list`
    nonisolated static func request() -> NSAppleEventDescriptor {
        let selection = NSAppleEventDescriptor.record()
        selection.setDescriptor(.init(typeCode: OSType(cProperty)), forKeyword: AEKeyword(keyAEDesiredClass))
        selection.setDescriptor(.init(enumCode: OSType(formPropertyID)), forKeyword: AEKeyword(keyAEKeyForm))
        selection.setDescriptor(.init(typeCode: 0x73656C65), forKeyword: AEKeyword(keyAEKeyData)) // 'sele'
        selection.setDescriptor(.null(), forKeyword: AEKeyword(keyAEContainer))
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: AEEventID(kAEGetData),
                                           targetDescriptor: .init(bundleIdentifier: finder),
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(selection.coerce(toDescriptorType: DescType(typeObjectSpecifier)) ?? selection,
                       forKeyword: keyDirectObject)
        event.setParam(.init(typeCode: 0x616C7374), forKeyword: AEKeyword(keyAERequestedType)) // 'alst'
        return event
    }

    nonisolated static func single(_ answer: NSAppleEventDescriptor?) -> Result<URL, FileRefusal> {
        guard let answer else { return .failure(.nothingSelected) }
        let isList = answer.descriptorType == DescType(typeAEList)
        if isList, answer.numberOfItems == 0 { return .failure(.nothingSelected) }
        if isList, answer.numberOfItems > 1 { return .failure(.severalSelected) }
        guard let item = isList ? answer.atIndex(1) : answer,
              let url = item.coerce(toDescriptorType: DescType(typeFileURL))?.fileURLValue else {
            return .failure(.unsupported)
        }
        return .success(url)
    }
}
