import SwiftUI

/// POP-11 / ANS-1 / ANS-2 / DIAG-3: the latest answer in words.
///
/// Titled "Answer" for a `say`/`done` reply, or "What happened" for a problem
/// (then it offers Copy a report instead of Insert — an error is for reading,
/// never for typing into an app). Text is selectable and capped at 6 lines;
/// Dismiss clears it; a short action note ("Copied", "Inserting", "Not
/// connected to the brain.") sits beside the buttons.
struct PopoverAnswerCard: View {
    let answer: PopoverAnswer
    let dismiss: () -> Void
    let copy: () -> Void
    let insert: () -> Void
    let copyReport: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            PopoverSectionHeader(
                answer.isProblem ? "What happened" : "Answer",
                trailing: AnyView(
                    Button("Dismiss", action: dismiss)
                        .buttonStyle(PopoverLinkButton())
                        .help("Clear the answer")))
            PopoverCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text(answer.text)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .lineLimit(6)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 8) {
                        Button("Copy", action: copy)
                            .buttonStyle(PopoverSecondaryButton())
                            .help("Copy the answer")
                        if answer.isProblem {
                            Button("Copy a report", action: copyReport)
                                .buttonStyle(PopoverSecondaryButton())
                                .help(DiagnosticReport.contents)
                        } else {
                            Button("Insert", action: insert)
                                .buttonStyle(PopoverSecondaryButton())
                                .help(
                                    "Types the answer into the field you were in, through the safety checks, in the current mode."
                                )
                        }
                        Spacer(minLength: 4)
                        if let note = answer.note {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .accessibilityLabel("Status: \(note)")
                        }
                    }
                }
            }
        }
    }
}
