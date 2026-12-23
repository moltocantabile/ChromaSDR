import ChromaSDRCore
import SwiftUI

struct SurfaceReferenceButton: View {
    let reference: ADSBReference?
    var presentation: Binding<Bool>?
    let apply: (ADSBReference?) -> Void
    @StateObject private var fields = Fields()

    private final class Fields: ObservableObject {
        @Published var open = false
        @Published var latitude = ""
        @Published var longitude = ""

        var reference: ADSBReference? {
            func number(_ text: String) -> Double? {
                Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
            }
            guard let lat = number(latitude), let lon = number(longitude) else { return nil }
            return ADSBReference(latitude: lat, longitude: lon)
        }
    }

    var body: some View {
        let visible = presentation ?? $fields.open
        Button {
            fields.latitude = reference.map { String($0.latitude) } ?? ""
            fields.longitude = reference.map { String($0.longitude) } ?? ""
            visible.wrappedValue = true
        } label: {
            Image(systemName: reference == nil ? "mappin" : "mappin.circle.fill")
        }
        .accessibilityLabel("Set surface position reference")
        .help("Set the airport reference for paired surface reports. A ~ prefix marks a non-ICAO address.")
        .popover(isPresented: visible) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Surface position reference").font(.headline)
                Text("Enter a nearby airport in decimal degrees. West and south are negative.")
                Grid(alignment: .leading) {
                    GridRow {
                        Text("Latitude")
                        TextField("−90 to 90", text: $fields.latitude).accessibilityLabel("Airport latitude")
                    }
                    GridRow {
                        Text("Longitude")
                        TextField("−180 to 180", text: $fields.longitude).accessibilityLabel("Airport longitude")
                    }
                }
                Text(presentation == nil ? "Changing the reference clears the aircraft list."
                     : "Changing the reference restarts playback.").foregroundStyle(.secondary)
                HStack {
                    Button("Clear") { visible.wrappedValue = false; apply(nil) }.disabled(reference == nil)
                    Spacer()
                    Button("Cancel") { visible.wrappedValue = false }.keyboardShortcut(.cancelAction)
                    Button("Apply") {
                        guard let point = fields.reference else { return }
                        visible.wrappedValue = false
                        apply(point)
                    }.disabled(fields.reference == nil).keyboardShortcut(.defaultAction)
                }
            }.font(.callout).frame(width: 276).padding(16)
        }
    }
}
