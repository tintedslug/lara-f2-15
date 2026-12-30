//
//  GravityLiteView.swift
//  lara-f2 — Cyanide Home/SpringBoard port (AGPL-3.0, kolbicz/Cyanide)
//

import SwiftUI
import CoreMotion

/// Drives the already-existing-but-never-called `ch_gravity_update_angle`
/// native entry point from live CoreMotion accelerometer data, so gravity
/// direction follows device tilt/rotation instead of staying locked to the
/// straight-down vector set once at apply time.
///
/// Matches the rest of the Cyanide Home live-loop tweaks (see Axon Lite):
/// runs only while lara is foreground and the RemoteCall session is ready,
/// stops immediately otherwise, and never fires its own user-facing alerts
/// on a transient not-ready tick (that's left to the explicit Apply/Stop
/// actions).
final class GravityTiltController {
    private let motionManager = CMMotionManager()
    private var lastSentAt: TimeInterval = 0
    private var inFlight = false
    private weak var mgr: laramgr?
    private var magnitudeScale: () -> Double = { 1.0 }

    /// Minimum interval between RemoteCall updates. Kept well under the
    /// shared SpringBoard serial queue's throughput so a live tilt stream
    /// never starves the Stop/Explosion buttons.
    private static let minInterval: TimeInterval = 0.1

    var isRunning: Bool { motionManager.isAccelerometerActive }

    func start(mgr: laramgr, magnitudeScale: @escaping () -> Double) {
        guard !isRunning else { return }
        guard motionManager.isAccelerometerAvailable else {
            mgr.logmsg("(ch) Gravity Lite: accelerometer unavailable, tilt tracking disabled")
            return
        }
        self.mgr = mgr
        self.magnitudeScale = magnitudeScale
        lastSentAt = 0
        inFlight = false
        motionManager.accelerometerUpdateInterval = 1.0 / 30.0
        motionManager.startAccelerometerUpdates(to: .main) { [weak self] data, error in
            guard let self, let data, error == nil else { return }
            self.handle(data.acceleration)
        }
    }

    func stop() {
        motionManager.stopAccelerometerUpdates()
        mgr = nil
        inFlight = false
    }

    private func handle(_ acceleration: CMAcceleration) {
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastSentAt >= Self.minInterval, !inFlight else { return }
        guard let mgr, mgr.rcready, !mgr.appInBackground, !mgr.lifecycleTeardownInFlight else { return }
        lastSentAt = now

        let orientation = Self.currentInterfaceOrientation()
        let vector = Self.gravityVector(for: acceleration, orientation: orientation)
        let tilt = min(sqrt(vector.dx * vector.dx + vector.dy * vector.dy), 1.0)
        // Device held flat, or perfectly balanced, reports ~0 tilt; keep a
        // floor so gravity never goes to zero and icons don't freeze mid-air.
        let effectiveMagnitude = magnitudeScale() * max(tilt, 0.15)
        let angle = atan2(vector.dy, vector.dx)

        inFlight = true
        CyanideHomeRuntime.runSpringBoard(mgr, name: "Gravity Tilt") {
            ch_gravity_update_angle(angle, effectiveMagnitude)
        } completion: { [weak self] _ in
            self?.inFlight = false
        }
    }

    private static func currentInterfaceOrientation() -> UIInterfaceOrientation {
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene,
               windowScene.activationState == .foregroundActive {
                return windowScene.interfaceOrientation
            }
        }
        return .portrait
    }

    /// Maps the device-frame accelerometer vector to the UIKit screen frame
    /// (y-down) for the current interface orientation, so gravity still
    /// points "down" on screen after a rotation — not just after a tilt.
    private static func gravityVector(for acceleration: CMAcceleration,
                                       orientation: UIInterfaceOrientation) -> CGVector {
        switch orientation {
        case .landscapeLeft:
            return CGVector(dx: acceleration.y, dy: acceleration.x)
        case .landscapeRight:
            return CGVector(dx: -acceleration.y, dy: -acceleration.x)
        case .portraitUpsideDown:
            return CGVector(dx: -acceleration.x, dy: acceleration.y)
        default:
            return CGVector(dx: acceleration.x, dy: -acceleration.y)
        }
    }
}

