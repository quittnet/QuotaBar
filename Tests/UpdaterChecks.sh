#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
root=$(mktemp -d "${TMPDIR:-/tmp}/quotabar-update-check.XXXXXX")
chmod 700 "${root}"
sparkle=$(./fetch-sparkle.sh)
server_pid=
cleanup() {
    if [ -f "${root}/pid" ]; then kill "$(cat "${root}/pid")" 2>/dev/null || true; fi
    if [ -n "${server_pid}" ]; then kill "${server_pid}" 2>/dev/null || true; fi
    rm -r "${root}" "${sparkle}"
}
trap cleanup EXIT HUP INT TERM
cat > "${root}/Keys.swift" <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
let root = URL(fileURLWithPath: CommandLine.arguments[1])
try key.rawRepresentation.base64EncodedData().write(to: root.appendingPathComponent("private"))
try key.publicKey.rawRepresentation.base64EncodedData().write(to: root.appendingPathComponent("public"))
SWIFT
xcrun swift -module-cache-path "${root}/modules" "${root}/Keys.swift" "${root}"
chmod 600 "${root}/private"
cat > "${root}/Main.swift" <<'SWIFT'
import AppKit
import Foundation
@main enum UpdateCheck {
    @MainActor static func main() {
        let app = NSApplication.shared
        let root = URL(fileURLWithPath: Bundle.main.infoDictionary!["QuotaBarTestRoot"] as! String)
        let build = Bundle.main.infoDictionary!["CFBundleVersion"] as! String
        try! Data(String(ProcessInfo.processInfo.processIdentifier).utf8).write(to: root.appendingPathComponent("pid"))
        try! Data(build.utf8).write(to: root.appendingPathComponent("launched-" + build))
        let scheduled = build == "1" && FileManager.default.fileExists(atPath: root.appendingPathComponent("scheduled").path)
        let sparkleDefaults = UserDefaults(suiteName: Bundle.main.infoDictionary!["SUDefaultsDomain"] as! String)!
        sparkleDefaults.set(scheduled, forKey: "SUEnableAutomaticChecks")
        if scheduled {
            app.setActivationPolicy(.accessory)
            let preferences = UserDefaults(suiteName: root.appendingPathComponent("app-preferences").path)!
            preferences.set("codex", forKey: "providerSelection")
            let delegate = AppDelegate(
                resetStore: UsageResets(file: root.appendingPathComponent("pending")),
                defaults: preferences, monitorNetwork: false,
                readCodex: { _ in QuotaReading(fetchedAt: Date(), windows: []) })
            app.delegate = delegate
            // Open the same menu bar button as a user once Sparkle discovers the scheduled release.
            // The external UI driver must then find and press the production reminder in the dropdown.
            Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { timer in
                MainActor.assumeIsolated {
                    guard UpdateController.shared.pendingUpdateVersion == "0.0.2",
                        let button = delegate.item?.button, button.window?.screen != nil
                    else { return }
                    precondition(app.activationPolicy() == .accessory && !delegate.dropdown.isVisible)
                    precondition(!app.windows.contains { $0.isVisible && $0.title == "Software Update" })
                    timer.invalidate()
                    button.performClick(nil)
                }
            }
            withExtendedLifetime(delegate) { app.run() }
            return
        }
        app.setActivationPolicy(.regular)
        UpdateController.shared.start()
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("stress").path) {
            for enabled in [true, false, true, false] {
                UpdateController.shared.automaticallyChecksForUpdates = enabled
                precondition(UpdateController.shared.automaticallyChecksForUpdates == enabled)
            }
        }
        // checkForUpdates() does nothing until Sparkle can check. A helper left by the previous test app can
        // delay that, so retry once per second instead of relying on a single request after launch.
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
            MainActor.assumeIsolated {
                guard UpdateController.shared.canCheckForUpdates else { return }
                timer.invalidate()
                UpdateController.shared.checkForUpdates()
            }
        }
        app.run()
    }
}
SWIFT
mkdir -p "${root}/feed" "${root}/installed"
if [ "${QUOTABAR_STRESS:-0}" = 1 ]; then touch "${root}/stress"; fi
python3 -u - "${root}" <<'PY' > "${root}/http.log" 2>&1 &
import http.server, pathlib, sys, time
root=pathlib.Path(sys.argv[1])
class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(root/'feed'), **kwargs)

    def do_GET(self):
        # Deliver the scheduled release after Sparkle's three-second launch-time immediate-focus window.
        if self.path.split('?', 1)[0] == '/appcast.xml' and (root/'scheduled').exists():
            time.sleep(5)
        super().do_GET()

server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
(root/'port').write_text(str(server.server_address[1]))
server.serve_forever()
PY
server_pid=$!
for _ in $(seq 1 50); do
    [ ! -f "${root}/port" ] || break
    sleep 0.1
