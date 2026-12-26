import Foundation
import NIOCore

/// Where a connection comes from in a test that looks at nothing of it.
let anyAddress = SocketAddress(sockaddr_in())
