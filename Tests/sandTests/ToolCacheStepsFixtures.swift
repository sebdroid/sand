import Foundation
@testable import sand

/// action.yml files in the shapes real setup actions have, under made-up names: inputs with literal and expression
/// defaults, a cache input that is on by default, Node versions, pre, main and post, a composite and a container action.
enum ActionFixtures {
    static let setupWidget = """
        name: 'Set up Widget'
        description: 'Installs a widget toolchain and adds it to the PATH'
        author: 'Widget Org'
        inputs:
          widget-version:
            description: 'Version spec of the widget to use, such as 2.x'
            required: true
          check-latest:
            description: 'Look for the latest version that satisfies the spec'
            default: false
          token:
            description: Used to read the widget manifest from github.com.
            default: ${{ github.server_url == 'https://github.com' && github.token || '' }}
          api-token:
            default: ${{ github.token }}
          job-status:
            description: 'Not meant to be set by hand'
            default: ${{ job.status }}
          run-number:
            default: ${{ github.run_number }}
          cache:
            description: Cache downloaded modules.
            default: true
          package-manager-cache:
            default: true
          cache-dependency-path:
            description: 'Path to a lock file'
          channel:
            default: stable
        outputs:
          widget-version:
            description: 'The installed widget version'
        runs:
          using: 'node24'
          pre: 'dist/pre/index.js'
          main: 'dist/setup/index.js'
          post: 'dist/cache-save/index.js'
          post-if: success()
        """

    static let gadgetSDK = """
        name: 'Set up Gadget SDK'
        description: 'Installs Gadget SDKs into a folder of your choice'
        inputs:
          gadget-version:
            description: 'One or more SDK versions, one per line'
          cache:
            description: 'Cache restored packages'
            default: false
        outputs:
          gadget-version:
            description: 'The newest installed SDK'
        runs:
          using: 'node24'
          main: 'dist/setup/index.js'
          post: 'dist/cache-save/index.js'
          post-if: success()
        """

    static let composite = """
        name: 'Bundle of widget steps'
        runs:
          using: composite
          steps:
            - run: echo building
              shell: bash
        """

    static let container = """
        name: 'Boxed widget'
        runs:
          using: docker
          image: Dockerfile
        """

    static let oldNode = """
        name: 'Legacy widget'
        runs:
          using: node12
          main: index.js
        """

    static let otherCondition = """
        name: 'Conditional widget'
        runs:
          using: node24
          main: index.js
          post: post.js
          post-if: github.event_name == 'push'
        """

    /// A repository tarball as GitHub serves it: one top folder holding the action's files.
    static func tarball(_ files: [String: String], top: String = "widget-org-setup-widget-abc1234") async throws -> Data {
        let source = try TemporaryFolders.make("action")
        for (path, contents) in files {
            let url = source.appendingPathComponent(top).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).writeUnsynced(to: url)
        }
        let archive = try TemporaryFolders.make("archive").appendingPathComponent("action.tar.gz")
        let run = try await runChild("/usr/bin/tar", ["-czf", archive.path, "-C", source.path, top], environment: ["COPYFILE_DISABLE": "1"])
        guard run.status == 0 else {
            throw ArchiveFailure(reason: run.stderr)
        }
        return try Data(contentsOf: archive)
    }

    /// A runner whose externals hold the given Node versions, each a small file standing in for node.
    static func runner(bundled: [String] = ["node20", "node24"], version: String = "2.330.0") -> @Sendable (String, ToolCachePlatform) async throws -> ToolCacheRunnerTree {
        { _, _ in
            ToolCacheRunnerTree(version: version, bundled: bundled) { node, destination in
                try Data("#!/bin/sh\necho \(node)\n".utf8).writeUnsynced(to: destination)
            }
        }
    }
}
