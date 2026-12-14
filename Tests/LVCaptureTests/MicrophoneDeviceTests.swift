import Testing
@testable import LVCapture

@Suite struct MicrophoneDeviceTests {
    private let builtIn = MicrophoneDevice(id: "internal", name: "MacBook Microphone", transport: .builtIn, audioID: 1)
    private let headset = MicrophoneDevice(id: "headset", name: "AirPods", transport: .bluetooth, audioID: 2)
    private let usb = MicrophoneDevice(id: "usb", name: "Desk Mic", transport: .other, audioID: 3)
    private let virtual = MicrophoneDevice(id: "virtual", name: "Loopback", transport: .virtual, audioID: 4)
    private let phone = MicrophoneDevice(id: "phone", name: "iPhone", transport: .continuity, audioID: 5)

    @Test func serviceRestartInvalidatesEvenAnIdenticalDevice() {
        var devices = MicrophoneDevices(inputs: [builtIn], defaultUID: builtIn.id, lidClosed: false)
        #expect(devices.canReuse(builtIn, selection: .init()))
        devices.serviceRestarted = true
        #expect(!devices.canReuse(builtIn, selection: .init()))
    }

    @Test func systemDefaultAndUIDSelection() {
        let sameName = MicrophoneDevice(id: "usb-2", name: usb.name, transport: .other, audioID: 6)
        let devices = MicrophoneDevices(inputs: [builtIn, usb, sameName], defaultUID: builtIn.id, lidClosed: false)
        #expect(devices.resolve(.init()).input == builtIn)
        #expect(devices.resolve(.init(uid: sameName.id)).input == sameName)
        #expect(devices.menuInputs.first?.name == "Desk Mic")
    }

    @Test func missingUIDFollowsSystemDefaultUntilDeviceReturns() {
        let selection = MicrophoneSelection(uid: usb.id)
        let unplugged = MicrophoneDevices(inputs: [builtIn], defaultUID: builtIn.id, lidClosed: false)
        #expect(unplugged.resolve(selection).missingSelection)
        #expect(unplugged.resolve(selection).input == builtIn)
        let reconnected = MicrophoneDevice(id: usb.id, name: "Renamed Desk Mic", transport: .other, audioID: 7)
        let pluggedIn = MicrophoneDevices(inputs: [builtIn, reconnected], defaultUID: builtIn.id, lidClosed: false)
        #expect(!pluggedIn.resolve(selection).missingSelection)
        #expect(pluggedIn.resolve(selection).input == reconnected)
    }

    @Test func bluetoothAvoidancePrefersBuiltInThenPhysicalAndRespectsExplicitChoice() {
        let all = MicrophoneDevices(inputs: [virtual, phone, usb, headset, builtIn], defaultUID: headset.id, lidClosed: false)
        #expect(all.resolve(.init()).input == builtIn)
        #expect(all.resolve(.init()).bypassedBluetooth == headset)
        #expect(all.resolve(.init(uid: "missing")).input == builtIn)
        #expect(all.resolve(.init(uid: headset.id)).bypassedBluetooth == nil)
        #expect(all.resolve(.init(uid: headset.id)).input == headset)
        #expect(all.resolve(.init(avoidBluetooth: false)).input == headset)
        let closed = MicrophoneDevices(inputs: all.inputs, defaultUID: headset.id, lidClosed: true)
        #expect(closed.resolve(.init()).input == usb)
        #expect(closed.resolve(.init(uid: builtIn.id)).lidDisabled == builtIn)
    }

    @Test func bluetoothDefaultRemainsWhenOnlyAlternativesAreVirtualContinuityOrOffline() {
        let devices = MicrophoneDevices(inputs: [virtual, phone, headset, builtIn], defaultUID: headset.id, lidClosed: true)
        #expect(devices.resolve(.init()).input == headset)
        #expect(devices.resolve(.init()).bypassedBluetooth == nil)
        #expect(devices.resolve(.init(uid: phone.id)).input == phone)
        let noDefault = MicrophoneDevices(inputs: [virtual, phone], defaultUID: nil, lidClosed: false)
        #expect(noDefault.resolve(.init()).input == nil)
        let virtualDefault = MicrophoneDevices(inputs: [virtual, phone], defaultUID: virtual.id, lidClosed: false)
        #expect(virtualDefault.resolve(.init()).input == virtual)
    }

    @Test func idlePolicyKeepsOnlyAuthorizedWarmIdleAndNeverInterruptsCapture() {
        #expect(MicrophoneIdlePolicy.action(isCapturing: false, releaseWhileIdle: false, authorized: true) == .keepReady)
        #expect(MicrophoneIdlePolicy.action(isCapturing: false, releaseWhileIdle: true, authorized: true) == .release)
        #expect(MicrophoneIdlePolicy.action(isCapturing: false, releaseWhileIdle: false, authorized: false) == .release)
        #expect(MicrophoneIdlePolicy.action(isCapturing: true, releaseWhileIdle: true, authorized: true) == .keepRecording)
    }
}