done
test -f "${root}/port"
port=$(cat "${root}/port")
set --
for source in Sources/*.swift; do
    if [ "${source}" != Sources/Main.swift ]; then set -- "$@" "${source}"; fi
done
target_arch=$(uname -m)
xcrun swiftc -module-cache-path "${root}/modules" -parse-as-library -target "${target_arch}-apple-macosx14.0" \
    -F "${sparkle}" -framework Sparkle -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
    "$@" "${root}/Main.swift" -o "${root}/QuotaBarUpdateCheck"
for build in 1 2; do
    app="${root}/build-${build}/QuotaBar Update Check.app"
    mkdir -p "${app}/Contents/MacOS" "${app}/Contents/Frameworks"
    cp "${root}/QuotaBarUpdateCheck" "${app}/Contents/MacOS/QuotaBarUpdateCheck"
    ditto --noextattr --norsrc "${sparkle}/Sparkle.framework" "${app}/Contents/Frameworks/Sparkle.framework"
    python3 - "${app}/Contents/Info.plist" "${root}" "${build}" "${port}" <<'PY'
import plistlib,sys,pathlib
path,root,build,port=sys.argv[1:]
info=dict(SUDefaultsDomain=str(pathlib.Path(root, 'sparkle-preferences')),CFBundleIdentifier='app.quotabar.update-check',CFBundleName='QuotaBar Update Check',CFBundleExecutable='QuotaBarUpdateCheck',CFBundleVersion=build,CFBundleShortVersionString='0.0.'+build,CFBundlePackageType='APPL',LSMinimumSystemVersion='14.0',QuotaBarTestRoot=root,SUPublicEDKey=pathlib.Path(root,'public').read_text(),SUFeedURL=f'http://127.0.0.1:{port}/appcast.xml',SUEnableAutomaticChecks=False,SUAutomaticallyUpdate=False,SUVerifyUpdateBeforeExtraction=True,SURequireSignedFeed=True,SUSignedFeedFailureExpirationInterval=0,NSAppTransportSecurity={'NSAllowsLocalNetworking':True,'NSAllowsArbitraryLoads':True})
with open(path,'wb') as file: plistlib.dump(info,file)
PY
    ./sign-quotabar.sh "${app}" "${root}" -
done
ditto -c -k --norsrc --keepParent "${root}/build-2/QuotaBar Update Check.app" "${root}/feed/QuotaBar-macOS.zip"
signature=$("${sparkle}/bin/sign_update" --ed-key-file "${root}/private" -p "${root}/feed/QuotaBar-macOS.zip")
python3 - "${root}" "${port}" "${signature}" <<'PY'
import pathlib,sys
root=pathlib.Path(sys.argv[1]); port,sig=sys.argv[2:]
(root/'feed/appcast.xml').write_text(f'''<?xml version="1.0" encoding="utf-8"?><rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>QuotaBar Test</title><item><title>Test Update</title><sparkle:version>2</sparkle:version><sparkle:shortVersionString>0.0.2</sparkle:shortVersionString><sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion><enclosure url="http://127.0.0.1:{port}/QuotaBar-macOS.zip" sparkle:edSignature="{sig}" length="{(root/'feed/QuotaBar-macOS.zip').stat().st_size}" type="application/octet-stream" /></item></channel></rss>''')
PY
"${sparkle}/bin/sign_update" --ed-key-file "${root}/private" "${root}/feed/appcast.xml"
# Resolve the SwiftUI reminder through native Accessibility. System Events can
# return specifiers for these children without being able to resolve them.
cat > "${root}/ReminderAX.swift" <<'SWIFT'
import ApplicationServices
import Foundation

func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

func findReminder(in element: AXUIElement, titled title: String) -> AXUIElement? {
    if attribute(element, kAXRoleAttribute) as? String == kAXButtonRole,
        [kAXTitleAttribute, kAXDescriptionAttribute].contains(where: { attribute(element, $0) as? String == title })
    {
        return element
    }
    let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    for child in children {
        if let reminder = findReminder(in: child, titled: title) { return reminder }
    }
    return nil
}

guard AXIsProcessTrusted() else {
    fputs("Enable Accessibility for the graphical test runner in System Settings → Privacy & Security.\n", stderr)
    exit(1)
}
let application = AXUIElementCreateApplication(pid_t(CommandLine.arguments[1])!)
let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] ?? []
let title = "Update to QuotaBar 0.0.2…"
guard let panel = windows.first(where: { attribute($0, kAXTitleAttribute) as? String == "QuotaBar" }),
    let reminder = findReminder(in: panel, titled: title)
else {
    fputs("The versioned update reminder was missing from the usage dropdown.\n", stderr)
    exit(1)
}
let result = AXUIElementPerformAction(reminder, kAXPressAction as CFString)
guard result == .success else {
    fputs("Could not press the versioned update reminder (AX error \(result.rawValue)).\n", stderr)
    exit(1)
}
SWIFT
xcrun swiftc -module-cache-path "${root}/modules" "${root}/ReminderAX.swift" -o "${root}/reminder-ax"
ui() {
    pid=$(cat "${root}/pid") || return 1
    if [ "$1" = reminder ]; then
        "${root}/reminder-ax" "${pid}"
        return $?
    fi
    osascript - "${pid}" "$1" <<'APPLESCRIPT'
on run argv
    tell application "System Events"
        tell first application process whose unix id is (item 1 of argv as integer)
            if item 2 of argv is "read" then return value of every static text of window 1
            click button (item 2 of argv) of window 1
        end tell
    end tell
end run
APPLESCRIPT
}
# Sparkle can replace or close its window between steps, so retry a click briefly before failing.
click() {
    for _ in $(seq 1 50); do
        # shellcheck disable=SC2310
        if ui "$1" >/dev/null 2>&1; then return; fi
        sleep 0.2
    done
    ui "$1"
}
wait_for() {
    expected=$1
    for _ in $(seq 1 100); do
        # A missing window is expected while Sparkle prepares its UI. Both ui commands return errors explicitly.
        # shellcheck disable=SC2310
        window_text=$(ui read 2>/dev/null) || window_text=
        if printf '%s\n' "${window_text}" | grep -Eiq "${expected}"; then
            matched_text=${window_text}
            return
        fi
        sleep 0.2
    done
    ui read
    echo "Timed out waiting for ${expected}" >&2
    exit 1
}
launch_old() {
    if [ -f "${root}/pid" ]; then
        kill "$(cat "${root}/pid")" 2>/dev/null || true
        sleep 1
    fi
    if [ -d "${root}/installed/QuotaBar Update Check.app" ]; then
        mv "${root}/installed/QuotaBar Update Check.app" "${root}/previous-${1}.app"
    fi
    ditto --norsrc "${root}/build-1/QuotaBar Update Check.app" "${root}/installed/QuotaBar Update Check.app"
    mkdir -p "${root}/profile"
    if [ -f "${root}/scheduled" ]; then
        open -g -n --env "CFFIXED_USER_HOME=${root}/profile" --env "HOME=${root}/profile" \
            --env "CODEX_HOME=${root}/profile/codex" "${root}/installed/QuotaBar Update Check.app"
        click reminder
        rm "${root}/scheduled"
    else
        open -n --env "CFFIXED_USER_HOME=${root}/profile" --env "HOME=${root}/profile" "${root}/installed/QuotaBar Update Check.app"
    fi
    wait_for "${2:-new version}"
}
assert_installed_build() {
    actual=$(plutil -extract CFBundleVersion raw "${root}/installed/QuotaBar Update Check.app/Contents/Info.plist")
    test "${actual}" = "$1"
}
touch "${root}/scheduled"
launch_old valid
printf 'Opened the scheduled update from the accessory app dropdown.\n'
click 'Install Update'
wait_for 'Ready to Install'
click 'Install and Relaunch'
for _ in $(seq 1 100); do
    [ ! -f "${root}/launched-2" ] || break
    sleep 0.2
done
relaunched=$(cat "${root}/launched-2")
test "${relaunched}" = 2
assert_installed_build 2
printf 'Signed update installed and relaunched build 2.\n'
if [ "${QUOTABAR_STRESS:-0}" = 1 ]; then
    wait_for 'up to date|latest version|newest version'
    mv "${root}/feed/appcast.xml" "${root}/saved-feed.xml"
    launch_old missing-feed 'Update Error|error occurred'
    assert_installed_build 1
    mv "${root}/saved-feed.xml" "${root}/feed/appcast.xml"
    launch_old restored-feed
    printf 'Current build reported up to date. A missing feed surfaced an error; restoring the signed feed offered the update again.\n'
fi
printf 'tampered' >> "${root}/feed/QuotaBar-macOS.zip"
launch_old tampered
click 'Install Update'
wait_for 'improperly signed'
assert_installed_build 1
printf 'Tampered update rejected, installed build remained 1.\n'
# Dismissing the rejection is cleanup only; the next launch replaces this process either way.
# shellcheck disable=SC2310
click 'Cancel Update' || printf 'The rejection window closed before Cancel Update; continuing with a fresh launch.\n'
python3 - "${root}/feed/appcast.xml" <<'PYCODE'
from pathlib import Path
import sys
feed = Path(sys.argv[1])
feed.write_text(feed.read_text().replace('Test Update', 'Tampered Update'))
PYCODE
launch_old invalid-feed 'Update Error'
assert_installed_build 1
# Check the error window's text as it was matched: Sparkle may close or replace the window right after.
if printf '%s\n' "${matched_text}" | grep -q 'new version'; then exit 1; fi
printf 'Tampered signed feed rejected before offering an update.\n'
