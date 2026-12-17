import ApplicationServices

enum WindowResolution {
    /// An explicitly named app that has never been active may have no focused
    /// window. Only an absent focus attribute permits checking a sole window.
    /// An AX timeout or error never widens which windows can be considered.
    static func stable<Handle>(
        focus: () -> (AXError, Handle?), inactive: () -> Bool, windows: () -> [Handle],
        usable: (Handle, Bool) -> Bool, same: (Handle, Handle) -> Bool
    ) -> Handle? {
        func sample() -> (window: Handle, single: Bool)? {
            let (status, handle) = focus()
            switch status {
            case .success:
                guard let handle, usable(handle, false) else { return nil }
                return (handle, false)
            case .noValue, .attributeUnsupported:
                guard handle == nil, inactive() else { return nil }
                let candidates = windows()
                guard candidates.count == 1, let only = candidates.first, usable(only, true)
                else { return nil }
                return (only, true)
            default: return nil
            }
        }
        guard let first = sample(), let second = sample(),
            first.single == second.single, same(first.window, second.window)
        else { return nil }
        return first.window
    }
}
