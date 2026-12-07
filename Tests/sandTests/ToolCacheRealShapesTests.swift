import Foundation
import Testing
@testable import sand

/// GitHub's published files, word for word: the toolcache list of images/ubuntu/toolsets/toolset-2404-arm64.json in
/// actions/runner-images, entries of the python, node and go versions manifests with some of their files, and release
/// tags of ruby/ruby-builder with their asset names.
private enum Real {
    static let toolset = #"""
    {
      "toolcache": [
        {
          "name": "Python",
          "url": "https://raw.githubusercontent.com/actions/python-versions/main/versions-manifest.json",
          "platform": "linux",
          "platform_version": "24.04",
          "arch": "arm64",
          "versions": [
            "3.11.*",
            "3.12.*",
            "3.13.*",
            "3.14.*",
            "3.15.*"
          ]
        },
        {
          "name": "PyPy",
          "arch": "arm64",
          "platform": "linux",
          "versions": []
        },
        {
          "name": "node",
          "url": "https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json",
          "platform": "linux",
          "arch": "arm64",
          "versions": [
            "22.*",
            "24.*",
            "26.*"
          ]
        },
        {
          "name": "go",
          "url": "https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json",
          "arch": "arm64",
          "platform": "linux",
          "versions": [
            "1.25.*",
            "1.26.*",
            "1.27.*"
          ],
          "default": "1.26.*"
        },
        {
          "name": "Ruby",
          "platform_version": "24.04",
          "arch": "arm64",
          "versions": [
            "3.2.*",
            "3.3.*",
            "3.4.*",
            "4.0.*"
          ]
        },
        {
          "name": "CodeQL",
          "platform": "linux",
          "arch": "arm64",
          "versions": []
        }
      ]
    }
    """#

    static let python = #"""
    [
      {
        "version": "3.15.2",
        "stable": true,
        "release_url": "https://github.com/actions/python-versions/releases/tag/3.15.2-40340363276",
        "files": [
          {
            "filename": "python-3.15.2-darwin-arm64.tar.gz",
            "arch": "arm64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.15.2-40340363276/python-3.15.2-darwin-arm64.tar.gz"
          },
          {
            "filename": "python-3.15.2-linux-22.04-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "platform_version": "22.04",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.15.2-40340363276/python-3.15.2-linux-22.04-arm64.tar.gz"
          },
          {
            "filename": "python-3.15.2-linux-24.04-arm64-freethreaded.tar.gz",
            "arch": "arm64-freethreaded",
            "platform": "linux",
            "platform_version": "24.04",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.15.2-40340363276/python-3.15.2-linux-24.04-arm64-freethreaded.tar.gz"
          },
          {
            "filename": "python-3.15.2-linux-24.04-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "platform_version": "24.04",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.15.2-40340363276/python-3.15.2-linux-24.04-arm64.tar.gz"
          },
          {
            "filename": "python-3.15.2-linux-24.04-x64.tar.gz",
            "arch": "x64",
            "platform": "linux",
            "platform_version": "24.04",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.15.2-40340363276/python-3.15.2-linux-24.04-x64.tar.gz"
          },
          {
            "filename": "python-3.15.2-linux-26.04-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "platform_version": "26.04",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.15.2-40340363276/python-3.15.2-linux-26.04-arm64.tar.gz"
          }
        ]
      },
      {
        "version": "3.12.10",
        "stable": true,
        "release_url": "https://github.com/actions/python-versions/releases/tag/3.12.10-14343898437",
        "files": [
          {
            "filename": "python-3.12.10-darwin-arm64.tar.gz",
            "arch": "arm64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.12.10-14343898437/python-3.12.10-darwin-arm64.tar.gz"
          },
          {
            "filename": "python-3.12.10-linux-22.04-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "platform_version": "22.04",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.12.10-14343898437/python-3.12.10-linux-22.04-arm64.tar.gz"
          },
          {
            "filename": "python-3.12.10-linux-24.04-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "platform_version": "24.04",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.12.10-14343898437/python-3.12.10-linux-24.04-arm64.tar.gz"
          },
          {
            "filename": "python-3.12.10-linux-24.04-x64.tar.gz",
            "arch": "x64",
            "platform": "linux",
            "platform_version": "24.04",
            "download_url": "https://github.com/actions/python-versions/releases/download/3.12.10-14343898437/python-3.12.10-linux-24.04-x64.tar.gz"
          }
        ]
      }
    ]
    """#

    static let node = #"""
    [
      {
        "version": "26.14.0",
        "stable": true,
        "lts": "Lithium",
        "release_url": "https://github.com/actions/node-versions/releases/tag/26.14.0-46561881984",
        "files": [
          {
            "filename": "node-26.14.0-darwin-arm64.tar.gz",
            "arch": "arm64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.14.0-46561881984/node-26.14.0-darwin-arm64.tar.gz"
          },
          {
            "filename": "node-26.14.0-darwin-x64.tar.gz",
            "arch": "x64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.14.0-46561881984/node-26.14.0-darwin-x64.tar.gz"
          },
          {
            "filename": "node-26.14.0-linux-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.14.0-46561881984/node-26.14.0-linux-arm64.tar.gz"
          },
          {
            "filename": "node-26.14.0-linux-x64.tar.gz",
            "arch": "x64",
            "platform": "linux",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.14.0-46561881984/node-26.14.0-linux-x64.tar.gz"
          },
          {
            "filename": "node-26.14.0-win32-arm64.7z",
            "arch": "arm64",
            "platform": "win32",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.14.0-46561881984/node-26.14.0-win32-arm64.7z"
          },
          {
            "filename": "node-26.14.0-win32-x64.7z",
            "arch": "x64",
            "platform": "win32",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.14.0-46561881984/node-26.14.0-win32-x64.7z"
          }
        ]
      },
      {
        "version": "26.13.1",
        "stable": true,
        "lts": "Lithium",
        "release_url": "https://github.com/actions/node-versions/releases/tag/26.13.1-43134154182",
        "files": [
          {
            "filename": "node-26.13.1-darwin-arm64.tar.gz",
            "arch": "arm64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.13.1-43134154182/node-26.13.1-darwin-arm64.tar.gz"
          },
          {
            "filename": "node-26.13.1-darwin-x64.tar.gz",
            "arch": "x64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.13.1-43134154182/node-26.13.1-darwin-x64.tar.gz"
          },
          {
            "filename": "node-26.13.1-linux-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.13.1-43134154182/node-26.13.1-linux-arm64.tar.gz"
          },
          {
            "filename": "node-26.13.1-linux-x64.tar.gz",
            "arch": "x64",
            "platform": "linux",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.13.1-43134154182/node-26.13.1-linux-x64.tar.gz"
          },
          {
            "filename": "node-26.13.1-win32-arm64.7z",
            "arch": "arm64",
            "platform": "win32",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.13.1-43134154182/node-26.13.1-win32-arm64.7z"
          },
          {
            "filename": "node-26.13.1-win32-x64.7z",
            "arch": "x64",
            "platform": "win32",
            "download_url": "https://github.com/actions/node-versions/releases/download/26.13.1-43134154182/node-26.13.1-win32-x64.7z"
          }
        ]
      }
    ]
    """#

    static let go = #"""
    [
      {
        "version": "1.27.4",
        "stable": true,
        "release_url": "https://github.com/actions/go-versions/releases/tag/1.27.4-42945153609",
        "files": [
          {
            "filename": "go-1.27.4-darwin-arm64.tar.gz",
            "arch": "arm64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.4-42945153609/go-1.27.4-darwin-arm64.tar.gz"
          },
          {
            "filename": "go-1.27.4-darwin-x64.tar.gz",
            "arch": "x64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.4-42945153609/go-1.27.4-darwin-x64.tar.gz"
          },
          {
            "filename": "go-1.27.4-linux-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.4-42945153609/go-1.27.4-linux-arm64.tar.gz"
          },
          {
            "filename": "go-1.27.4-linux-x64.tar.gz",
            "arch": "x64",
            "platform": "linux",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.4-42945153609/go-1.27.4-linux-x64.tar.gz"
          },
          {
            "filename": "go-1.27.4-win32-arm64.zip",
            "arch": "arm64",
            "platform": "win32",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.4-42945153609/go-1.27.4-win32-arm64.zip"
          },
          {
            "filename": "go-1.27.4-win32-x64.zip",
            "arch": "x64",
            "platform": "win32",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.4-42945153609/go-1.27.4-win32-x64.zip"
          }
        ]
      },
      {
        "version": "1.27.3",
        "stable": true,
        "release_url": "https://github.com/actions/go-versions/releases/tag/1.27.3-39437817176",
        "files": [
          {
            "filename": "go-1.27.3-darwin-arm64.tar.gz",
            "arch": "arm64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.3-39437817176/go-1.27.3-darwin-arm64.tar.gz"
          },
          {
            "filename": "go-1.27.3-darwin-x64.tar.gz",
            "arch": "x64",
            "platform": "darwin",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.3-39437817176/go-1.27.3-darwin-x64.tar.gz"
          },
          {
            "filename": "go-1.27.3-linux-arm64.tar.gz",
            "arch": "arm64",
            "platform": "linux",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.3-39437817176/go-1.27.3-linux-arm64.tar.gz"
          },
          {
            "filename": "go-1.27.3-linux-x64.tar.gz",
            "arch": "x64",
            "platform": "linux",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.3-39437817176/go-1.27.3-linux-x64.tar.gz"
          },
          {
            "filename": "go-1.27.3-win32-arm64.zip",
            "arch": "arm64",
            "platform": "win32",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.3-39437817176/go-1.27.3-win32-arm64.zip"
          },
          {
            "filename": "go-1.27.3-win32-x64.zip",
            "arch": "x64",
            "platform": "win32",
            "download_url": "https://github.com/actions/go-versions/releases/download/1.27.3-39437817176/go-1.27.3-win32-x64.zip"
          }
        ]
      }
    ]
    """#

    static let rubyBuilder = #"""
    [
     {
      "tag_name": "truffleruby-40.1.1",
      "assets": [
       "truffleruby-40.1.1-darwin-arm64.tar.gz",
       "truffleruby-40.1.1-ubuntu-22.04-arm64.tar.gz",
       "truffleruby-40.1.1-ubuntu-22.04-x64.tar.gz",
       "truffleruby-40.1.1-ubuntu-24.04-arm64.tar.gz",
       "truffleruby-40.1.1-ubuntu-24.04-x64.tar.gz",
       "truffleruby-40.1.1-ubuntu-26.04-arm64.tar.gz",
       "truffleruby-40.1.1-ubuntu-26.04-x64.tar.gz"
      ]
     },
     {
      "tag_name": "truffleruby+graalvm-40.1.1",
      "assets": [
       "truffleruby+graalvm-40.1.1-darwin-arm64.tar.gz",
       "truffleruby+graalvm-40.1.1-ubuntu-22.04-arm64.tar.gz",
       "truffleruby+graalvm-40.1.1-ubuntu-22.04-x64.tar.gz",
       "truffleruby+graalvm-40.1.1-ubuntu-24.04-arm64.tar.gz",
       "truffleruby+graalvm-40.1.1-ubuntu-24.04-x64.tar.gz",
       "truffleruby+graalvm-40.1.1-ubuntu-26.04-arm64.tar.gz",
       "truffleruby+graalvm-40.1.1-ubuntu-26.04-x64.tar.gz"
      ]
     },
     {
      "tag_name": "jruby-9.4.16.1",
      "assets": [
       "jruby-9.4.16.1-darwin-arm64.tar.gz",
       "jruby-9.4.16.1-darwin-x64.tar.gz",
       "jruby-9.4.16.1-ubuntu-22.04-arm64.tar.gz",
       "jruby-9.4.16.1-ubuntu-22.04-x64.tar.gz",
       "jruby-9.4.16.1-ubuntu-24.04-arm64.tar.gz",
       "jruby-9.4.16.1-ubuntu-24.04-x64.tar.gz",
       "jruby-9.4.16.1-ubuntu-26.04-arm64.tar.gz",
       "jruby-9.4.16.1-ubuntu-26.04-x64.tar.gz",
       "jruby-9.4.16.1-windows-arm64.tar.gz",
       "jruby-9.4.16.1-windows-x64.tar.gz"
      ]
     },
     {
      "tag_name": "jruby-10.1.3.1",
      "assets": [
       "jruby-10.1.3.1-darwin-arm64.tar.gz",
       "jruby-10.1.3.1-darwin-x64.tar.gz",
       "jruby-10.1.3.1-ubuntu-22.04-arm64.tar.gz",
       "jruby-10.1.3.1-ubuntu-22.04-x64.tar.gz",
       "jruby-10.1.3.1-ubuntu-24.04-arm64.tar.gz",
       "jruby-10.1.3.1-ubuntu-24.04-x64.tar.gz",
       "jruby-10.1.3.1-ubuntu-26.04-arm64.tar.gz",
       "jruby-10.1.3.1-ubuntu-26.04-x64.tar.gz",
       "jruby-10.1.3.1-windows-arm64.tar.gz",
       "jruby-10.1.3.1-windows-x64.tar.gz"
      ]
     },
     {
      "tag_name": "jruby-10.0.8.1",
      "assets": [
       "jruby-10.0.8.1-darwin-arm64.tar.gz",
       "jruby-10.0.8.1-darwin-x64.tar.gz",
       "jruby-10.0.8.1-ubuntu-22.04-arm64.tar.gz",
       "jruby-10.0.8.1-ubuntu-22.04-x64.tar.gz",
       "jruby-10.0.8.1-ubuntu-24.04-arm64.tar.gz",
       "jruby-10.0.8.1-ubuntu-24.04-x64.tar.gz",
       "jruby-10.0.8.1-ubuntu-26.04-arm64.tar.gz",
       "jruby-10.0.8.1-ubuntu-26.04-x64.tar.gz",
       "jruby-10.0.8.1-windows-arm64.tar.gz",
       "jruby-10.0.8.1-windows-x64.tar.gz"
      ]
     },
     {
      "tag_name": "truffleruby-40.1.0",
      "assets": [
       "truffleruby-40.1.0-darwin-arm64.tar.gz",
       "truffleruby-40.1.0-ubuntu-22.04-arm64.tar.gz",
       "truffleruby-40.1.0-ubuntu-22.04-x64.tar.gz",
       "truffleruby-40.1.0-ubuntu-24.04-arm64.tar.gz",
       "truffleruby-40.1.0-ubuntu-24.04-x64.tar.gz",
       "truffleruby-40.1.0-ubuntu-26.04-arm64.tar.gz",
       "truffleruby-40.1.0-ubuntu-26.04-x64.tar.gz"
      ]
     }
    ]
    """#
}

private func manifest(_ text: String) throws -> [ToolCacheResolver.ManifestEntry] {
    try JSONDecoder().decode([ToolCacheResolver.ManifestEntry].self, from: Data(text.utf8))
}

@Suite
struct ToolCacheRealShapesTests {
    private static let noble = ToolCachePlatform.ubuntu("24.04")

    @Test func theUbuntu2404Arm64ToolsetGivesItsFourToolsAndSkipsWhatSandDoesNotCache() throws {
        #expect(ToolCacheResolver.ubuntuToolsetVersion("toolset-2404-arm64.json") == "24.04")
        var lines: [String] = []
        let entries = try ToolCacheResolver.toolsetEntries(Data(Real.toolset.utf8), name: "toolset-2404-arm64.json", commit: "0123456789", platform: Self.noble) { _, line in
            lines.append(line)
        }

        #expect(entries.map(\.tool) == [.python, .node, .go, .ruby])
        #expect(entries.map(\.patterns) == [
            ["3.11.*", "3.12.*", "3.13.*", "3.14.*", "3.15.*"], ["22.*", "24.*", "26.*"], ["1.25.*", "1.26.*", "1.27.*"], ["3.2.*", "3.3.*", "3.4.*", "4.0.*"],
        ])
        #expect(entries.map { $0.manifest?.absoluteString } == [
            "https://raw.githubusercontent.com/actions/python-versions/main/versions-manifest.json",
            "https://raw.githubusercontent.com/actions/node-versions/main/versions-manifest.json",
            "https://raw.githubusercontent.com/actions/go-versions/main/versions-manifest.json",
            nil,
        ])
        #expect(lines == [
            "tool cache build: GitHub's list names PyPy, which sand does not cache",
            "tool cache build: GitHub's list names CodeQL, which sand does not cache",
        ])
    }

    @Test func pythonTakesTheArm64BuildForUbuntu2404AndNotTheFreeThreadedOne() throws {
        let entries = try manifest(Real.python)
        let newest = ToolCacheResolver.pick("3.15.*", from: "defaults", tool: .python, manifest: entries, platform: Self.noble)
        #expect(newest?.version == "3.15.2")
        #expect(newest?.url == "https://github.com/actions/python-versions/releases/download/3.15.2-40340363276/python-3.15.2-linux-24.04-arm64.tar.gz")
        let older = ToolCacheResolver.pick("3.12.*", from: "defaults", tool: .python, manifest: entries, platform: Self.noble)
        #expect(older?.url == "https://github.com/actions/python-versions/releases/download/3.12.10-14343898437/python-3.12.10-linux-24.04-arm64.tar.gz")
    }

    @Test func nodeAndGoTakeTheirOneLinuxArm64BuildOfTheNewestVersion() throws {
        let node = ToolCacheResolver.pick("26.*", from: "defaults", tool: .node, manifest: try manifest(Real.node), platform: Self.noble)
        #expect(node?.version == "26.14.0")
        #expect(node?.url == "https://github.com/actions/node-versions/releases/download/26.14.0-46561881984/node-26.14.0-linux-arm64.tar.gz")
        let go = ToolCacheResolver.pick("1.27.*", from: "defaults", tool: .go, manifest: try manifest(Real.go), platform: Self.noble)
        #expect(go?.version == "1.27.4")
        #expect(go?.url == "https://github.com/actions/go-versions/releases/download/1.27.4-42945153609/go-1.27.4-linux-arm64.tar.gz")
    }

    // ruby-builder names every build <tag>-ubuntu-<version>-<arch>.tar.gz, so a ruby-X.Y.Z tag's Ubuntu 24.04 arm64 build is
    // the asset sand looks for, and the other Rubies' tags are not taken for CRuby.
    @Test func rubyLooksForTheAssetNamedAsRubyBuilderNamesItsUbuntuBuilds() throws {
        let tags = try #require(try JSONSerialization.jsonObject(with: Data(Real.rubyBuilder.utf8)) as? [[String: Any]])
        let releases = tags.map { tag in
            let name = tag["tag_name"] as? String ?? ""
            let assets = (tag["assets"] as? [String] ?? []).map {
                ToolCacheResolver.ReleaseJSON.Asset(name: $0, browser_download_url: "https://github.com/ruby/ruby-builder/releases/download/\(name)/\($0)", digest: nil, size: nil)
            }
            return ToolCacheResolver.ReleaseJSON(tag_name: name, draft: nil, prerelease: nil, published_at: nil, assets: assets)
        }
        #expect(releases.count == 6)
        for release in releases {
            #expect(release.assets.contains { $0.name == "\(release.tag_name)-ubuntu-24.04-arm64.tar.gz" }, "\(release.tag_name)")
        }
        #expect(Self.noble.rubyAsset("3.4.7") == "ruby-3.4.7-ubuntu-24.04-arm64.tar.gz")
        #expect(ToolCacheResolver.rubyBuilds(releases, platform: Self.noble).isEmpty)
    }
}
