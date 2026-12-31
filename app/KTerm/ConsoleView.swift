import SwiftUI

struct ConsoleView: View {
    @StateObject private var model = ConsoleModel()
    @FocusState private var inputFocused: Bool

    var body: some View {
        ZStack {
            Color(red: 0.04, green: 0.05, blue: 0.06).ignoresSafeArea()

            VStack(spacing: 0) {
                header
                Divider().background(Color.white.opacity(0.12))
                console
                Divider().background(Color.white.opacity(0.12))
                inputBar
            }
        }
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("KTerm")
                .font(.system(size: 18, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
            Spacer()
            Text(model.statusText)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundColor(.gray)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var console: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(model.output)
                        .font(.system(size: 17, weight: .regular, design: .monospaced))
                        .foregroundColor(Color(red: 0.86, green: 0.96, blue: 0.88))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(14)
            }
            .onChange(of: model.output) { _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onTapGesture {
                inputFocused = true
            }
        }
    }

    private var inputBar: some View {
        HStack(spacing: 10) {
            Text(model.isRunning ? ">" : "$")
                .font(.system(size: 20, weight: .bold, design: .monospaced))
                .foregroundColor(.green)

            TextField(
                "",
                text: $model.input,
                prompt: Text(model.isRunning ? "input for program" : "type a command")
                    .foregroundColor(Color.white.opacity(0.35))
            )
            .font(.system(size: 18, weight: .regular, design: .monospaced))
            .foregroundColor(.white)
            .tint(.green)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled(true)
            .keyboardType(.asciiCapable)
            .submitLabel(.send)
            .focused($inputFocused)
            .onSubmit {
                send()
            }

            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 30))
                    .foregroundColor(.green)
            }
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func send() {
        let line = model.input
        model.input = ""
        model.submit(line)
        inputFocused = true
    }
}
