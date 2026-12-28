// SPDX-License-Identifier: LGPL-2.1-only
import Combine
import Foundation

/// The tabs share the two protocol-specific controllers. The audio engine
/// always sees the same mono 8 kHz interface, independent of transport.
@MainActor
final class RadioController: ObservableObject {
    let icom = IcomRadioController()
    let flex = FlexRadioController()
    @Published var isRunning = false

    var onRxAudio: (([Int16]) -> Void)? {
        didSet {
            let receive = onRxAudio
            icom.onRxAudio = { samples in
                if RadioSettings.audioInputSource == .icomRadio { receive?(samples) }
            }
            flex.onRxAudio = { samples in
                if RadioSettings.audioInputSource == .flexRadio { receive?(samples) }
            }
        }
    }

    var usingFlex: Bool { RadioSettings.audioInputSource == .flexRadio }
    var isConnected: Bool { usingFlex ? flex.isConnected : icom.isConnected }
    var isConnecting: Bool { usingFlex ? flex.isConnecting : icom.connectionState == .connecting }
    var statusText: String { usingFlex ? flex.statusText : icom.statusText }
    var streamStatusText: String { usingFlex ? flex.streamStatusText : icom.streamStatusText }
    var radioName: String { usingFlex ? flex.radioName : icom.radioName }
    var frequencyHz: UInt64 { usingFlex ? flex.frequencyHz : icom.frequencyHz }
    var isTransmitting: Bool { usingFlex ? flex.isTransmitting : icom.isTransmitting }
    var canPTT: Bool {
        if usingFlex {
            #if targetEnvironment(simulator)
            return false // the simulator has no RADE encoder
            #else
            return flex.canPTT
            #endif
        }
        return RadioSettings.audioInputSource == .icomRadio && icom.isConnected && RadioSettings.enableTx
    }

    func connect() {
        switch RadioSettings.audioInputSource {
        case .device: break
        case .icomRadio: icom.connect()
        case .flexRadio: flex.connect()
        }
    }

    func disconnect() {
        if usingFlex { flex.disconnect() }
        else if RadioSettings.audioInputSource == .icomRadio { icom.disconnect() }
    }

    func setFrequency(_ hz: UInt64) {
        if usingFlex { flex.setFrequency(hz) } else { icom.setFrequency(hz) }
    }

    func configureForFreeDVTransmitIfNeeded() {
        if !usingFlex { icom.configureForFreeDVTransmitIfNeeded() }
    }

    func setPTT(_ down: Bool) {
        if usingFlex {
            // Key-on is asynchronous and must precede the encoder (see pttDown).
            if !down { flex.releasePTT() }
        } else {
            icom.setPTT(down)
        }
    }

    /// Capture the transport at the start of an over so work already queued
    /// by the encoder cannot leak to a subsequent connection or radio.
    func txSink() -> ([Int16], Bool) -> Void {
        if usingFlex {
            let audio = flex.session?.audio
            return { [weak audio] samples, finish in audio?.enqueue(samples, finish: finish) }
        }
        return { [weak icom] samples, finish in
            if finish { icom?.noteTxAudioFlushing() } else { icom?.sendTxAudio(samples) }
        }
    }
}
