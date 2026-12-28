import SwiftUI

/// Each OpenClaw answer has its own transient field. In particular, a secret
/// cannot be saved as a chat draft or repeated into another question.
struct OpenClawQuestionField: View {
    let input: [String: BighelpJSONValue]
    let custom: Bool
    @Binding var answer: String

    var body: some View {
        if let text = input["url"]?.string, let url = URL(string: text),
           url.scheme == "https", let host = url.host, url.user == nil, url.password == nil {
            Link("Open \(host)", destination: url)
        }
        if input["desktop"] != nil || input["resource"] != nil {
            OpenClawQuestionResources(input: input, answer: $answer)
        }
        if input["isSecret"] == .boolean(true) {
            SecureField("Private answer", text: $answer)
                .privacySensitive().autocorrectionDisabled().textInputAutocapitalization(.never)
                .textFieldStyle(.roundedBorder)
        } else if custom {
            let placeholder = input["answerFormat"] == .string("lines") ? "One answer per line" :
                input["resource"] != nil ? "Resource URI" : "Your answer"
            TextField(placeholder, text: $answer, axis: .vertical)
                .lineLimit(1...6).textFieldStyle(.roundedBorder)
        }
        if input["allowEmpty"] == .boolean(true) {
            Text("Optional").font(.caption).foregroundStyle(.secondary)
        }
    }
}
