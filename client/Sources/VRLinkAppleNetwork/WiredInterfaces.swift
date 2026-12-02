// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Network

/// Find wired ethernet for lower latency
public enum WiredInterfaces {
    /// Names ("en5") of the wired Ethernet interfaces that are up now.
    public static func names() -> [String] {
        let monitor = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
        let answered = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var names: [String] = []
        var signaled = false
        monitor.pathUpdateHandler = { path in
            let found = path.status == .satisfied
                ? path.availableInterfaces.filter { $0.type == .wiredEthernet }.map(\.name)
                : []
            lock.lock()
            names = found
            let first = !signaled
            signaled = true
            lock.unlock()
            if first { answered.signal() }
        }
        monitor.start(queue: DispatchQueue(label: "wired-interfaces"))
        _ = answered.wait(timeout: .now() + 0.5)
        monitor.cancel()
        lock.lock()
        let result = names
        lock.unlock()
        return result
    }
}
