//
//  DecryptView.swift
//  lara
//
//  Created by neonmodder123 on 23.05.26.
//

import SwiftUI

struct DecryptApp: Identifiable {
    let id = UUID()
    let name: String
    let bundleID: String
    let bundlePath: String
    let executable: String
    let icon: UIImage?
    var isEncrypted: DecryptStatus = .unknown
}

enum DecryptStatus {
    case encrypted, unencrypted, unknown
}

// C callback for esp_probe_run — must be a plain top-level function so Swift can
// hand it over as a @convention(c) function pointer (a closure capturing context
// would not compile).
private func laraESPLogTrampoline(_ line: UnsafePointer<CChar>?) {
    guard let line = line else { return }
    laramgr.shared.logmsg("(esp) \(String(cString: line))")
}

struct DecryptView: View {
    @ObservedObject private var mgr = laramgr.shared
    @State private var query = ""
    @State private var apps: [DecryptApp] = []
    @State private var decryptingbid: String? = nil
    @State private var errormsg: String? = nil
    @State private var pendingdecrypt: DecryptApp? = nil
    @State private var esprunningbid: String? = nil
    @State private var espresult: String? = nil
    @State private var espsuccess: Bool? = nil
    @State private var espBox = true
    @State private var espHealth = true
    @State private var espSkeleton = false
    @State private var espDistance = true

    private let documentspath = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first ?? ""

    private var filteredapps: [DecryptApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return apps }
        let q = trimmed.lowercased()
        return apps.filter { $0.name.lowercased().contains(q) || $0.bundleID.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !mgr.sbxready {
                    Section {
                        Text("Sandbox escape not ready. Run the sandbox escape first.")
                            .foregroundColor(.secondary)
                    } header: { Text("Status") }
                }

                HStack {
                    TextField("Search", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(action: loadApps) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!mgr.sbxready || decryptingbid != nil)
                }

                if let error = errormsg {
                    Section {
                        PlainAlert(title: "Error", icon: "exclamationmark.triangle", text: error, color: .red)
                    }
                }

                if let esp = espresult {
                    Section {
                        Text(esp)
                            .font(.footnote)
                            .foregroundColor(espsuccess == true ? .green : .red)
                    } header: {
                        HeaderLabel(text: "ESP Probe", icon: "scope")
                    }
                }

                Section {
                    Toggle("Player Box", isOn: $espBox)
                    Toggle("Health", isOn: $espHealth)
                    Toggle("Skeleton", isOn: $espSkeleton)
                    Toggle("Distance", isOn: $espDistance)
                    Text("These options are configured in Lara. The game overlay is display-only and does not handle touches.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } header: {
                    HeaderLabel(text: "ESP Settings", icon: "scope")
                }

                Section {
                    if filteredapps.isEmpty {
                        Text(L(query.isEmpty ? "Loading..." : "No matches."))
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(filteredapps) { app in
                            let ispubg = (app.bundleID == "com.tencent.ig" || app.executable == "ShadowTrackerExtra")
                            let runEspAction: (() -> Void)? = ispubg ? { runESP(app) } : nil
                            AppRow(app: app,
                                   isdecrypting: decryptingbid == app.bundleID,
                                   ondecrypt: { startDecrypt(app) },
                                   onrunesp: runEspAction,
                                   isrunningesp: esprunningbid == app.bundleID)
                        }
                    }
                } header: {
                    HeaderLabel(text: "Installed Apps", icon: "app.badge")
                }
            }
            .navigationTitle("App Decrypt")
        }
        .onAppear {
            set_log_callback { msg in
                guard let msg = msg else { return }
                let s = String(cString: msg)
                DispatchQueue.main.async {
                    laramgr.shared.logmsg("(decrypt) \(s)")
                }
            }
            if mgr.sbxready { loadApps() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            if let app = pendingdecrypt {
                pendingdecrypt = nil
                let pid = find_process_pid(app.executable)
                if pid > 0 {
                    doDecrypt(app, pid: pid)
                } else {
                    errormsg = "App is not running, try again."
                    decryptingbid = nil
                }
            }
        }
        .onChange(of: mgr.sbxready) { ready in
            if ready { loadApps() } else { apps.removeAll() }
        }
    }

