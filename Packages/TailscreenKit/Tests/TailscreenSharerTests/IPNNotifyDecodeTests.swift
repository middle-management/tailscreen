import Foundation
import TailscaleKit
import XCTest

/// The fork's `Ipn.Notify` Codable models against the JSON the pinned
/// tailscale.com actually emits.
///
/// Swift's synthesized `Decodable` treats every non-optional stored property
/// as required regardless of defaults, so a field Go stops emitting (removed,
/// or `omitzero`/`omitempty` and empty) fails the whole message silently
/// (`MessageProcessor` just logs and drops it — this is how `.initialState`
/// was lost for a release when `Prefs.AllowSingleHosts` disappeared). These
/// fixtures are the current Go field sets, so a future dropped key fails here.
final class IPNNotifyDecodeTests: XCTestCase {

    private func decode(_ json: String) throws -> Ipn.Notify {
        try JSONDecoder().decode(Ipn.Notify.self, from: Data(json.utf8))
    }

    func testInitialStateNotifyWithCurrentPrefsDecodes() throws {
        let notify = try decode(Self.initialStateJSON)
        let prefs = try XCTUnwrap(notify.Prefs)
        XCTAssertEqual(prefs.ControlURL, "https://controlplane.tailscale.com")
        XCTAssertTrue(prefs.WantRunning)
        XCTAssertEqual(prefs.Hostname, "tailscreen-mac")
        XCTAssertEqual(prefs.ExitNodeID, "")
        XCTAssertNil(prefs.ForceDaemon, "omitempty on the Go side: absent when false")
        XCTAssertEqual(notify.State, .Running)
        XCTAssertEqual(notify.Version, "1.106.3")
    }

    func testNodeWithOmittedZeroFieldsDecodes() throws {
        let notify = try decode(Self.sparseNodeJSON)
        let peers = try XCTUnwrap(notify.PeersChanged)
        XCTAssertEqual(peers.count, 1)
        let peer = peers[0]
        XCTAssertEqual(peer.ID, 9)
        XCTAssertEqual(peer.ComputedName, "")
        XCTAssertEqual(peer.ComputedNameWithHost, "")
        XCTAssertNil(peer.Hostinfo.Hostname)
        XCTAssertNil(peer.Online)
        XCTAssertNil(peer.Tags)
    }

    func testFullNodeDecodesEveryField() throws {
        let notify = try decode(Self.fullNodeJSON)
        let peer = try XCTUnwrap(notify.PeersChanged?.first)
        XCTAssertEqual(peer.StableID, "nPEER")
        XCTAssertEqual(peer.Name, "studio.tail.ts.net.")
        XCTAssertEqual(peer.User, 100)
        XCTAssertEqual(peer.Sharer, 200)
        XCTAssertEqual(peer.Key, "nodekey:07")
        XCTAssertEqual(peer.KeyExpiry, "2030-01-01T00:00:00Z")
        XCTAssertEqual(peer.Addresses, ["100.64.0.7/32"])
        XCTAssertEqual(peer.AllowedIPs, ["100.64.0.7/32", "0.0.0.0/0", "::/0"])
        XCTAssertTrue(peer.IsExitNode)
        XCTAssertEqual(peer.Hostinfo.OS, "linux")
        XCTAssertEqual(peer.LastSeen, "2026-09-20T10:00:00Z")
        XCTAssertEqual(peer.Online, true)
        XCTAssertEqual(peer.Capabilities, ["https://tailscale.com/cap/is-admin"])
        XCTAssertTrue(peer.isAdmin)
        XCTAssertEqual(peer.Tags, ["tag:studio"])
        XCTAssertEqual(peer.ComputedName, "studio")
        XCTAssertEqual(peer.ComputedNameWithHost, "studio (studio-host)")
        XCTAssertEqual(notify.UserProfiles?["100"]?.LoginName, "a@example.com")
    }

    func testInitialStatusDecodesAndConvertsToANode() throws {
        let status = try XCTUnwrap(try decode(Self.initialStatusJSON).InitialStatus)
        let peer = try XCTUnwrap(status.Peer?["nodekey:07"])
        let node = Tailcfg.Node(from: peer, status: status)
        XCTAssertEqual(node.ID, 7)
        XCTAssertEqual(node.StableID, "nPEER")
        XCTAssertEqual(node.Name, "studio.tail.ts.net.")
        XCTAssertEqual(node.ComputedName, "studio")
        XCTAssertEqual(node.Addresses, ["100.64.0.7"])
        XCTAssertEqual(node.Online, true)
        XCTAssertEqual(node.Tags, ["tag:studio"])
    }

    func testPeerRemovalAndPatchDecode() throws {
        let notify = try decode(
            #"{"Version":"1.106.3","PeersRemoved":[9],"PeerChangedPatch":[{"NodeID":7,"Online":false,"DERPRegion":1}]}"#
        )
        XCTAssertEqual(notify.PeersRemoved, [9])
        XCTAssertEqual(notify.PeerChangedPatch?.first?.NodeID, 7)
        XCTAssertEqual(notify.PeerChangedPatch?.first?.Online, false)
    }