struct GravityLiteView: View {
    @ObservedObject var mgr: laramgr
    @AppStorage("ch_gravity_dock") private var includeDock: Bool = false
    @AppStorage("ch_gravity_rotation") private var allowsRotation: Bool = true
    @AppStorage("ch_gravity_tilt") private var tiltControl: Bool = true
    @AppStorage("ch_gravity_magnitude") private var magnitude: Double = 1.0
    @AppStorage("ch_gravity_bounce") private var bounce: Double = 0.25
    @AppStorage("ch_gravity_friction") private var friction: Double = 0.1
    @AppStorage("ch_gravity_resistance") private var resistance: Double = 0.0
    @AppStorage("ch_gravity_angular") private var angularResistance: Double = 0.0
    @AppStorage("ch_gravity_explosion") private var explosionForce: Double = 0.5
    @State private var running = false
    @State private var active = false
    @State private var status = ""
    @State private var tiltController = GravityTiltController()

    var body: some View {
        List {
            Section(header: HeaderLabel(text: "Gravity Lite", icon: "arrow.down.circle"),
                    footer: Text("RemoteCall-only port of the Gravity tweak: makes Home Screen icons fall and bounce with a physics animator. Keep lara in the foreground; Stop restores icon positions, respring also restores stock.")) {
                Toggle("Include Dock", isOn: $includeDock)
                Toggle("Allows Rotation", isOn: $allowsRotation)
                Toggle("Tilt Control", isOn: $tiltControl)
                slider("Magnitude", value: $magnitude, range: 0.05...3.0, step: 0.05)
                slider("Bounce", value: $bounce, range: 0.0...1.0, step: 0.05)
                slider("Friction", value: $friction, range: 0.0...1.0, step: 0.05)
                slider("Resistance", value: $resistance, range: 0.0...1.0, step: 0.05)
                slider("Angular Resistance", value: $angularResistance, range: 0.0...1.0, step: 0.05)
            }

            Section(header: HeaderLabel(text: "Actions", icon: "wrench.and.screwdriver")) {
                CyanideHomeRunButton(title: active ? "Stop Gravity" : "Apply Gravity",
                                     systemImage: active ? "stop.circle" : "play.circle",
                                     disabled: !mgr.rcready, running: running) {
                    if active { stop() } else { apply() }
                }
                CyanideHomeRunButton(title: "Explosion", systemImage: "burst",
                                     disabled: !mgr.rcready || !active, running: running) {
                    runSimple(name: "Gravity Explosion") {
                        ch_gravity_explosion(explosionForce)
                    }
                }
            }
            CyanideHomeStatusBanner(text: status)
        }
        .navigationTitle("Gravity Lite")
        .onAppear { CyanideHomeRuntime.bootstrap() }
        .onDisappear {
            tiltController.stop()
            if active { stop() }
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L(title))
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue))
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }

    private func apply() {
        running = true
        status = L("Applying gravity…")
        CyanideHomeRuntime.runSpringBoard(mgr, name: "Gravity Lite") {
            ch_gravity_apply_ex(includeDock, allowsRotation, magnitude, bounce,
                                friction, resistance, angularResistance, explosionForce)
        } completion: { ok in
            running = false
            active = ok
            if ok, tiltControl {
                tiltController.start(mgr: mgr) { magnitude }
                status = L("Gravity applied. Tilt the device, or tap Explosion or Stop.")
            } else {
                status = ok ? L("Gravity applied. Tap Explosion or Stop.")
                            : L("Gravity could not be applied. Check the log.")
            }
        }
    }

    private func stop() {
        tiltController.stop()
        running = true
        status = L("Stopping gravity…")
        CyanideHomeRuntime.runSpringBoard(mgr, name: "Stop Gravity Lite") {
            ch_gravity_stop()
        } completion: { ok in
            running = false
            active = !ok
            status = ok ? L("Gravity stopped; icon positions restored.") : L("Stop did not complete.")
        }
    }

    private func runSimple(name: String, work: @escaping () -> Bool) {
        running = true
        CyanideHomeRuntime.runSpringBoard(mgr, name: name, work: work) { ok in
            running = false
            status = ok ? L("Done.") : L("Failed. Check the log.")
        }
    }
}
