import Foundation
@testable import YourPods

/// Every combination of the Get Started isolation note's inputs plus News from YourPods, shared by the tests that hold the fetch
/// gate (`AnnouncementFetchPolicyTests`) and the fetcher (`AnnouncementStoreTests`) to the note: wherever the note promises no
/// contact and the opt-in is off, nothing may be fetched.
struct IsolationNoteRow: Sendable {
    let audience: GetStartedAudience
    let syncMode: GetStartedSyncMode
    let host: String?
    let follows: Bool?
    let ultraOnly: Bool
    let firebase: Bool
    let device: SyncChoiceDevice
    let macSweep: Bool
    let optIn: Bool

    /// What `GetStartedIsolationNote.shows` answers for this row.
    var noteShows: Bool {
        GetStartedIsolationNote.shows(audience: audience, syncMode: syncMode, activeServerHost: host, followsFeedOnOurHost: follows,
                                      ultraOnlyModeStored: ultraOnly, firebaseSignedIn: firebase, newsFromYourPodsOptIn: optIn,
                                      device: device, macSweepClean: macSweep)
    }

    var description: String {
        "audience=\(audience) syncMode=\(syncMode) host=\(host ?? "nil") follows=\(String(describing: follows)) "
            + "ultraOnly=\(ultraOnly) firebase=\(firebase) device=\(device) macSweep=\(macSweep) optIn=\(optIn)"
    }

    static let audiences: [GetStartedAudience] = [.vault, .ownServer, .yourPodsSync, .pro, .ultra]
    static let syncModes: [GetStartedSyncMode] = [.vault, .ownServer, .yourPods]
    static let hosts: [String?] = [nil, "", "nc.example.org", "sync.yourpods.app", "https://SYNC.yourpods.app:8443/api", "yourpods.app.evil.com"]
    static let follows: [Bool?] = [nil, false, true]
    static let devices: [SyncChoiceDevice] = [.iPhone, .iPad, .mac]

    /// The full cross product: 5 × 3 × 6 × 3 × 2 × 2 × 3 × 2 × 2 rows.
    static let all: [IsolationNoteRow] = {
        let bools = [false, true]
        var rows: [IsolationNoteRow] = []
        for audience in audiences {
            for syncMode in syncModes {
                for host in hosts {
                    for follow in follows {
                        for ultraOnly in bools {
                            for firebase in bools {
                                for device in devices {
                                    for macSweep in bools {
                                        for optIn in bools {
                                            rows.append(IsolationNoteRow(audience: audience, syncMode: syncMode, host: host, follows: follow,
                                                                         ultraOnly: ultraOnly, firebase: firebase, device: device,
                                                                         macSweep: macSweep, optIn: optIn))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return rows
    }()

    static let expectedCount = 5 * 3 * 6 * 3 * 2 * 2 * 3 * 2 * 2
}
