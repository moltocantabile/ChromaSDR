import ChromaSDRCore
import ChromaSDRHardware
import Foundation

private final class BiasTeeRecorder {
    var events: [String] = []
    var result: Int32 = 0

    func write(_ enabled: Bool) -> Int32 {
        events.append(enabled ? "on" : "off")
        return result
    }

    func close() {
        events.append("close")
    }
}

private func expectUnsupported(
    _ expected: String,
    _ body: () throws -> Void
) throws {
    do {
        try body()
        throw TestFailure("Expected unsupported bias tee error: \(expected)")
    } catch SDRError.unsupported(let message) {
        try expectEqual(message, expected)
    }
}

public func biasTeeTests() -> [TestCase] {
    [
        TestCase(name: "bias tee defaults off and applies explicit enable and disable") {
            let recorder = BiasTeeRecorder()
            let control = RTLBiasTee(write: recorder.write, unsupportedReason: nil, close: recorder.close)
            try expectEqual(recorder.events, ["off"])
            try expectEqual(control.currentState, .off)

            try control.setEnabled(true)
            try expectEqual(control.currentState, .on)
            try control.setEnabled(false)
            try expectEqual(control.currentState, .off)
            try expectEqual(recorder.events, ["off", "on", "off"])

            control.forceOff()
            try expectEqual(recorder.events, ["off", "on", "off", "off"])
        },
        TestCase(name: "bias tee rejects missing symbols and unsupported dongles without GPIO writes") {
            let reasons = [
                "The installed librtlsdr does not provide rtlsdr_set_bias_tee; bias tee control is unavailable.",
                "Bias tee control is unavailable for Realtek / Generic RTL2832U. Only RTL-SDR Blog V3, V4, and V4L are supported.",
            ]
            for reason in reasons {
                let recorder = BiasTeeRecorder()
                let control = RTLBiasTee(write: nil, unsupportedReason: reason, close: recorder.close)
                try expectEqual(control.currentState, .unsupported(reason))
                try expectUnsupported(reason) { try control.setEnabled(true) }
                control.forceOff()
                control.close()
                try expectEqual(recorder.events, ["close"])
            }
        },
        TestCase(name: "bias tee validates failed writes and keeps unknown state explicit") {
            let recorder = BiasTeeRecorder()
            recorder.result = -1
            let control = RTLBiasTee(write: recorder.write, unsupportedReason: nil, close: recorder.close)
            try expectEqual(
                control.currentState,
                .unsupported("Could not set RTL-SDR bias tee off on open (-1); bias tee state is unknown.")
            )

            recorder.result = 0
            try control.setEnabled(true)
            try expectEqual(control.currentState, .on)
            recorder.result = -2
            do {
                try control.setEnabled(false)
                throw TestFailure("Failed bias tee disable was accepted")
            } catch SDRError.io(let message) {
                try expectEqual(message, "RTL-SDR rejected bias tee disable (-2); bias tee state is unknown.")
            }
            try expectEqual(
                control.currentState,
                .unsupported("RTL-SDR rejected bias tee disable (-2); bias tee state is unknown.")
            )

            recorder.result = 0
            control.forceOff()
            try expectEqual(control.currentState, .off)
        },
        TestCase(name: "bias tee cleanup forces off before close and is idempotent") {
            let recorder = BiasTeeRecorder()
            let control = RTLBiasTee(write: recorder.write, unsupportedReason: nil, close: recorder.close)
            try control.setEnabled(true)
            control.close()
            try expectEqual(recorder.events, ["off", "on", "off", "close"])
            try expectEqual(control.currentState, .off)

            control.close()
            control.forceOff()
            try expectEqual(recorder.events, ["off", "on", "off", "close"])
            do {
                try control.setEnabled(true)
                throw TestFailure("Bias tee changed after close")
            } catch SDRError.io(let message) {
                try expectEqual(message, "Cannot change bias tee on a closed RTL-SDR.")
            }

            let failingRecorder = BiasTeeRecorder()
            let failingControl = RTLBiasTee(
                write: failingRecorder.write,
                unsupportedReason: nil,
                close: failingRecorder.close
            )
            try failingControl.setEnabled(true)
            failingRecorder.result = -3
            failingControl.close()
            try expectEqual(failingRecorder.events, ["off", "on", "off", "close"])
            try expectEqual(
                failingControl.currentState,
                .unsupported("Could not force RTL-SDR bias tee off (-3); bias tee state is unknown.")
            )
        },
        TestCase(name: "bias tee model gate accepts known Blog hardware and rejects generic dongles") {
            for product in ["Blog V3", "Blog V4", "Blog V4L", " blog v4 "] {
                try expectEqual(
                    RTLBiasTeeModel.unsupportedReason(manufacturer: "RTLSDRBlog", product: product),
                    nil
                )
            }
            let reason = RTLBiasTeeModel.unsupportedReason(
                manufacturer: "Realtek",
                product: "Generic RTL2832U"
            )
            guard let unsupported = reason else {
                throw TestFailure("Generic dongle was reported as bias-tee capable")
            }
            try expect(unsupported.contains("Generic RTL2832U"))
            try expect(unsupported.contains("Only RTL-SDR Blog V3, V4, and V4L"))
        },
    ]
}