    func loadApps() {
        guard mgr.sbxready else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            var results: [DecryptApp] = []
            let bundleFolder = "/private/var/containers/Bundle/Application"

            guard let bundles = try? FileManager.default.contentsOfDirectory(atPath: bundleFolder) else {
                DispatchQueue.main.async { apps.removeAll() }
                return
            }

            for bundle in bundles {
                let appPath = bundleFolder + "/" + bundle
                guard let contents = try? FileManager.default.contentsOfDirectory(atPath: appPath) else { continue }
                for item in contents {
                    guard item.hasSuffix(".app") else { continue }
                    let fullAppPath = appPath + "/" + item
                    let infoPath = fullAppPath + "/Info.plist"
                    guard let info = NSDictionary(contentsOfFile: infoPath) else { continue }

                    let executable = info["CFBundleExecutable"] as? String ?? ""
                    if executable.isEmpty { continue }
                    let bundleid = info["CFBundleIdentifier"] as? String ?? ""
                    let name = (info["CFBundleDisplayName"] as? String) ??
                               (info["CFBundleName"] as? String) ??
                               (item as NSString).deletingPathExtension

                    var icon: UIImage? = nil
                    if let icons = info["CFBundleIcons"] as? [String: Any],
                       let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
                       let iconfiles = primary["CFBundleIconFiles"] as? [String],
                       let iconname = iconfiles.last {
                        let iconpath = fullAppPath + "/" + iconname
                        if let img = UIImage(contentsOfFile: iconpath) { icon = img }
                        else if let img = UIImage(contentsOfFile: iconpath + "@2x.png") { icon = img }
                        else if let img = UIImage(contentsOfFile: iconpath + ".png") { icon = img }
                    }

                    let encResult = is_encrypted(fullAppPath, executable)
                    let status: DecryptStatus
                    if encResult > 0 { status = .encrypted }
                    else if encResult == 0 { status = .unencrypted }
                    else { status = .unknown }

                    results.append(DecryptApp(
                        name: name, bundleID: bundleid, bundlePath: fullAppPath,
                        executable: executable,
                        icon: icon ?? UIImage(named: "unknown"),
                        isEncrypted: status
                    ))
                    break
                }
            }

            results.sort { $0.name.lowercased() < $1.name.lowercased() }
            DispatchQueue.main.async { apps = results }
        }
    }

    func startDecrypt(_ app: DecryptApp) {
        guard decryptingbid == nil && pendingdecrypt == nil else { return }
        guard mgr.dsready else { errormsg = "Kernel R/W not ready, run the exploit first."; return }
        guard mgr.sbxready else { errormsg = "Sandbox not escaped."; return }

        let appurl = URL(fileURLWithPath: app.bundlePath)
        var total: Int64 = 0
        if let enumerator = FileManager.default.enumerator(at: appurl, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let furi as URL in enumerator {
                if let fs = (try? furi.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += Int64(fs)
                }
            }
        }
        if total > 200 * 1024 * 1024 {
            Alertinator.shared.alert(
                title: "Large App",
                body: "This app is over 200 MB, decryption may take a while.",
                actionLabel: "Continue",
                action: { self.runDecrypt(app) }
            )
            return
        }
        runDecrypt(app)
    }

    func runDecrypt(_ app: DecryptApp) {
        errormsg = nil
        decryptingbid = app.bundleID

        let pid = find_process_pid(app.executable)
        if pid > 0 {
            doDecrypt(app, pid: pid)
        } else {
            pendingdecrypt = app

            var bgTask: UIBackgroundTaskIdentifier = .invalid
            bgTask = UIApplication.shared.beginBackgroundTask(withName: "AutoResumeDecrypt") {
                UIApplication.shared.endBackgroundTask(bgTask)
            }

            let ret = launch_app(app.bundleID)
            guard ret == 0 else {
                UIApplication.shared.endBackgroundTask(bgTask)
                pendingdecrypt = nil
                decryptingbid = nil
                errormsg = "Could not launch app. Open it manually."
                return
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.5) {
                launch_app(Bundle.main.bundleIdentifier!)
                usleep(500000)

                if self.pendingdecrypt != nil {
                    self.pendingdecrypt = nil
                    let foundPid = find_process_pid(app.executable)
                    if foundPid > 0 {
                        DispatchQueue.main.async {
                            self.doDecrypt(app, pid: foundPid)
                        }
                    } else {
                        DispatchQueue.main.async {
                            self.decryptingbid = nil
                            self.errormsg = "Process not found after launch. Try manually."
                        }
                    }
                }

                DispatchQueue.main.async {
                    UIApplication.shared.endBackgroundTask(bgTask)
                }
            }
        }
    }

    func runESP(_ app: DecryptApp) {
        guard esprunningbid == nil else { return }
        guard mgr.dsready else {
            espsuccess = false
            espresult = "FAILED: Kernel R/W not ready, run the exploit first."
            return
        }
        guard mgr.sbxready else {
            espsuccess = false
            espresult = "FAILED: Sandbox not escaped."
            return
        }

        esprunningbid = app.bundleID
        espresult = nil
        espsuccess = nil

        // The overlay lives in SpringBoard (RemoteCall session).  The moment
        // lara gets suspended in the background, nobody answers that session
        // any more: SpringBoard's main thread stays parked, the UI freezes and
        // the watchdog resprings after 60 s.  The silent-audio keepalive holds
        // the app alive while the overlay runs, so ESP keeps drawing over the
        // game.  Started here if it is not already on, and stopped again when
        // the overlay run ends.
        var autoKeepalive = false
        if !kaenabled {
            toggleka()
            autoKeepalive = kaenabled
        }

        let execName = app.executable
        var featureMask: UInt32 = 0
        if espBox { featureMask |= 1 << 0 }
        if espHealth { featureMask |= 1 << 1 }
        if espSkeleton { featureMask |= 1 << 2 }
        if espDistance { featureMask |= 1 << 3 }
        DispatchQueue.global(qos: .userInitiated).async {
            let pid = find_process_pid(execName)
            var buf = [CChar](repeating: 0, count: 512)
            let ret: Int32 = buf.withUnsafeMutableBufferPointer { ptr in
                esp_esp_overlay_run(pid, execName, featureMask, laraESPLogTrampoline, ptr.baseAddress, ptr.count)
            }
            let summary = String(cString: buf)
            DispatchQueue.main.async {
                esprunningbid = nil
                espsuccess = (ret == 0)
                espresult = summary
                if autoKeepalive && kaenabled {
                    toggleka()
                }
            }
        }
    }

    func doDecrypt(_ app: DecryptApp, pid: pid_t) {
        let appName = (app.bundlePath as NSString).lastPathComponent
        let ipaName = app.name
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .appending(".ipa")
        let workDir = documentspath + "/Decrypted/.tmp_" + app.bundleID
        let destAppPath = workDir + "/" + appName
        let payloadDir = workDir + "/Payload"
        let payloadAppPath = payloadDir + "/" + appName
        let ipaPath = documentspath + "/Decrypted/" + ipaName

        laramgr.shared.logmsg("(decrypt) decrypting \(app.bundleID)...")

        DispatchQueue.global(qos: .userInitiated).async {
            let fm = FileManager.default

            try? fm.removeItem(atPath: workDir)
            try? fm.createDirectory(atPath: payloadDir, withIntermediateDirectories: true)

            guard let enumerator = fm.enumerator(atPath: app.bundlePath) else {
                DispatchQueue.main.async {
                    decryptingbid = nil
                    errormsg = "Failed to enumerate bundle for copy"
                    laramgr.shared.logmsg("(decrypt) cannot enumerate \(app.bundlePath)")
                }
                return
            }

            for case let subpath as String in enumerator {
                let src = (app.bundlePath as NSString).appendingPathComponent(subpath)
                let dst = (destAppPath as NSString).appendingPathComponent(subpath)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: src, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    try? fm.createDirectory(atPath: dst, withIntermediateDirectories: true)
                } else {
                    try? fm.copyItem(atPath: src, toPath: dst)
                }
            }

            let mainBinary = destAppPath + "/" + app.executable
            let mainRet = decrypt_binary_pid((app.bundlePath + "/" + app.executable), pid, mainBinary)
            guard mainRet == 0 else {
                DispatchQueue.main.async {
                    decryptingbid = nil
                    errormsg = "Failed to decrypt main binary"
                    laramgr.shared.logmsg("(decrypt) main binary decrypt failed")
                }
                return
            }

            let srcFrameworks = app.bundlePath + "/Frameworks"
            var srcFwSt = stat()
            if stat(srcFrameworks, &srcFwSt) == 0 {
                let frameworksPath = destAppPath + "/Frameworks"
                let frameworks = (try? fm.contentsOfDirectory(atPath: frameworksPath)) ?? []
                for fw in frameworks where fw.hasSuffix(".framework") {
                    let fwName = (fw as NSString).deletingPathExtension
                    let fwBinary = frameworksPath + "/" + fw + "/" + fwName
                    if !fm.fileExists(atPath: fwBinary) { continue }
                    if is_encrypted_path(fwBinary) > 0 {
                        let fwRet = decrypt_binary_pid(fwBinary, pid, fwBinary)
                        if fwRet != 0 {
                            laramgr.shared.logmsg("(decrypt) framework \(fwName) decrypt failed")
                        }
                    }
                }
            }

            do {
                try fm.moveItem(atPath: destAppPath, toPath: payloadAppPath)
            } catch {
                DispatchQueue.main.async {
                    decryptingbid = nil
                    errormsg = "Failed to move app bundle: \(error.localizedDescription)"
                    laramgr.shared.logmsg("(decrypt) move failed: \(error.localizedDescription)")
                }
                return
            }

            do {
                try createZipArchive(
                    fromDirectory: URL(fileURLWithPath: workDir, isDirectory: true),
                    to: URL(fileURLWithPath: ipaPath)
                )
            } catch {
                DispatchQueue.main.async {
                    decryptingbid = nil
                    errormsg = "Failed to create ipa: \(error.localizedDescription)"
                    laramgr.shared.logmsg("(decrypt) zip failed: \(error.localizedDescription)")
                }
                return
            }

            try? fm.removeItem(atPath: workDir)

            DispatchQueue.main.async {
                decryptingbid = nil
                laramgr.shared.logmsg("(decrypt) ipa saved to \(ipaPath)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    presentShareSheet(with: URL(fileURLWithPath: ipaPath))
                }
            }
        }
    }
}

