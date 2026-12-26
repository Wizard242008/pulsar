import AppKit
import Security

// Update checking against GitHub Releases.
//
// No Sparkle and no appcast: the app is not notarised, so the whole framework would be more moving
// parts than value. This uses the public Releases API, compares semantic versions, and installs by
// replacing the bundle and relaunching.

enum Updater {

    static let repository = "Wizard242008/pulsar"

    struct Release {
        let version: String        // normalised, e.g. "2.1.0"
        let tag: String            // as published, e.g. "v2.1.0"
        let notes: String
        let pageURL: URL?
        let dmgURL: URL?
    }

    enum Result {
        case upToDate(current: String)
        case available(Release)
        case failed(String)
    }

    // MARK: - version comparison

    /// "v2.1" -> [2, 1, 0]. Missing components count as zero so 2.0 and 2.0.0 compare equal.
    static func components(_ raw: String) -> [Int] {
        let trimmed = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        let core = trimmed.split(separator: "-").first.map(String.init) ?? trimmed
        var parts = core.split(separator: ".").map { Int($0) ?? 0 }
        while parts.count < 3 { parts.append(0) }
        return parts
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = components(candidate), b = components(current)
        for index in 0..<max(a.count, b.count) {
            let lhs = index < a.count ? a[index] : 0
            let rhs = index < b.count ? b[index] : 0
            if lhs != rhs { return lhs > rhs }
        }
        return false
    }

