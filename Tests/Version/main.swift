import Foundation

func check(_ ok: Bool, _ what: String) { if !ok { print("FAIL \(what)"); exit(1) } }
check(Version.isNewer("0.6.0", than: "0.5.0"), "0.6.0 > 0.5.0")
check(Version.isNewer("0.10.0", than: "0.9.9"), "0.10.0 > 0.9.9")
check(Version.isNewer("1.0.0", than: "0.99.0"), "1.0.0 > 0.99.0")
check(!Version.isNewer("0.5.0", than: "0.5.0"), "same")
check(!Version.isNewer("0.4.0", than: "0.5.0"), "older")
check(!Version.isNewer("0.6.0-beta", than: "0.5.0"), "prerelease")
check(!Version.isRelease("0.0.0-ci") && !Version.isRelease("1..2") && !Version.isRelease(""), "not releases")
print("Version tests passed")
