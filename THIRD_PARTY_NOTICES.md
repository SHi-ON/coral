# Third-party notices

Coral depends on the packages below, pinned exactly in `Package.swift` with the
committed `Package.resolved`. Versions are the `Package.resolved` pins.

| Package | Version | License | Upstream |
|---|---|---|---|
| swift-argument-parser | 1.8.2 | Apache License 2.0 | https://github.com/apple/swift-argument-parser |
| swift-subprocess | 1.0.3 | Apache License 2.0 | https://github.com/swiftlang/swift-subprocess |
| swift-system | 1.9.1 | Apache License 2.0 | https://github.com/apple/swift-system |
| TOMLDecoder | 0.4.5 | MIT License | https://github.com/dduan/TOMLDecoder |

swift-subprocess brings in swift-system, which is why swift-system is pinned too.

SQLite is not a package dependency. Coral uses the system SQLite library that
ships with macOS, through a small wrapper of its own. Its version is the system's;
it is not pinned in `Package.resolved`. SQLite itself is in the public domain.