    static var currentVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
    }

    // MARK: - checking

    static func check(completion: @escaping (Result) -> Void) {
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            completion(.failed("Bad URL"))
            return
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Pulsar/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15

        URLSession.shared.dataTask(with: request) { data, response, error in
            let finish: (Result) -> Void = { result in
                DispatchQueue.main.async { completion(result) }
            }
            if let error {
                finish(.failed(error.localizedDescription))
                return
            }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                finish(.failed("GitHub answered with status \(http.statusCode)"))
                return
            }
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = object["tag_name"] as? String else {
                finish(.failed("Unexpected response from GitHub"))
                return
            }

            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            guard isNewer(version, than: currentVersion) else {
                finish(.upToDate(current: currentVersion))
                return
            }

            let assets = object["assets"] as? [[String: Any]] ?? []
            let dmg = assets.first { ($0["name"] as? String)?.hasSuffix(".dmg") == true }
            let release = Release(
                version: version,
                tag: tag,
                notes: (object["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                pageURL: (object["html_url"] as? String).flatMap(URL.init(string:)),
                dmgURL: (dmg?["browser_download_url"] as? String).flatMap(URL.init(string:))
            )
            finish(.available(release))
        }.resume()
    }

    // MARK: - verifying

    /// Whether the bundle at `url` is intact and signed by whoever signed the running app.
    ///
    /// The installer replaces the app and clears its quarantine flag, so nothing else would ever
    /// check the download — and what it installs inherits the Accessibility permission. Returns a
    /// reason when the bundle must not be installed, nil when it is good.
    static func signatureProblem(at url: URL) -> String? {
        var me: SecCode?
        var mine: SecStaticCode?
        var requirement: SecRequirement?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine, [], &requirement) == errSecSuccess, let requirement else {
            return "This copy of Pulsar is not signed, so the update cannot be verified. Download it from GitHub instead."
        }
        var candidate: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &candidate) == errSecSuccess, let candidate else {
            return "The download is not a valid app."
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(candidate, flags, requirement) == errSecSuccess else {
            return "The download is not signed by the same developer as this copy, so it was not installed."
        }
        return nil
    }

    // MARK: - installing

    /// On success (`nil`) the caller must quit: the installer is waiting for this process to exit.
    ///
    /// Download the release DMG, copy the app out of it, swap it into /Applications and relaunch.
    ///
    /// The swap runs in a detached shell script: this process is the old bundle, so it has to be
    /// able to finish exiting before its own replacement is put in place.
    static func install(_ release: Release, completion: @escaping (String?) -> Void) {
        guard let dmgURL = release.dmgURL else {
            completion("This release has no .dmg attached.")
            return
        }

        let work = FileManager.default.temporaryDirectory.appendingPathComponent("pulsar-update", isDirectory: true)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let dmg = work.appendingPathComponent("Pulsar-\(release.version).dmg")

        URLSession.shared.downloadTask(with: dmgURL) { location, response, error in
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                DispatchQueue.main.async { completion("Download failed (status \(http.statusCode))") }
                return
            }
            guard let location, error == nil else {
                DispatchQueue.main.async { completion(error?.localizedDescription ?? "Download failed") }
                return
            }
            try? FileManager.default.removeItem(at: dmg)
            guard (try? FileManager.default.moveItem(at: location, to: dmg)) != nil else {
                DispatchQueue.main.async { completion("Could not save the download") }
                return
            }

            let mountPoint = work.appendingPathComponent("mnt")
            try? FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)

            let attach = Process()
            attach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            attach.arguments = ["attach", dmg.path, "-nobrowse", "-quiet", "-mountpoint", mountPoint.path]
            do { try attach.run(); attach.waitUntilExit() } catch {
                DispatchQueue.main.async { completion("Could not mount the disk image") }
                return
            }
            guard attach.terminationStatus == 0 else {
                DispatchQueue.main.async { completion("The disk image is damaged") }
                return
            }

            // Every path past this point must detach the image. A failed copy used to return early
            // and leave the volume mounted until the next reboot.
            func detach() {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
                process.arguments = ["detach", mountPoint.path, "-quiet", "-force"]
                if (try? process.run()) != nil { process.waitUntilExit() }
            }

            let staged = work.appendingPathComponent("Pulsar.app")
            try? FileManager.default.removeItem(at: staged)
            let copy = Process()
            copy.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            copy.arguments = [mountPoint.appendingPathComponent("Pulsar.app").path, staged.path]
            let copied = (try? copy.run()) != nil
            if copied { copy.waitUntilExit() }
            detach()
            guard copied, copy.terminationStatus == 0 else {
                DispatchQueue.main.async { completion("Could not copy the new app") }
                return
            }

            guard FileManager.default.fileExists(atPath: staged.path) else {
                DispatchQueue.main.async { completion("The disk image did not contain Pulsar.app") }
                return
            }

            if let problem = signatureProblem(at: staged) {
                DispatchQueue.main.async { completion(problem) }
                return
            }

            // The script waits for this process to exit before swapping. Without the wait, `open`
            // only activates the old instance, and the new one quits on the single-instance check.
            let oldPid = ProcessInfo.processInfo.processIdentifier
            let script = work.appendingPathComponent("swap.sh")
            let body = """
            #!/bin/bash
            APP=/Applications/Pulsar.app
            for _ in $(seq 1 75); do kill -0 \(oldPid) 2>/dev/null || break; sleep 0.2; done
            # Copy next to the old app first and swap only once the copy is complete, so a full disk
            # or an interrupted copy leaves the working version in place.
            rm -rf "$APP.new" "$APP.old"
            if /usr/bin/ditto "\(staged.path)" "$APP.new"; then
                /usr/bin/xattr -dr com.apple.quarantine "$APP.new" 2>/dev/null
                [ -e "$APP" ] && mv "$APP" "$APP.old"
                if mv "$APP.new" "$APP"; then rm -rf "$APP.old"; else mv "$APP.old" "$APP"; fi
            fi
            rm -rf "$APP.new"
            # Through LaunchServices, not `launchctl kickstart`: a loaded agent still holds the old
            # binary's signature and the new one is killed on launch.
            LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
            [ -x "$LSR" ] && "$LSR" -f "$APP" >/dev/null 2>&1
            for _ in 1 2 3; do
                /usr/bin/open "$APP"
                sleep 2
                /usr/bin/pgrep -x Pulsar >/dev/null && break
            done
            """
            guard (try? body.write(to: script, atomically: true, encoding: .utf8)) != nil else {
                DispatchQueue.main.async { completion("Could not start the installer") }
                return
            }

            let swap = Process()
            swap.executableURL = URL(fileURLWithPath: "/bin/bash")
            swap.arguments = [script.path]
            do {
                try swap.run()
                DispatchQueue.main.async { completion(nil) }
            } catch {
                DispatchQueue.main.async { completion("Could not start the installer") }
            }
        }.resume()
    }
}
