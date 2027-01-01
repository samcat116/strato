import Foundation
import StratoShared

/// Strato's own apt repository, with versions of host packages that this release
/// was tested with and that Ubuntu doesn't have yet (#2377).
///
/// It is a GitHub release that never changes. `deploy/host-packages` makes it, and
/// its README says what to change here for the next one. The key in `sources`
/// signed this one set and was then deleted, so hosts accept nothing else.
enum HostPackageSource {
    /// The Ubuntu release that the packages were built for.
    static let ubuntu = "resolute"
    static let stepID = "package-source"

    /// The newest version of each package in the set.
    static let versions = [
        "ovn-central": "26.03.3-0ubuntu0.26.04.1",
        "ovn-common": "26.03.3-0ubuntu0.26.04.1",
        "ovn-host": "26.03.3-0ubuntu0.26.04.1",
    ]

    static let sources = """
        # Written by Strato, which replaces this file. Versions of host packages that
        # Strato needs and Ubuntu doesn't have yet. Which ones apt may take from here is
        # in /etc/apt/preferences.d/strato.
        Types: deb
        URIs: https://github.com/samcat116/strato/releases/download/
        Suites: host-packages-1/
        Signed-By:
         -----BEGIN PGP PUBLIC KEY BLOCK-----
         .
         mDMEazgaCxYJKwYBBAHaRw8BAQdAPtQWW4oGcwgOUXrMRule59yMb0HKK8wyEdVE
         9eBgQ4q0JVN0cmF0byBob3N0LXBhY2thZ2VzLTEgKG9uZS10aW1lIGtleSmIkwQT
         FgoAOxYhBNDZgqOPmP1E1BE9o5kAB8DEYh/7BQJrOBoLAhsDBQsJCAcCAiICBhUK
         CQgLAgQWAgMBAh4HAheAAAoJEJkAB8DEYh/7HtQBANTRXpflNoamxsH5Zy9lbY/b
         JHKFiEDUa0a/x9Mcj/UsAQCFSegK1y/jgz853L5mv+6UjSJKskgcfWCy+OmGc4fE
         Ag==
         =0i4m
         -----END PGP PUBLIC KEY BLOCK-----

        """

    static let preferences = """
        Explanation: Written by Strato, which replaces this file. Strato's package source
        Explanation: may offer these packages only. A newer version from Ubuntu wins.
        Package: ovn-central ovn-common ovn-host
        Pin: release o=Strato
        Pin-Priority: 500

        Package: *
        Pin: release o=Strato
        Pin-Priority: -1

        """
}

/// What `apt-cache policy` says about one package.
struct HostPackagePolicy: Equatable {
    var installed: String?
    /// All the versions that apt knows, whether it would install them or not.
    var versions: Set<String> = []

    static func read(_ policy: String) -> [String: HostPackagePolicy] {
        var policies: [String: HostPackagePolicy] = [:]
        var name = ""
        for line in policy.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ")
            guard let first = words.first, let last = words.last else { continue }
            if !line.hasPrefix(" ") {
                name = String(first.dropLast())
                policies[name] = HostPackagePolicy()
            } else if first == "Installed:" {
                policies[name]?.installed = last == "(none)" ? nil : String(last)
            } else if first == "***", words.count > 1 {
                policies[name]?.versions.insert(String(words[1]))
            } else if line.hasPrefix("     "), !line.hasPrefix("      ") {
                policies[name]?.versions.insert(String(first))
            }
        }
        return policies
    }
}

extension HostSetupPlanner {
    /// Hosts whose packages somebody else looks after don't get it, and other
    /// Ubuntu releases have no use for packages of this one.
    var usesPackageSource: Bool {
        updatesNetworkPackages && host.exists("/usr/bin/apt-get")
            && host.text("/etc/os-release").map(HostSettingsText.init)?.value(of: "VERSION_CODENAME")
                == HostPackageSource.ubuntu
    }

    func packageSourceSteps() -> [HostSetupStep] {
        let files = [
            (HostSetupPaths.packageSource, HostPackageSource.sources),
            (HostSetupPaths.packagePreferences, HostPackageSource.preferences),
        ].filter { !Self.sameLines(host.text($0.0), $0.1) }
        guard usesPackageSource, !files.isEmpty else { return [] }
        return [
            HostSetupStep(
                change: HostSetupChange(
                    id: HostPackageSource.stepID,
                    summary: "Let apt get OVN from Strato's package source too, for versions that Ubuntu doesn't have "
                        + "yet."),
                group: .protection, actions: files.map { .write($0.1, to: $0.0) })
        ]
    }

    /// What the host will find in Strato's source once apt has read it. Without
    /// this, an operator would agree to a plan that leaves these updates out.
    func unlistedPackageUpdates() async -> [HostPackageUpdate] {
        guard usesPackageSource,
            let policy = await host.output("/usr/bin/apt-cache", ["policy"] + HostPackageSource.versions.keys.sorted())
        else { return [] }
        var updates: [HostPackageUpdate] = []
        for (name, package) in HostPackagePolicy.read(policy).sorted(by: { $0.key < $1.key }) {
            guard let installed = package.installed, let version = HostPackageSource.versions[name],
                !package.versions.contains(version), await host.isVersion(installed, olderThan: version)
            else { continue }
            updates.append(.init(name: name, installed: installed, available: version, fixesSecurity: false))
        }
        return updates
    }
}

extension HostSetupHost {
    func isVersion(_ version: String, olderThan other: String) async -> Bool {
        await output("/usr/bin/dpkg", ["--compare-versions", version, "lt", other]) != nil
    }
}
