import Testing

@testable import StratoAgentCore

@Suite("OCI image user")
struct OCIImageUserTests {
    private static let passwd = """
        root:x:0:0:root:/root:/bin/sh
        # a comment
        broken:x:notanumber:5::/:/bin/sh
        node:x:1000:1000:Node,,,:/home/node:/bin/bash

        curl_user:x:100:101:Linux User,,,:/home/curl_user:/sbin/nologin
        node:x:7:7::/:/bin/sh
        4242:x:55:56::/:/bin/sh
        """
    private static let group = """
        root:x:0:root
        node:x:1000:
        sudo:x:27:other,node
        docker:x:999:node
        dup:x:27:node
        curl_group:x:101:curl_user
        4343:x:66:
        short
        """

    private func resolve(_ spec: String, passwd: String = passwd, group: String = group) throws -> OCIImageUser {
        var passwdLines = passwd.split(separator: "\n").map(String.init).makeIterator()
        var groupLines = group.split(separator: "\n").map(String.init).makeIterator()
        return try OCIImageUser(spec: spec, passwd: { passwdLines.next() }, group: { groupLines.next() })
    }

    @Test(
        "resolves like Docker",
        arguments: [
            ("", 0, 0, []),
            ("root", 0, 0, []),
            ("node", 1000, 1000, [27, 999]),
            ("1000", 1000, 1000, [27, 999]),
            ("node:", 1000, 1000, [27, 999]),
            ("curl_user", 100, 101, []),
            ("curl_user:sudo", 100, 27, []),
            ("node:5000", 1000, 5000, []),
            ("1234", 1234, 0, []),
            ("1234:1234", 1234, 1234, []),
            (":node", 0, 1000, []),
            // A number is an id, even where an account or a group has it as its name.
            ("4242", 4242, 0, []),
            ("55", 55, 56, []),
            ("4242:4343", 4242, 4343, []),
        ] as [(String, UInt32, UInt32, [UInt32])])
    func resolves(spec: String, uid: UInt32, gid: UInt32, groups: [UInt32]) throws {
        let user = try resolve(spec)
        #expect(user.uid == uid)
        #expect(user.gid == gid)
        #expect(user.supplementaryGroups == groups)
    }

    @Test("an image without account files still runs as numbers")
    func noAccountFiles() throws {
        #expect(try resolve("65532:65532", passwd: "", group: "").gid == 65532)
        #expect(try resolve("", passwd: "", group: "").uid == 0)
    }

    @Test("names what the image doesn't have")
    func unknownNames() {
        #expect(throws: OCIImageUser.LookupError.unknownUser("broken")) { try resolve("broken") }
        #expect(throws: OCIImageUser.LookupError.unknownUser("nobody")) { try resolve("nobody:node") }
        #expect(throws: OCIImageUser.LookupError.unknownGroup("nogroup")) { try resolve("node:nogroup") }
        #expect(throws: OCIImageUser.LookupError.unknownUser("4294967295")) { try resolve("4294967295") }
        #expect(throws: OCIImageUser.LookupError.unknownUser("-1")) { try resolve("-1") }
    }

    @Test("refuses more groups than a process can have")
    func tooManyGroups() throws {
        func resolve(groups: Int) throws -> OCIImageUser {
            var next = 0
            return try OCIImageUser(
                spec: "", passwd: { "root:x:0:0:root:/root:/bin/sh" },
                group: {
                    next += 1
                    return next <= groups ? "g\(next):x:\(next):root" : nil
                })
        }
        // The primary group takes one of the 65,536 places.
        #expect(try resolve(groups: 65535).supplementaryGroups.count == 65535)
        #expect(throws: OCIImageUser.LookupError.tooManyGroups) { try resolve(groups: 65536) }
    }
}
