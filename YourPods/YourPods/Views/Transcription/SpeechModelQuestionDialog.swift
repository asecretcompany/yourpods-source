import SwiftUI

#if os(iOS)
private struct SpeechModelQuestionDialog: ViewModifier {
    let owner: TranscriptGenerationActionOwner?
    let surface: TranscriptGenerationSurface

    func body(content: Content) -> some View {
        let question = owner?.modelQuestion
        let presented = question?.surface == surface ? question : nil
        // Capture the question's ID so a late system dismissal cannot clear a newer question.
        let isPresented = Binding(get: { owner?.modelQuestion?.surface == surface }, set: { visible in
            if !visible, let presented {
                owner?.answerModelQuestion(download: false, questionID: presented.id)
            }
        })
        content
            .confirmationDialog(
                String(localized: "transcription.modelQuestion.title", defaultValue: "Download Speech Model?",
                       comment: "Title of the iPhone/iPad confirmation before downloading a missing speech recognition model on cellular."),
                isPresented: isPresented, titleVisibility: .visible, presenting: presented
            ) { question in
                Button("Download") { owner?.answerModelQuestion(download: true, questionID: question.id) }
                Button("Cancel", role: .cancel) { owner?.answerModelQuestion(download: false, questionID: question.id) }
            } message: { question in
                Text(String(localized: "transcription.modelQuestion.message",
                            defaultValue: "Download the speech model for \(question.languageName)? This may use cellular data.",
                            comment: "Message of the iPhone/iPad confirmation for a missing speech model. The placeholder is a localized language name (for example, German)."))
            }
            .onDisappear { owner?.dismissModelQuestion(from: surface) }
    }
}
#endif

extension View {
    /// Only the iOS surface that requested generation can present its model-download question.
    func speechModelQuestion(owner: TranscriptGenerationActionOwner?, surface: TranscriptGenerationSurface) -> some View {
        #if os(iOS)
        modifier(SpeechModelQuestionDialog(owner: owner, surface: surface))
        #else
        self
        #endif
    }
}
