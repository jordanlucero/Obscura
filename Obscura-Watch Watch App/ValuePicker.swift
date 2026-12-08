import SwiftUI

/// A sheet for choosing one value: what's set now stays on top, with a checkmark, above everything it could be. The list opens at the current value, and tapping a value chooses it and closes the sheet.
struct ValuePicker<Value: Hashable>: View {
    let title: String
    let values: [Value]
    let current: Value
    let name: (Value) -> String
    let choose: (Value) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { list in
                List {
                    Picker(title, selection: selection) {
                        ForEach(values, id: \.self) { value in
                            Text(name(value)).tag(value)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .onAppear {
                    list.scrollTo(current, anchor: .center)
                }
            }
            .safeAreaBar(edge: .top, alignment: .leading) {
                Label(name(current), systemImage: "checkmark")
                    .font(.headline)
                    .scenePadding(.horizontal)
                    .padding(.bottom, 4)
            }
            .navigationTitle(title)
        }
    }

    private var selection: Binding<Value> {
        Binding {
            current
        } set: { value in
            choose(value)
            dismiss()
        }
    }
}

extension ValuePicker where Value == String {
    init(title: String, values: [String], current: String, choose: @escaping (String) -> Void) {
        self.init(title: title, values: values, current: current, name: { $0 }, choose: choose)
    }
}