struct AppRow: View {
    let app: DecryptApp
    let isdecrypting: Bool
    let ondecrypt: () -> Void
    let onrunesp: (() -> Void)?
    let isrunningesp: Bool

    var body: some View {
        HStack {
            if let icon = app.icon {
                Image(uiImage: icon)
                    .resizable().frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            } else {
                Image("unknown")
                    .resizable().frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).font(.headline)
                Text(app.bundleID).font(.caption).foregroundColor(.gray)
                HStack(spacing: 4) {
                    switch app.isEncrypted {
                    case .encrypted:
                        Text("Encrypted").font(.caption2).foregroundStyle(.orange)
                    case .unencrypted:
                        Text("Unencrypted").font(.caption2).foregroundStyle(.green)
                    case .unknown:
                        Text("Not eligible").font(.caption2).foregroundStyle(.gray)
                    }
                }
            }

            Spacer()

            if let onrunesp = onrunesp {
                Button(action: onrunesp) {
                    if isrunningesp { ProgressView() }
                    else { Text("Run ESP").font(.caption).bold() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isrunningesp)
            }

            switch app.isEncrypted {
            case .encrypted:
                Button(action: ondecrypt) {
                    if isdecrypting { ProgressView() }
                    else { Text("Decrypt") }
                }
                .disabled(isdecrypting)
            case .unknown:
                Button(action: ondecrypt) {
                    if isdecrypting { ProgressView() }
                    else { Text("Decrypt") }
                }
                .disabled(true)
            case .unencrypted:
                Image(systemName: "checkmark.circle").foregroundColor(.green)
            }
        }
        .opacity(isdecrypting ? 0.6 : 1.0)
    }
}


