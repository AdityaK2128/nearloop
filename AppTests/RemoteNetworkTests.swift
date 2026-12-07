import Foundation
import Network

/// Remote Chat › Connect Over: which addresses each choice answers, and the saved choice.
enum RemoteNetworkTests {
    static func host(_ text: String) -> NWEndpoint.Host {
        if let v4 = IPv4Address(text) { return .ipv4(v4) }
        return .ipv6(IPv6Address(text)!)
    }

    static let all: [Test] = [
        Test(name: "remote network: each choice answers its own addresses only") {
            let tailnet = ["100.64.0.1", "fd7a:115c:a1e0::1"]
            let local = ["192.168.0.20", "10.0.0.5", "172.16.4.2", "172.31.255.1", "169.254.3.3", "fe80::1", "fd12:3456::1", "::ffff:192.168.1.9"]
            let outside = ["8.8.8.8", "172.32.0.1", "100.128.0.1", "2001:4860::1", "11.0.0.1"]
            for a in tailnet {
                try expect(RemoteNetwork.tailscale.admits(host(a)), "tailscale answers \(a)")
                try expect(RemoteNetwork.both.admits(host(a)), "both answers \(a)")
                try expect(!RemoteNetwork.local.admits(host(a)), "Wi-Fi Only refuses Tailscale's \(a)")
            }
            for a in local {
                try expect(!RemoteNetwork.tailscale.admits(host(a)), "tailscale refuses \(a)")
                try expect(RemoteNetwork.both.admits(host(a)), "both answers \(a)")
                try expect(RemoteNetwork.local.admits(host(a)), "Wi-Fi Only answers \(a)")
            }
            for a in outside {
                for choice in RemoteNetwork.allCases { try expect(!choice.admits(host(a)), "\(choice) refuses \(a)") }
            }
        },
        Test(name: "remote network: the saved choice, and Allow Other Networks from before") {
            let defaults = Prefs.defaults
            let saved = (defaults.object(forKey: RemoteNetwork.key), defaults.object(forKey: "remoteOtherNetworks"))
            defer {
                defaults.set(saved.0, forKey: RemoteNetwork.key)
                defaults.set(saved.1, forKey: "remoteOtherNetworks")
            }
            defaults.removeObject(forKey: RemoteNetwork.key)
            defaults.set(false, forKey: "remoteOtherNetworks")
            try expectEqual(RemoteNetwork.saved, .tailscale)
            defaults.set(true, forKey: "remoteOtherNetworks")
            try expectEqual(RemoteNetwork.saved, .both)
            defaults.set("local", forKey: RemoteNetwork.key)
            try expectEqual(RemoteNetwork.saved, .local)
        },
    ]
}