    func testEngineAndBrowseToURLNotifiesDecode() throws {
        let engine = try decode(
            #"""
            {"Version":"1.106.3","Engine":{"RBytes":10,"WBytes":20,"NumLive":1,"LiveDERPs":1,
             "LivePeers":{"nodekey:07":{"NodeKey":"nodekey:07","TxBytes":1,"RxBytes":2,
             "LastHandshake":"2026-09-20T10:00:00Z"}}}}
            """#)
        XCTAssertEqual(engine.Engine?.NumLive, 1)
        XCTAssertEqual(engine.Engine?.LivePeers["nodekey:07"]?.RxBytes, 2)

        let browse = try decode(#"{"Version":"1.106.3","BrowseToURL":"https://login.tailscale.com/a/x"}"#)
        XCTAssertEqual(browse.BrowseToURL, "https://login.tailscale.com/a/x")
    }

    // MARK: Fixtures

    static let initialStateJSON = #"""
        {
          "Version": "1.106.3",
          "State": 6,
          "Prefs": {
            "ControlURL": "https://controlplane.tailscale.com",
            "RouteAll": false,
            "ExitNodeID": "",
            "ExitNodeIP": "",
            "InternalExitNodePrior": "",
            "ExitNodeAllowLANAccess": false,
            "CorpDNS": true,
            "RunSSH": false,
            "RunWebClient": false,
            "WantRunning": true,
            "LoggedOut": false,
            "ShieldsUp": false,
            "AdvertiseTags": null,
            "Hostname": "tailscreen-mac",
            "NotepadURLs": false,
            "AdvertiseRoutes": null,
            "AdvertiseServices": null,
            "Sync": "",
            "NoSNAT": false,
            "NetfilterMode": 2,
            "AutoUpdate": {"Check": true, "Apply": null},
            "AppConnector": {"Advertise": false},
            "PostureChecking": false,
            "NetfilterKind": "",
            "RemoteConfig": false,
            "DriveShares": null,
            "Config": null
          }
        }
        """#

    static let sparseNodeJSON = #"""
        {
          "Version": "1.106.3",
          "PeersChanged": [
            {"ID": 9, "StableID": "nBARE", "Name": "", "User": 100,
             "Key": "nodekey:09", "Addresses": ["100.64.0.9/32"]}
          ]
        }
        """#

    static let fullNodeJSON = #"""
        {
          "Version": "1.106.3",
          "PeersChanged": [
            {
              "ID": 7, "StableID": "nPEER", "Name": "studio.tail.ts.net.", "User": 100,
              "Sharer": 200, "Key": "nodekey:07", "KeyExpiry": "2030-01-01T00:00:00Z",
              "Addresses": ["100.64.0.7/32"],
              "AllowedIPs": ["100.64.0.7/32", "0.0.0.0/0", "::/0"],
              "Hostinfo": {"OS": "linux", "OSVersion": "24.04", "Hostname": "studio-host"},
              "Tags": ["tag:studio"],
              "LastSeen": "2026-09-20T10:00:00Z",
              "Online": true,
              "Capabilities": ["https://tailscale.com/cap/is-admin"],
              "ComputedName": "studio", "ComputedNameWithHost": "studio (studio-host)"
            }
          ],
          "UserProfiles": {
            "100": {"ID": 100, "LoginName": "a@example.com", "DisplayName": "A", "ProfilePicURL": ""},
            "200": {"ID": 200, "LoginName": "b@example.com", "DisplayName": "B"}
          }
        }
        """#

    static let initialStatusJSON = #"""
        {
          "Version": "1.106.3",
          "InitialStatus": {
            "Version": "1.106.3", "TUN": false, "BackendState": "Running", "HaveNodeKey": true,
            "AuthURL": "", "TailscaleIPs": ["100.64.0.1"], "Health": [],
            "MagicDNSSuffix": "tail.ts.net",
            "CurrentTailnet": {"Name": "example.com", "MagicDNSSuffix": "tail.ts.net", "MagicDNSEnabled": true},
            "CertDomains": null, "ClientVersion": null,
            "Peer": {
              "nodekey:07": {
                "ID": "nPEER", "NodeID": 7, "PublicKey": "nodekey:07", "HostName": "studio-host",
                "DNSName": "studio.tail.ts.net.", "OS": "linux", "UserID": 100,
                "TailscaleIPs": ["100.64.0.7"], "AllowedIPs": ["100.64.0.7/32"], "Tags": ["tag:studio"],
                "Addrs": null, "CurAddr": "", "Relay": "", "PeerRelay": "", "Online": true,
                "ExitNode": false, "ExitNodeOption": false, "Active": false, "PeerAPIURL": null
              }
            },
            "User": {"100": {"ID": 100, "LoginName": "a@example.com", "DisplayName": "A"}}
          }
        }
        """#
}
