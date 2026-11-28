import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// What a meeting row carries when it is dragged. Only the ID: drops land in this app, which
/// looks the meeting up again. It has a type of its own so that text dragged in from another
/// app is never taken for a meeting.
nonisolated struct MeetingDragItem: Codable, Hashable, Sendable, Transferable {
    let meetingID: UUID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .memoirMeeting)
    }
}

nonisolated extension UTType {
    /// Exported in Info.plist as the bundle identifier plus ".meeting". Following the bundle
    /// identifier keeps a Debug and a Release build from accepting each other's drags, since
    /// their IDs would not resolve in the other library.
    static let memoirMeeting = UTType(exportedAs: "\(Bundle.main.bundleIdentifier ?? "Memoir").meeting", conformingTo: .data)
}
