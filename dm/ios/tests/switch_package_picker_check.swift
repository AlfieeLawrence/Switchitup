import Foundation

@main
struct SwitchPackagePickerCheck {
    static func main() {
        for purpose in [SwitchPackagePickerState.Purpose.importToIPad, .external] {
            var state = SwitchPackagePickerState()
            state.begin(purpose)
            let request = state.request!
            state.dismissPresentation()
            state.dismissPresentation()
            precondition(!state.isPresented)
            precondition(state.finish(request) == purpose, "dismissal must not discard a later selection")
            precondition(state.finish(request) == nil, "a selection must only be delivered once")

            state.begin(purpose)
            let selectedFirst = state.request!
            precondition(state.finish(selectedFirst) == purpose)
            state.dismissPresentation()
            precondition(state.finish(selectedFirst) == nil, "dismissal after selection must not deliver twice")
        }

        var state = SwitchPackagePickerState()
        state.begin(.external)
        let cancelled = state.request!
        precondition(state.finish(cancelled) == .external)
        precondition(state.finish(cancelled) == nil, "a cancelled request cannot deliver a later selection")

        state.begin(.external)
        let stale = state.request!
        state.dismissPresentation()
        state.begin(.importToIPad)
        let current = state.request!
        precondition(state.finish(stale) == nil, "an older callback must not consume a newer request")
        precondition(state.isPresented)
        precondition(state.finish(current) == .importToIPad)
        print("Package picker state checks passed")
    }
}
