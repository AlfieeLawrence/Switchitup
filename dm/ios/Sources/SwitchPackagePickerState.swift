import Foundation

struct SwitchPackagePickerState {
    enum Purpose: Equatable {
        case importToIPad
        case external
    }

    struct Request: Equatable {
        let id: UUID
        let purpose: Purpose
    }

    private(set) var request: Request?
    private(set) var isPresented = false

    mutating func begin(_ purpose: Purpose) {
        request = Request(id: UUID(), purpose: purpose)
        isPresented = true
    }

    mutating func dismissPresentation() {
        // SwiftUI can dismiss the sheet before UIKit delivers the selected URLs.
        isPresented = false
    }

    mutating func finish(_ candidate: Request) -> Purpose? {
        guard request == candidate else { return nil }
        request = nil
        isPresented = false
        return candidate.purpose
    }
}
